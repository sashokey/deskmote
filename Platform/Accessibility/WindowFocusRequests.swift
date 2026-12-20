import AppKit
import ApplicationServices
import Foundation

struct WindowFocusRequests: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess
    let focusBackend: any WindowFocusRequesting

    @discardableResult
    func activateApplication(pid: pid_t, windowID: CGWindowID? = nil, element: AXUIElement? = nil) -> Bool {
        guard access.canAct(pid: pid, windowID: windowID, element: element) else { return false }
        let accepted = system.activate(pid)
        return accepted
    }

    func raiseForActivation(_ element: AXUIElement) {
        _ = access.reader.accessibility.perform(element, kAXRaiseAction as CFString)
    }

    func confirmFocused(
        pid: pid_t, windowID: CGWindowID?, element: AXUIElement? = nil,
        timeout: TimeInterval, pollIntervalMicroseconds: useconds_t = 10_000, requiresRestored: Bool = false,
        owningApplication: ApplicationIdentity? = nil,
        restoredWindowNumber: (() -> CGWindowID?)? = nil,
        onRestoredFocus: ((WindowFocusConfirmation) -> Void)? = nil
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        repeat {
            guard access.isCurrent else { return false }
            let windowID = restoredWindowNumber.map { $0() } ?? windowID
            let remaining = max(0.001, deadline - ProcessInfo.processInfo.systemUptime)
            let observedAt = onRestoredFocus.map { _ in ProcessInfo.processInfo.systemUptime }
            let focused: AXUIElement?
            if restoredWindowNumber != nil, windowID == nil {
                focused = nil
            } else if system.app(pid)?.isActive == true {
                focused = AXWindowFocus(session: access.reader).focusedWindow(forPID: pid, messagingTimeout: min(remaining, 0.025))
            } else if WindowCommandIdentity.isActive(owningApplication, in: system), let windowID {
                let observation = AXWindowFocus(session: access.reader).systemFocusedWindowRead(
                    messagingTimeout: min(remaining, 0.025), cancellation: access.cancellation)
                if case let .window(focusedPID, focusedID) = observation.result,
                   focusedPID == pid, focusedID == windowID {
                    focused = observation.windowElement?.e
                } else { focused = nil }
            } else { focused = nil }
            if let focused, access.reader.accessibility.pid(focused) == pid {
                let matches: Bool
                if let element, CFEqual(focused, element) { matches = true }
                else if let windowID {
                    matches = access.reader.matchesCGWindowID(windowID, element: focused,
                        messagingTimeout: min(max(0.001, deadline - ProcessInfo.processInfo.systemUptime), 0.025)) == true
                } else { matches = false }
                if matches {
                    var restored = !requiresRestored
                    if requiresRestored {
                        _ = access.reader.accessibility.setTimeout(focused, Float(min(remaining, 0.025)))
                        restored = access.reader.boolAttribute(kAXMinimizedAttribute as CFString, from: focused, maxAttempts: 1) == false
                    }
                    if restored, access.canAct(pid: pid, windowID: windowID, element: focused),
                       system.app(pid)?.isActive == true || WindowCommandIdentity.isActive(owningApplication, in: system) {
                        if let onRestoredFocus, let observedAt, let windowID, windowID != 0,
                           let element, CFEqual(focused, element), access.isCurrent {
                            onRestoredFocus(WindowFocusConfirmation(pid: pid, windowID: windowID, element: AXElementKey(e: focused),
                                                                    observedAt: observedAt))
                        }
                        return true
                    }
                }
            }
            guard access.isCurrent else { return false }
            let wait = min(Double(pollIntervalMicroseconds) / 1_000_000,
                           deadline - ProcessInfo.processInfo.systemUptime)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    func focusAfterHandoff(pid: pid_t, windowID: CGWindowID, element: AXUIElement?,
                           stillRelevant: () -> Bool) -> Bool {
        func authorized() -> Bool {
            access.isCurrent && stillRelevant() && access.canAct(pid: pid, windowID: windowID, element: element)
        }
        guard authorized() else { return false }
        let switched = focusBackend.setFrontmost(pid: pid, windowID: windowID, mode: WindowFocusRequests.kCPSNoWindows)
        guard switched || activateApplicationViaAccessibility(pid: pid, authorized: authorized) else { return false }
        guard authorized(), focusBackend.makeKey(pid: pid, windowID: windowID) else { return false }
        return confirmFocused(pid: pid, windowID: windowID, element: element, timeout: 0.1)
    }

    private func activateApplicationViaAccessibility(pid: pid_t, authorized: () -> Bool) -> Bool {
        let app = access.reader.accessibility.application(pid)
        _ = access.reader.accessibility.setTimeout(app, 0.2)
        guard authorized() else { return false }
        return access.reader.accessibility.set(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
    }

    static let kCPSUserGenerated: UInt32 = 0x200
    static let kCPSNoWindows: UInt32 = 0x400

    @discardableResult
    func postSkyLightFrontSwitchOnly(
        pid: pid_t, windowID: CGWindowID,
        mode: UInt32 = WindowFocusRequests.kCPSUserGenerated,
        element: AXUIElement?
    ) -> Bool {
        guard access.canAct(pid: pid, windowID: windowID, element: element) else { return false }
        return focusBackend.setFrontmost(pid: pid, windowID: windowID, mode: mode)
    }

    @discardableResult
    func postSkyLightWindowFocus(pid: pid_t, windowID: CGWindowID, element: AXUIElement) -> Bool {
        let switched = postSkyLightFrontSwitchOnly(pid: pid, windowID: windowID, element: element)
        guard switched else { return false }
        let madeKey = postSkyLightMakeKeyDown(pid: pid, windowID: windowID, element: element)
        return madeKey
    }

    @discardableResult
    func postSkyLightMakeKeyDown(pid: pid_t, windowID: CGWindowID, element: AXUIElement?) -> Bool {
        guard access.canAct(pid: pid, windowID: windowID, element: element) else { return false }
        return focusBackend.makeKey(pid: pid, windowID: windowID)
    }

    @discardableResult
    func requestWindowFocusViaSkyLight(_ handle: AXActionHandle) -> Bool {
        guard let windowID = handle.cgWindowID ?? access.reader.cgWindowID(for: handle.element) else { return false }
        return postSkyLightWindowFocus(pid: handle.pid, windowID: windowID, element: handle.element)
    }

}

struct WindowCommandFocusProbe: Sendable {
    let reader: AXWindowReader
    let system: any WindowSystemAccess

    func hasNativeFocus(_ record: WindowRecord, cancellation: OperationCancellation) -> WindowCommandFocus {
        guard !cancellation.isCancelled, let windowID = record.cgWindowID,
              WindowCommandIdentity.validateProcess(record, system: system) else { return .unfocused }
        let (reader, tracking) = self.reader.trackingDenial()
        let focused: AXElementKey?
        if system.app(record.pid)?.isActive == true {
            let observation = reader.focusedWindowRead(forPID: record.pid, messagingTimeout: 0.05,
                                                       cancellation: cancellation)
            if observation.result == .unread(.apiDisabled) || tracking.wasDenied { return .accessDenied }
            guard observation.result == .window(windowID), system.app(record.pid)?.isActive == true else { return .unfocused }
            focused = observation.windowElement
        } else if WindowCommandIdentity.isActive(record.owningApplication, in: system) {
            let observation = reader.systemFocusedWindowRead(messagingTimeout: 0.05, cancellation: cancellation)
            if observation.result == .unread(.apiDisabled) || tracking.wasDenied { return .accessDenied }
            guard observation.result == .window(pid: record.pid, windowID: windowID),
                  WindowCommandIdentity.isActive(record.owningApplication, in: system) else { return .unfocused }
            focused = observation.windowElement
        } else {
            return .unfocused
        }
        return !cancellation.isCancelled && (record.actionTarget.map { $0.element == focused } ?? true)
            ? .focused : .unfocused
    }
}
