import ApplicationServices
import Foundation

protocol WindowFocusRequesting: Sendable {
    func setFrontmost(pid: pid_t, windowID: CGWindowID, mode: UInt32) -> Bool
    func makeKey(pid: pid_t, windowID: CGWindowID) -> Bool
}

struct SkyLightWindowFocus: WindowFocusRequesting {
    private let frontRequest: @Sendable (pid_t, CGWindowID, UInt32) -> Int32?
    private let keyRequest: @Sendable (pid_t, CGWindowID) -> Int32?

    init(frontRequest: (@Sendable (pid_t, CGWindowID, UInt32) -> Int32?)? = nil,
         keyRequest: (@Sendable (pid_t, CGWindowID) -> Int32?)? = nil) {
        self.frontRequest = frontRequest ?? Self.setFrontmostNative
        self.keyRequest = keyRequest ?? Self.makeKeyNative
    }

    func setFrontmost(pid: pid_t, windowID: CGWindowID, mode: UInt32) -> Bool {
        frontRequest(pid, windowID, mode) == CGError.success.rawValue
    }

    func makeKey(pid: pid_t, windowID: CGWindowID) -> Bool {
        keyRequest(pid, windowID) == CGError.success.rawValue
    }

    private typealias GetProcess = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias SetFront = @convention(c) (UnsafePointer<ProcessSerialNumber>, UInt32, UInt32) -> Int32
    private typealias PostEvent = @convention(c) (UnsafePointer<ProcessSerialNumber>, UnsafePointer<UInt8>) -> Int32

    private static let getProcess: GetProcess? = {
        for path in ["/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
                     "/System/Library/Frameworks/CoreServices.framework/CoreServices"] {
            guard let library = unsafe dlopen(path, RTLD_LAZY) else { continue }
            if let symbol = unsafe dlsym(library, "GetProcessForPID") { return unsafe unsafeBitCast(symbol, to: GetProcess.self) }
            unsafe dlclose(library)
        }
        return nil
    }()

    private static let functions: (front: SetFront, post: PostEvent)? = {
        guard WindowPlatformABI.isValidated, let library = unsafe dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY) else { return nil }
        guard let front = unsafe dlsym(library, "_SLPSSetFrontProcessWithOptions"),
              let post = unsafe dlsym(library, "SLPSPostEventRecordTo") else {
            unsafe dlclose(library)
            return nil
        }
        return unsafe (unsafeBitCast(front, to: SetFront.self), unsafeBitCast(post, to: PostEvent.self))
    }()

    private static let serialNumbers = ProcessGenerationCache<ProcessSerialNumber>()

    private static func serialNumber(for pid: pid_t) -> ProcessSerialNumber? {
        guard let getProcess = unsafe getProcess else { return nil }
        var serial = ProcessSerialNumber()
        if unsafe getProcess(pid, &serial) == noErr {
            serialNumbers.remember(serial, for: pid)
            return serial
        }
        return serialNumbers.value(for: pid)
    }

    private static func setFrontmostNative(pid: pid_t, windowID: CGWindowID, mode: UInt32) -> Int32? {
        guard let functions = unsafe functions, var serial = serialNumber(for: pid) else { return nil }
        return unsafe functions.front(&serial, windowID, mode)
    }

    private static func makeKeyNative(pid: pid_t, windowID: CGWindowID) -> Int32? {
        guard let functions = unsafe functions, var serial = serialNumber(for: pid) else { return nil }
        let event = eventRecord(windowID: windowID)
        return unsafe functions.post(&serial, event)
    }

    static func eventRecord(windowID: CGWindowID) -> [UInt8] {
        var event = [UInt8](repeating: 0, count: 0x100)
        event[0x04] = 0xf8
        event[0x08] = 0x01
        event[0x3a] = 0x10
        let coordinate = Double(300_000).bitPattern
        for index in 0..<MemoryLayout<UInt64>.size {
            let byte = UInt8(truncatingIfNeeded: coordinate >> (8 * index))
            event[0x20 + index] = byte
            event[0x28 + index] = byte
        }
        for index in 0..<MemoryLayout<CGWindowID>.size {
            event[0x3c + index] = UInt8(truncatingIfNeeded: windowID >> (8 * index))
        }
        return event
    }
}

enum WindowActivationAttempt {
    static func run(requestPrivateFocus: () -> Bool, raise: () -> Void,
                    activateApplication: () -> Void, confirm: (TimeInterval) -> Bool,
                    timeout: TimeInterval, isCancelled: () -> Bool = { false }) -> Bool {
        guard !isCancelled() else { return false }
        let accepted = requestPrivateFocus()
        guard !isCancelled() else { return false }
        raise()
        if confirm(accepted ? min(0.1, timeout) : 0) { return true }
        guard !isCancelled() else { return false }
        activateApplication()
        guard !isCancelled() else { return false }
        raise()
        return confirm(timeout)
    }
}
