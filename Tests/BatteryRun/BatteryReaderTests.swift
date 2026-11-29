import Foundation
import IOKit.ps

let batteryHardwareTests = [
    TestCase(name: "real IOKit reports internal charge and physical source when available") {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef],
              sources.contains(where: { source in
                  let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any]
                  return description?[kIOPSTypeKey] as? String == kIOPSInternalBatteryType
                      && description?[kIOPSIsPresentKey] as? Bool == true
              }) else { return }

        let sampledAt = Date()
        guard let reading = BatteryReader.read(sampledAt: sampledAt) else {
            throw TestFailure.failed("the system reported an internal battery but the decoder returned no reading")
        }
        try expect((0...100).contains(reading.point.percent) && reading.point.date == sampledAt,
                   "the present battery supplies a valid current percentage and timestamp")
        try expect(reading.supply == .battery || reading.supply == .external, "the physical source is recognized")
    },
]

private func batteryDescriptor(current: Any = 39, maximum: Any = 65, source: String = kIOPSBatteryPowerValue) -> [String: Any] {
    [
        kIOPSTypeKey: kIOPSInternalBatteryType,
        kIOPSIsPresentKey: true,
        kIOPSPowerSourceStateKey: source,
        kIOPSCurrentCapacityKey: current,
        kIOPSMaxCapacityKey: maximum,
        kIOPSIsChargingKey: false,
        kIOPSIsChargedKey: false,
        kIOPSTimeToEmptyKey: 70,
        kIOPSTimeToFullChargeKey: 40,
    ]
}

private let readerSampleTime = Date(timeIntervalSince1970: 1_705_000_000)

let batteryRewriteReaderTests = [
    TestCase(name: "Battery Rewrite Reader zero-and-invalid") {
        let validZero = batteryDescriptor(current: 0, maximum: 100)
        let booleanCapacity = batteryDescriptor(current: true, maximum: 100)
        try expect(BatteryReader.decode(validZero, sampledAt: readerSampleTime)?.point.percent == 0, "valid zero is a live reading")
        try expect(BatteryReader.decode(booleanCapacity, sampledAt: readerSampleTime) == nil, "a Boolean is not a capacity")
        let invalid: [(Any, Any)] = [(-1, 100), (101, 100), (40, 0), (39.5, 65), (0, true), (0, Int64(Int32.max) + 1)]
        for (current, maximum) in invalid {
            let descriptor = batteryDescriptor(current: current, maximum: maximum)
            try expect(BatteryReader.decode(descriptor, sampledAt: readerSampleTime) == nil, "invalid capacity must be rejected")
        }
    },
    TestCase(name: "Battery Rewrite Reader units-and-timestamp") {
        let reading = BatteryReader.decode(batteryDescriptor(), sampledAt: readerSampleTime)
        try expectNear(reading?.point.percent, 60, "valid charge respects the reported maximum capacity")
        try expect(reading?.point.date == readerSampleTime, "sample time is preserved")
        try expect(reading?.systemETASeconds == 4200, "positive discharge ETA is reported in minutes")
    },
    TestCase(name: "Battery Rewrite Reader internal-only") {
        var invalid = [[String: Any]]()
        for (key, value) in [(kIOPSTypeKey, "UPS"), (kIOPSPowerSourceStateKey, "Unknown")] {
            var descriptor = batteryDescriptor()
            descriptor[key] = value
            invalid.append(descriptor)
        }
        let values: [Any?] = [nil, false, 1]
        for presence in values {
            var descriptor = batteryDescriptor()
            descriptor[kIOPSIsPresentKey] = presence
            invalid.append(descriptor)
        }
        for descriptor in invalid {
            try expect(BatteryReader.decode(descriptor, sampledAt: readerSampleTime) == nil, "only a confirmed internal battery is accepted")
        }
    },
    TestCase(name: "Battery Rewrite Reader source-and-eta") {
        var descriptor = batteryDescriptor()
        let battery = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
        try expect(battery?.supply == .battery && battery?.systemETASeconds == 4200, "on battery uses Time to Empty")
        descriptor = batteryDescriptor(source: kIOPSACPowerValue)
        let idle = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
        try expect(idle?.supply == .external && idle?.systemETASeconds == nil, "idle AC has no applicable system ETA")
        descriptor[kIOPSIsChargingKey] = nil
        try expect(BatteryReader.decode(descriptor, sampledAt: readerSampleTime)?.systemETASeconds == nil, "missing charging flag cannot imply an ETA")
        descriptor[kIOPSIsChargingKey] = true
        try expect(BatteryReader.decode(descriptor, sampledAt: readerSampleTime)?.systemETASeconds == 2400, "charging uses Time to Full Charge")
        let invalid: [Any] = [-1, 0, 0.5, true, Int64(Int32.max) + 1]
        for value in invalid {
            descriptor[kIOPSTimeToFullChargeKey] = value
            let reading = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
            try expect(reading?.point.percent == 60 && reading?.systemETASeconds == nil, "invalid ETA does not invalidate the gauge")
        }
    },
    TestCase(name: "Battery Rewrite Reader completion-bit") {
        var descriptor = batteryDescriptor(current: 100, maximum: 100, source: kIOPSACPowerValue)
        let incomplete = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
        descriptor[kIOPSIsChargedKey] = true
        let complete = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
        try expect(incomplete != complete && incomplete?.isCharged == false && complete?.isCharged == true,
                   "a change to the completion bit is a change to the reading")
        descriptor[kIOPSIsChargedKey] = 1
        descriptor[kIOPSIsChargingKey] = 1
        let invalid = BatteryReader.decode(descriptor, sampledAt: readerSampleTime)
        try expect(invalid != nil && invalid?.isCharged == nil && invalid?.isCharging == nil, "numeric flags are unknown")
    },
]
