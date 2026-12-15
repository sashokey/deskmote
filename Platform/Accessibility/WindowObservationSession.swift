import ApplicationServices
import Foundation
import Synchronization

protocol WindowObservationSession: Sendable {
    func add(_ notification: String, element: AXElementKey?) -> AXError
    @discardableResult
    func remove(_ notification: String, element: AXElementKey) -> AXError
    @MainActor func attach()
    @MainActor func detach()
}

@MainActor
final class AXWindowObservationSession: WindowObservationSession {
    private final class Callback: Sendable {
        let receive: @Sendable (AXElementKey, String) -> Void
        init(_ receive: @escaping @Sendable (AXElementKey, String) -> Void) { self.receive = receive }
    }

    private nonisolated let observer: Mutex<AXObserver>
    private nonisolated let application: AXElementKey
    private nonisolated let callback: Callback
    private var attachedSource: CFRunLoopSource?

    nonisolated init?(pid: pid_t, receive: @escaping @Sendable (AXElementKey, String) -> Void) {
        var observer: AXObserver?
        let result = unsafe AXObserverCreate(pid, { _, element, notification, refcon in
            guard let refcon = unsafe refcon else { return }
            let callback = unsafe Unmanaged<Callback>.fromOpaque(refcon).takeUnretainedValue()
            callback.receive(AXElementKey(e: element), notification as String)
        }, &observer)
        guard result == .success, let observer else {
            return nil
        }
        self.observer = Mutex(observer)
        application = AXElementKey(e: AXUIElementCreateApplication(pid))
        callback = Callback(receive)
    }

    nonisolated func add(_ notification: String, element: AXElementKey?) -> AXError {
        observer.withLock { observer in
            let target = (element ?? application).e
            let timeout = AXUIElementSetMessagingTimeout(target, 0.05)
            guard timeout != .apiDisabled else { return timeout }
            return unsafe AXObserverAddNotification(observer, target, notification as CFString,
                                             Unmanaged.passUnretained(callback).toOpaque())
        }
    }

    @discardableResult
    nonisolated func remove(_ notification: String, element: AXElementKey) -> AXError {
        observer.withLock { observer in
            let timeout = AXUIElementSetMessagingTimeout(element.e, 0.05)
            guard timeout != .apiDisabled else { return timeout }
            return AXObserverRemoveNotification(observer, element.e, notification as CFString)
        }
    }

    func attach() {
        guard attachedSource == nil else { return }
        let source = observer.withLock { AXObserverGetRunLoopSource($0) }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        attachedSource = source
    }

    func detach() {
        guard let attachedSource else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), attachedSource, .commonModes)
        self.attachedSource = nil
    }

    isolated deinit { detach() }
}
