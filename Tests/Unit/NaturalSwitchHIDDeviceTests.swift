import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import XCTest
import Testing
@testable import NaturalSwitch

@Test(arguments: ["USB", "Bluetooth", "BluetoothLowEnergy"])
func externalMouseUsesSupportedTransports(_ transport: String) {
    let device = HIDDevice(properties: ["Transport": transport, "PrimaryUsagePage": 1, "PrimaryUsage": 2])
    #expect(device.isExternalMouse)
}

@Test func compoundDeviceUsesUsagePairs() {
    let device = HIDDevice(properties: [
        "Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 6,
        "DeviceUsagePairs": [["DeviceUsagePage": 1, "DeviceUsage": 6], ["DeviceUsagePage": 1, "DeviceUsage": 2]]
    ])
    #expect(device.isExternalMouse)
}

@Test(arguments: ["SPI", "I2C", "Virtual", ""])
func internalAndVirtualTransportsAreExcluded(_ transport: String) {
    #expect(!HIDDevice(properties: ["Transport": transport, "PrimaryUsagePage": 1, "PrimaryUsage": 2]).isExternalMouse)
}

@Test func builtInAndVirtualFlagsAreExcluded() {
    for flag in ["Built-In", "HIDVirtualDevice", "VirtualHIDDevice"] {
        #expect(!HIDDevice(properties: ["Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 2, flag: true]).isExternalMouse)
    }
}

@Test func keyboardAndMalformedDevicesAreExcluded() {
    #expect(!HIDDevice(properties: ["Transport": "USB", "PrimaryUsagePage": 1, "PrimaryUsage": 6]).isExternalMouse)
    #expect(!HIDDevice(properties: [:]).isExternalMouse)
}

@Test func touchpadUsageIsExcluded() {
    let device = HIDDevice(properties: [
        "Transport": "Bluetooth", "PrimaryUsagePage": 1, "PrimaryUsage": 2,
        "DeviceUsagePairs": [["DeviceUsagePage": 1, "DeviceUsage": 2], ["DeviceUsagePage": 13, "DeviceUsage": 5]]
    ])
    #expect(!device.isExternalMouse)
}

@Test func systemPointerClassificationOverridesAmbiguousUsages() {
    let mouse = HIDDevice(properties: [
        "Transport": "Bluetooth", "PrimaryUsagePage": 1, "PrimaryUsage": 2,
        "HIDPointerAccelerationType": "HIDMouseAcceleration",
        "DeviceUsagePairs": [["DeviceUsagePage": 13, "DeviceUsage": 5]]
    ])
    let trackpad = HIDDevice(properties: [
        "Transport": "Bluetooth", "PrimaryUsagePage": 1, "PrimaryUsage": 2,
        "HIDPointerAccelerationType": "HIDTrackpadAcceleration"
    ])
    #expect(mouse.isExternalMouse)
    #expect(!trackpad.isExternalMouse)
}

final class NaturalSwitchDeviceMonitorTests: XCTestCase {
    func testMissingHIDFieldsUseOnlyTheRequiredRegistryDirections() {
        let properties: NSMutableDictionary = [kIOHIDTransportKey: "USB"]
        var reads: [String: UInt32] = [:]
        HIDRegistrySnapshot.fillMissingProperties(properties) { key, options in
            reads[key] = options
            return "inherited" as CFString
        }
        let ancestors = UInt32(kIORegistryIterateParents | kIORegistryIterateRecursively)
        XCTAssertEqual(reads, [kIOHIDBuiltInKey: ancestors, kIOHIDVirtualHIDevice: ancestors,
                               kIOHIDPointerAccelerationTypeKey: UInt32(kIORegistryIterateRecursively)])
        XCTAssertEqual(properties[kIOHIDTransportKey] as? String, "USB")
        XCTAssertEqual(properties[kIOHIDPointerAccelerationTypeKey] as? String, "inherited")
    }

    func testStoppedMonitorIgnoresRetiredIterator() throws {
        try MainActor.assumeIsolated {
            let fixture = try NotificationFixture()
            let monitor = DeviceMonitor(notifications: fixture.notifications)
            try monitor.start()
            let retired = fixture.delivery()
            monitor.stop()
            try retired(1, [203])
            XCTAssertEqual(fixture.released, [101, 102, 1, 2])
            try monitor.start()
            defer { monitor.stop() }
            try retired(1, [204])
            XCTAssertFalse(fixture.released.contains(204))
            try fixture.deliver(1, objects: [205])
            XCTAssertTrue(fixture.released.contains(205))
        }
    }

    func testMissingRunLoopSourceDestroysTheNewPortBeforeRegistering() throws {
        try MainActor.assumeIsolated {
            let fixture = try NotificationFixture()
            fixture.sourceAvailable = false
            let monitor = DeviceMonitor(notifications: fixture.notifications)
            XCTAssertThrowsError(try monitor.start())
            XCTAssertEqual(fixture.sourceReads, 1)
            unsafe XCTAssertEqual(fixture.destroyedPorts, [fixture.port])
            XCTAssertTrue(fixture.registrations.isEmpty)
            monitor.stop()
            unsafe XCTAssertEqual(fixture.destroyedPorts, [fixture.port])
        }
    }

    func testRegistrationFailureReleasesTheEarlierIteratorAndAttachedSource() throws {
        try MainActor.assumeIsolated {
            let fixture = try NotificationFixture()
            fixture.failedRegistration = kIOTerminatedNotification
            let monitor = DeviceMonitor(notifications: fixture.notifications)
            XCTAssertThrowsError(try monitor.start())
            XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), fixture.source, .commonModes))
            XCTAssertEqual(fixture.sourceReads, 1)
            XCTAssertEqual(fixture.released, [101, 1])
            unsafe XCTAssertEqual(fixture.destroyedPorts, [fixture.port])
        }
    }

    func testDetachesTheAttachedSourceWithoutLookingItUpAgain() throws {
        try MainActor.assumeIsolated {
            let fixture = try NotificationFixture()
            let monitor = DeviceMonitor(notifications: fixture.notifications)
            try monitor.start()
            XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), fixture.source, .commonModes))
            monitor.stop()
            XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), fixture.source, .commonModes))
            XCTAssertEqual(fixture.sourceReads, 1)
            XCTAssertEqual(fixture.released, [101, 102, 1, 2])
            unsafe XCTAssertEqual(fixture.destroyedPorts, [fixture.port])
        }
    }

    func testRegistrationDrainsWithoutSchedulingAnotherScan() throws {
        try MainActor.assumeIsolated {
            let fixture = try NotificationFixture()
            let monitor = DeviceMonitor(notifications: fixture.notifications)
            let startupChange = XCTestExpectation(description: "No notification for the initial iterator drain")
            startupChange.isInverted = true
            monitor.onChange = { startupChange.fulfill() }
            defer { monitor.stop() }
            try monitor.start()
            XCTAssertEqual(fixture.released, [101, 102])
            XCTAssertEqual(XCTWaiter.wait(for: [startupChange], timeout: 0.25), .completed)

            let changed = XCTestExpectation(description: "One refresh for two notifications")
            changed.assertForOverFulfill = true
            var changes = 0
            monitor.onChange = { changes += 1; changed.fulfill() }
            try fixture.deliver(1, objects: [201])
            try fixture.deliver(2, objects: [202])
            XCTAssertEqual(fixture.released, [101, 102, 201, 202])
            XCTAssertEqual(changes, 0)
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 1), .completed)
            XCTAssertEqual(changes, 1)
        }
    }
}

@MainActor
@safe private final class NotificationFixture {
    let port: OpaquePointer
    let source: CFRunLoopSource
    var sourceReads = 0
    var sourceAvailable = true
    var failedRegistration: String?
    var registrations: [String] = []
    var released: [io_object_t] = []
    var destroyedPorts: [IONotificationPortRef] = unsafe []
    private var objects: [io_iterator_t: [io_object_t]] = [1: [101], 2: [102]]
    private var callback: IOServiceMatchingCallback?
    private var context: UnsafeMutableRawPointer?

    init() throws {
        unsafe port = try XCTUnwrap(OpaquePointer(bitPattern: 1))
        var sourceContext = unsafe CFRunLoopSourceContext()
        unsafe sourceContext.perform = { _ in }
        source = unsafe try XCTUnwrap(CFRunLoopSourceCreate(nil, 0, &sourceContext))
    }

    var notifications: DeviceMonitor.Notifications {
        unsafe .init(
            create: { unsafe self.port },
            getSource: { _ in
                self.sourceReads += 1
                return self.sourceAvailable ? self.source : nil
            },
            destroy: { unsafe self.destroyedPorts.append($0) },
            register: { _, kind, callback, context in
                self.registrations.append(kind)
                if kind == self.failedRegistration { throw TestFailure.unavailable }
                unsafe self.callback = callback
                unsafe self.context = context
                return kind == kIOMatchedNotification ? 1 : 2
            },
            next: { iterator in
                guard self.objects[iterator]?.isEmpty == false else { return 0 }
                return self.objects[iterator]?.removeFirst() ?? 0
            },
            release: { self.released.append($0) }
        )
    }

    func delivery() -> (io_iterator_t, [io_object_t]) throws -> Void {
        { [callback = unsafe callback, context = unsafe context] iterator, objects in
            self.objects[iterator] = objects
            unsafe try XCTUnwrap(callback)(context, iterator)
        }
    }

    func deliver(_ iterator: io_iterator_t, objects: [io_object_t]) throws {
        try delivery()(iterator, objects)
    }
}
