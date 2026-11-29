import Foundation
import IOKit.ps

enum BatterySupply: Equatable, Sendable {
    case battery
    case external
}

struct BatteryPoint: Equatable, Sendable {
    let date: Date
    let percent: Double
}

struct BatteryReading: Equatable, Sendable {
    let point: BatteryPoint
    let supply: BatterySupply
    let isCharging: Bool?
    let isCharged: Bool?
    let systemETASeconds: TimeInterval?
}

enum BatteryReader {
    static func decode(_ description: [String: Any], sampledAt: Date) -> BatteryReading? {
        guard description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
              boolean(description[kIOPSIsPresentKey]) == true,
              let current = integer(description[kIOPSCurrentCapacityKey]),
              let maximum = integer(description[kIOPSMaxCapacityKey]), maximum > 0,
              (0...maximum).contains(current) else { return nil }

        let supply: BatterySupply
        switch description[kIOPSPowerSourceStateKey] as? String {
        case kIOPSBatteryPowerValue: supply = .battery
        case kIOPSACPowerValue: supply = .external
        default: return nil
        }
        let charging = boolean(description[kIOPSIsChargingKey])
        let charged = boolean(description[kIOPSIsChargedKey])
        let etaKey: String?
        switch (supply, charging) {
        case (.battery, false?): etaKey = kIOPSTimeToEmptyKey
        case (.external, true?): etaKey = kIOPSTimeToFullChargeKey
        default: etaKey = nil
        }
        let seconds = etaKey.flatMap { integer(description[$0]) }.flatMap { $0 > 0 ? TimeInterval($0) * 60 : nil }
        let percent = Double(current) / Double(maximum) * 100
        return BatteryReading(point: .init(date: sampledAt, percent: percent), supply: supply,
                              isCharging: charging, isCharged: charged, systemETASeconds: seconds)
    }

    static func read(sampledAt: Date) -> BatteryReading? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            if let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
               let reading = decode(description, sampledAt: sampledAt) { return reading }
        }
        return nil
    }

    private static func boolean(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ value: Any?) -> Int32? {
        number(value).flatMap { Int32(exactly: $0.doubleValue) }
    }

    private static func number(_ value: Any?) -> NSNumber? {
        guard let value = value as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { return nil }
        return value
    }
}
