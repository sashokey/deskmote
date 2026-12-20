import AppKit
import ApplicationServices
import Foundation

struct WindowActivation: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess
    let focus: WindowFocusRequests

    func activate(_ handle: AXActionHandle, record: WindowRecord, snapshot: DockSnapshot,
                  forcedMinimizedPrior: Bool, isFinderWindow: Bool, onRestoredFocus: ((WindowFocusConfirmation) -> Void)?) -> Bool {
        let effectiveKnownMinimized = forcedMinimizedPrior || record.status == .minimized
        let earlyFocus: CGWindowID?
        if !forcedMinimizedPrior, let number = record.cgWindowID,
           record.status == .active || record.status == .inactive,
           system.app(record.pid)?.isActive != true, focus.requestWindowFocusViaSkyLight(handle) {
            earlyFocus = number
        } else {
            earlyFocus = nil
        }
        let restoreFocusObserver: ((WindowFocusConfirmation) -> Void)?
        if let expected = record.actionTarget?.element, let onRestoredFocus,
           record.status == .minimized || !forcedMinimizedPrior {
            restoreFocusObserver = { confirmation in
                if confirmation.element == expected { onRestoredFocus(confirmation) }
            }
        } else {
            restoreFocusObserver = nil
        }
        return activate(
            handle,
            confirmationTimeout: effectiveKnownMinimized ? 0.9 : (isFinderWindow ? 0.6 : 0.2),
            knownCGWindowID: record.cgWindowID,
            earlyFocus: earlyFocus,
            knownMinimized: effectiveKnownMinimized,
            preActivateForRestore: effectiveKnownMinimized
                && MinimizedRestorePreActivation.canPreActivate(snapshot: snapshot, target: record),
            awaitOnScreenBeforeFocus: forcedMinimizedPrior,
            owningApplication: record.owningApplication,
            rebindAfterRestore: record.actionTarget != nil,
            onRestoredFocus: restoreFocusObserver
        )
    }

    func activateAppWithWindowRecovery(pid: Int32) -> Bool {
        let liveWindows: [AXWindowSnapshot]
        switch AXWindowInventory(session: access.reader).readWindows(forPID: pid, messagingTimeout: 0.3) {
        case .success(let windows): liveWindows = windows
        case .unread: liveWindows = []
        }
        if let window = liveWindows.first(where: { !$0.isMinimized }),
           access.canAct(pid: pid, windowID: window.cgWindowID, element: window.element) {
            focus.raiseForActivation(window.element)
            return focus.activateApplication(pid: pid)
        }

        return false
    }

    func activate(
        _ handle: AXActionHandle,
        confirmationTimeout: TimeInterval = 0.6,
        pollIntervalMicroseconds: useconds_t = 10_000,
        knownCGWindowID: CGWindowID? = nil,
        earlyFocus: CGWindowID? = nil,
        knownMinimized: Bool = false,
        preActivateForRestore: Bool = false,
        awaitOnScreenBeforeFocus: Bool = false,
        owningApplication: ApplicationIdentity? = nil,
        rebindAfterRestore: Bool = false,
        onRestoredFocus: ((WindowFocusConfirmation) -> Void)? = nil
    ) -> Bool {
        var restoration = WindowRestoration(handle: handle, access: access, system: system, focus: focus,
                                            knownMinimized: knownMinimized, knownCGWindowID: knownCGWindowID,
                                            confirmationTimeout: confirmationTimeout)
        guard restoration.waitsForCurrentHandle() else { return false }
        let wasMinimized = restoration.restoreIfNeeded(preActivateForRestore: preActivateForRestore,
                                                       awaitOnScreenBeforeFocus: awaitOnScreenBeforeFocus,
                                                       rebindAfterRestore: rebindAfterRestore)

        return WindowActivationAttempt.run(
            requestPrivateFocus: {
                if !wasMinimized, let earlyFocus, earlyFocus == restoration.handle.cgWindowID { return true }
                if let focusedReboundWindow = restoration.focusedReboundWindow, focusedReboundWindow == restoration.handle.cgWindowID { return true }
                return focus.requestWindowFocusViaSkyLight(restoration.handle)
            },
            raise: { if access.canAct(on: restoration.handle) { focus.raiseForActivation(restoration.handle.element) } },
            activateApplication: {
                _ = focus.activateApplication(pid: restoration.handle.pid, windowID: restoration.handle.cgWindowID, element: restoration.handle.element)
            },
            confirm: { timeout in
                return focus.confirmFocused(pid: restoration.handle.pid, windowID: restoration.handle.cgWindowID, element: restoration.handle.element,
                               timeout: timeout, pollIntervalMicroseconds: pollIntervalMicroseconds,
                               requiresRestored: wasMinimized, owningApplication: owningApplication,
                               restoredWindowNumber: restoration.canRebind ? { restoration.revalidateHandle() ? restoration.handle.cgWindowID : nil } : nil,
                               onRestoredFocus: wasMinimized ? onRestoredFocus : nil)
            },
            timeout: confirmationTimeout,
            isCancelled: { !restoration.waitsForCurrentHandle() }
        )
    }
}

private struct WindowRestoration {
    private let access: AXCommandAccess
    private let system: any WindowSystemAccess
    private let focus: WindowFocusRequests
    private let knownMinimized: Bool
    private let knownCGWindowID: CGWindowID?
    private let confirmationTimeout: TimeInterval
    private(set) var handle: AXActionHandle
    private(set) var canRebind = false
    private(set) var focusedReboundWindow: CGWindowID?
    private var restoredNumber: CGWindowID?
    private var rebindDeadline: TimeInterval = 0
    private var visibleRetryDeadline: TimeInterval?

    init(handle: AXActionHandle, access: AXCommandAccess, system: any WindowSystemAccess,
         focus: WindowFocusRequests, knownMinimized: Bool, knownCGWindowID: CGWindowID?,
         confirmationTimeout: TimeInterval) {
        self.handle = handle
        self.access = access
        self.system = system
        self.focus = focus
        self.knownMinimized = knownMinimized
        self.knownCGWindowID = knownCGWindowID
        self.confirmationTimeout = confirmationTimeout
        restoredNumber = knownCGWindowID
    }

    mutating func restoreIfNeeded(preActivateForRestore: Bool, awaitOnScreenBeforeFocus: Bool,
                                  rebindAfterRestore: Bool) -> Bool {
        let wasMinimized = knownMinimized || access.reader.boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element) == true
        if wasMinimized {
            if preActivateForRestore, let wid = knownCGWindowID {
                focus.postSkyLightFrontSwitchOnly(pid: handle.pid, windowID: wid, element: handle.element)
            }
            let restored = access.setMinimized(false, for: handle) == .success
            if rebindAfterRestore, access.isCurrent {
                let readBudget = OperationReadBudget(maximumDuration: 0.05, cancellation: access.cancellation)
                canRebind = restored || access.reader.withOperationBudget(readBudget)
                    .boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element, maxAttempts: 1) == false
                rebindDeadline = ProcessInfo.processInfo.systemUptime + min(0.9, max(0, confirmationTimeout))
            }
            if (awaitOnScreenBeforeFocus && !preActivateForRestore) || (canRebind && !revalidateHandle()) {
                waitForWindowOnScreen()
            }
            if revalidateHandle() {
                _ = access.reader.accessibility.set(handle.element, kAXMainAttribute as CFString, kCFBooleanTrue)
            }
        }
        return wasMinimized
    }

    mutating func revalidateHandle() -> Bool {
        if access.canAct(on: handle) { return true }
        guard canRebind, access.isCurrent else { return false }
        let readBudget = OperationReadBudget(maximumDuration: 0.05, cancellation: access.cancellation)
        guard let number = access.reader.withOperationBudget(readBudget).cgWindowID(
            for: handle.element, maxAttempts: 1, messagingTimeout: 0.05
        ), number != handle.cgWindowID, readBudget.canContinue else { return false }
        var rebound = handle
        rebound.cgWindowID = number
        guard access.canAct(on: rebound) else { return false }
        handle = rebound
        restoredNumber = number
        if focus.postSkyLightWindowFocus(pid: handle.pid, windowID: number, element: handle.element) {
            focusedReboundWindow = number
        }
        return true
    }

    mutating func waitsForCurrentHandle() -> Bool {
        while !revalidateHandle() {
            guard access.isCurrent else { return false }
            let now = ProcessInfo.processInfo.systemUptime
            if canRebind {
                guard now < rebindDeadline else { return false }
            } else {
                guard !knownMinimized, knownCGWindowID != nil, access.canAct(pid: handle.pid) else { return false }
                if visibleRetryDeadline == nil {
                    visibleRetryDeadline = now + min(0.15, max(0, confirmationTimeout))
                }
                guard let visibleRetryDeadline, now < visibleRetryDeadline else { return false }
            }
            usleep(2_000)
        }
        return true
    }

    private mutating func waitForWindowOnScreen() {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.9
        repeat {
            guard access.isCurrent else { return }
            if revalidateHandle(), let windowID = restoredNumber, let list = system.windowDescriptions(for: [windowID]),
               let info = list.first,
               (info.isOnScreen) == true,
               (info.layer) == 0 {
                return
            }
            usleep(2_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
    }
}
