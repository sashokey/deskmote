import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem

private func naturalSwitchRegistryChanged(_ context: UnsafeMutableRawPointer?, _ iterator: io_iterator_t) {
    let identifier = UInt(bitPattern: context)
    MainActor.assumeIsolated {
        DeviceMonitor.receive(iterator, registration: identifier)
    }
}

@MainActor
@safe final class DeviceMonitor: DeviceMonitoring {
    private static var lastRegistration: UInt = 0
    private static var receivers: [UInt: (io_iterator_t) -> Void] = [:]
    private var registration: UInt?

    fileprivate static func receive(_ iterator: io_iterator_t, registration: UInt) {
        receivers[registration]?(iterator)
    }

    @MainActor
    @safe struct Notifications {
        let create: () -> IONotificationPortRef?
        let getSource: (IONotificationPortRef) -> CFRunLoopSource?
        let destroy: (IONotificationPortRef) -> Void
        let register: (IONotificationPortRef, String, IOServiceMatchingCallback, UnsafeMutableRawPointer) throws -> io_iterator_t
        let next: (io_iterator_t) -> io_object_t
        let release: (io_object_t) -> Void

        static let system = unsafe Self(
            create: { unsafe IONotificationPortCreate(kIOMainPortDefault) },
            getSource: { unsafe IONotificationPortGetRunLoopSource($0)?.takeUnretainedValue() },
            destroy: unsafe IONotificationPortDestroy,
            register: { port, kind, callback, context in
                var iterator: io_iterator_t = 0
                let status = unsafe IOServiceAddMatchingNotification(
                    port, kind, IOServiceMatching(kIOHIDDeviceKey), callback, context, &iterator
                )
                guard status == KERN_SUCCESS else { throw NaturalSwitchError.registry(status) }
                return iterator
            },
            next: IOIteratorNext,
            release: { IOObjectRelease($0) }
        )
    }

    var onChange: (() -> Void)?
    private let notifications: Notifications
    private var port: IONotificationPortRef?
    private var source: CFRunLoopSource?
    private var iterators: [io_iterator_t] = []
    private var pending: DispatchWorkItem?

    init(notifications: Notifications = .system) {
        self.notifications = notifications
    }

    isolated deinit { stop() }

    func start() throws {
        guard registration == nil else { return }
        guard let port = unsafe notifications.create() else {
            throw NaturalSwitchError.registry(kIOReturnNoResources)
        }
        guard let source = unsafe notifications.getSource(port) else {
            unsafe notifications.destroy(port)
            throw NaturalSwitchError.registry(kIOReturnNoResources)
        }
        guard Self.lastRegistration < UInt.max else {
            unsafe notifications.destroy(port)
            throw NaturalSwitchError.registry(kIOReturnNoResources)
        }
        Self.lastRegistration += 1
        let identifier = Self.lastRegistration
        guard let context = unsafe UnsafeMutableRawPointer(bitPattern: identifier) else {
            unsafe notifications.destroy(port)
            throw NaturalSwitchError.registry(kIOReturnNoResources)
        }
        registration = identifier
        Self.receivers[identifier] = { [weak self] iterator in
            guard let self, self.iterators.contains(iterator) else { return }
            self.registryChanged(iterator)
        }
        unsafe self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        do {
            for kind in [kIOMatchedNotification, kIOTerminatedNotification] {
                let iterator = unsafe try notifications.register(port, kind, naturalSwitchRegistryChanged, context)
                iterators.append(iterator)
                drain(iterator)
            }
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        if let registration { Self.receivers.removeValue(forKey: registration) }
        registration = nil
        pending?.cancel()
        pending = nil
        iterators.forEach(notifications.release)
        iterators.removeAll()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port = unsafe port { unsafe notifications.destroy(port) }
        source = nil
        unsafe port = nil
    }

    func snapshot() throws -> [HIDDevice] {
        var iterator: io_iterator_t = 0
        let status = unsafe IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iterator)
        guard status == KERN_SUCCESS else { throw NaturalSwitchError.registry(status) }
        defer { IOObjectRelease(iterator) }
        var devices: [HIDDevice] = []
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            var raw: Unmanaged<CFMutableDictionary>?
            let propertyStatus = unsafe IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0)
            if propertyStatus == kIOReturnNoDevice || propertyStatus == kIOReturnNotFound { continue }
            guard propertyStatus == KERN_SUCCESS, let properties = unsafe raw?.takeRetainedValue() as NSMutableDictionary? else {
                throw NaturalSwitchError.registry(propertyStatus)
            }
            for key in [kIOHIDTransportKey, kIOHIDBuiltInKey, kIOHIDVirtualHIDevice] where properties[key] == nil {
                properties[key] = unsafe IORegistryEntrySearchCFProperty(
                    service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                    UInt32(kIORegistryIterateParents | kIORegistryIterateRecursively)
                )
            }
            if properties[kIOHIDPointerAccelerationTypeKey] == nil {
                properties[kIOHIDPointerAccelerationTypeKey] = unsafe IORegistryEntrySearchCFProperty(
                    service, kIOServicePlane, kIOHIDPointerAccelerationTypeKey as CFString,
                    kCFAllocatorDefault, UInt32(kIORegistryIterateRecursively)
                )
            }
            devices.append(HIDDevice(properties: properties))
        }
        return devices
    }

    private func registryChanged(_ iterator: io_iterator_t) {
        drain(iterator)
        scheduleRefresh()
    }

    private func drain(_ iterator: io_iterator_t) {
        while case let object = notifications.next(iterator), object != 0 { notifications.release(object) }
    }

    private func scheduleRefresh() {
        guard registration != nil, pending == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.registration != nil else { return }
                self.pending = nil
                self.onChange?()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(100), execute: work)
    }
}
