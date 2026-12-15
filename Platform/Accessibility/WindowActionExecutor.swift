import AppKit
import ApplicationServices
import Foundation


struct WindowApplicationState: Sendable {
    let isActive: Bool
    let isHidden: Bool
    let isTerminated: Bool
    let activationPolicy: NSApplication.ActivationPolicy
    let bundleURL: URL?
    let bundleIdentifier: String?
    var origin: ApplicationOrigin? { ApplicationOrigin(bundleURL: bundleURL) }

    init(isActive: Bool, isHidden: Bool, isTerminated: Bool, activationPolicy: NSApplication.ActivationPolicy,
         bundleURL: URL?, bundleIdentifier: String? = nil) {
        self.isActive = isActive
        self.isHidden = isHidden
        self.isTerminated = isTerminated
        self.activationPolicy = activationPolicy
        self.bundleURL = bundleURL
        self.bundleIdentifier = bundleIdentifier
    }
}

protocol WindowSystemAccess: Sendable {
    func frontmostPID() -> pid_t?
    func generation(_ pid: pid_t) -> ProcessGeneration?
    func app(_ pid: pid_t) -> WindowApplicationState?
    func activate(_ pid: pid_t) -> Bool
    func unhide(_ pid: pid_t)
    func terminate(_ pid: pid_t, generation: ProcessGeneration, origin: ApplicationOrigin?) -> Bool
    func windowInfo(_ options: CGWindowListOption, _ relative: CGWindowID) -> [[String: Any]]?
    func windowDescriptions(for ids: [CGWindowID]) -> [[String: Any]]?
}

struct NativeWindowSystem: WindowSystemAccess {
    func frontmostPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    func generation(_ pid: pid_t) -> ProcessGeneration? { ProcessLiveness.startTime(pid: pid).map(ProcessGeneration.init) }
    func app(_ pid: pid_t) -> WindowApplicationState? {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return nil }
        return WindowApplicationState(isActive: app.isActive, isHidden: app.isHidden, isTerminated: app.isTerminated,
            activationPolicy: app.activationPolicy, bundleURL: app.bundleURL, bundleIdentifier: app.bundleIdentifier)
    }
    func activate(_ pid: pid_t) -> Bool { NSRunningApplication(processIdentifier: pid)?.activate(options: []) ?? false }
    func unhide(_ pid: pid_t) { NSRunningApplication(processIdentifier: pid)?.unhide() }
    func terminate(_ pid: pid_t, generation expected: ProcessGeneration, origin: ApplicationOrigin?) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              ApplicationOrigin(bundleURL: app.bundleURL) == origin, generation(pid) == expected else { return false }
        return app.terminate()
    }
    func windowInfo(_ options: CGWindowListOption, _ relative: CGWindowID) -> [[String: Any]]? {
        CGWindowListCopyWindowInfo(options, relative) as? [[String: Any]]
    }
    func windowDescriptions(for ids: [CGWindowID]) -> [[String: Any]]? {
        guard !ids.isEmpty else { return [] }
        var values = unsafe ids.map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = values.withUnsafeMutableBufferPointer({ unsafe CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }) else { return nil }
        return CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]]
    }
}

enum WindowCommandIdentity {
    static func permitsProcess(_ record: WindowRecord, currentGeneration: ProcessGeneration?) -> Bool {
        guard let expected = record.processGeneration else { return false }
        return expected == currentGeneration
    }

    static func permits(_ record: WindowRecord, currentGeneration: ProcessGeneration?, ownerPID: Int32?,
                        accessibilityOwnerPID: Int32? = nil, accessibilityWindowID: CGWindowID? = nil) -> Bool {
        guard permitsProcess(record, currentGeneration: currentGeneration) else { return false }
        guard let windowID = record.cgWindowID else { return true }
        if let ownerPID, ownerPID != record.pid { return false }
        if accessibilityOwnerPID != nil || accessibilityWindowID != nil {
            return accessibilityOwnerPID == record.pid && accessibilityWindowID == windowID
        }
        return ownerPID == record.pid
    }

    static func validateProcess(_ record: WindowRecord, system: any WindowSystemAccess = NativeWindowSystem()) -> Bool {
        permitsProcess(record, currentGeneration: system.generation(record.pid))
    }

    static func permitsElement(_ record: WindowRecord, element: AXUIElement?) -> Bool {
        guard let expected = record.actionTarget?.element else { return true }
        guard let element else { return false }
        return expected == AXElementKey(e: element)
    }

    static func validate(_ record: WindowRecord, element: AXUIElement? = nil,
                         reader: AXWindowReader = AXWindowReader(), system: any WindowSystemAccess = NativeWindowSystem(),
                         requiresCGOwner: Bool = false) -> Bool {
        let generation = system.generation(record.pid)
        guard permitsProcess(record, currentGeneration: generation),
              permitsElement(record, element: element) else { return false }
        var accessibilityPID: pid_t?
        if let element {
            accessibilityPID = reader.accessibility.pid(element)
            guard accessibilityPID == record.pid else { return false }
        }
        let owner = record.cgWindowID.flatMap { ownerPID(for: $0, in: system.windowDescriptions(for: [$0])) }
        guard !requiresCGOwner || owner == record.pid else { return false }
        let accessibilityWindowID = record.cgWindowID == nil ? nil : element.flatMap {
            reader.cgWindowID(for: $0, maxAttempts: 1, messagingTimeout: 0.05)
        }
        return permits(record, currentGeneration: generation, ownerPID: owner,
                       accessibilityOwnerPID: accessibilityPID, accessibilityWindowID: accessibilityWindowID)
    }

    fileprivate static func ownerPID(for windowID: CGWindowID, in descriptions: [[String: Any]]?) -> pid_t? {
        guard let value = descriptions?.first(where: { nativeWindowNumber(in: $0) == windowID }),
              let number = value[kCGWindowOwnerPID as String] as? NSNumber else { return nil }
        return pid_t(exactly: number.int64Value)
    }
}

struct AccessibilityWindowActionExecutor: Sendable {
    private let reader: AXWindowReader
    private let system: any WindowSystemAccess
    private let focusBackend: any WindowFocusRequesting
    private let cancellation: OperationCancellation
    private let budget: OperationReadBudget?
    private let authorization: @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool

    init(reader: AXWindowReader = AXWindowReader(),
         focusBackend: any WindowFocusRequesting = SkyLightWindowFocus(),
         system: any WindowSystemAccess = NativeWindowSystem(),
         cancellation: OperationCancellation = OperationCancellation(),
         budget: OperationReadBudget? = nil,
         authorization: @escaping @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool = { _, _, _ in true }) {
        self.reader = budget.map { reader.withOperationBudget($0) } ?? reader
        self.system = system
        self.focusBackend = focusBackend
        self.cancellation = cancellation
        self.budget = budget
        self.authorization = authorization
    }

    var isCurrent: Bool { !cancellation.isCancelled && !reader.wasDenied }

    func withCancellation(_ cancellation: OperationCancellation, budget: OperationReadBudget? = nil,
                          reader scopedReader: AXWindowReader? = nil,
                          authorization: @escaping @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool) -> Self {
        Self(reader: scopedReader ?? reader, focusBackend: focusBackend, system: system,
             cancellation: cancellation, budget: budget, authorization: authorization)
    }

    private func withBudget(_ budget: OperationReadBudget) -> Self {
        Self(reader: reader, focusBackend: focusBackend, system: system,
             cancellation: cancellation, budget: budget, authorization: authorization)
    }

    private func prepare(_ element: AXUIElement) -> Bool {
        let remaining = budget?.remaining ?? 0.1
        guard isCurrent, remaining > 0,
              reader.accessibility.setTimeout(element, Float(min(0.1, remaining))) == .success else { return false }
        return isCurrent && budget?.canContinue != false
    }

    private func canAct(pid: pid_t, windowID: CGWindowID? = nil, element: AXUIElement? = nil) -> Bool {
        isCurrent && budget?.canContinue != false
            && authorization(pid, windowID, element)
            && isCurrent && budget?.canContinue != false
    }

    fileprivate func canAct(on handle: WindowHandle) -> Bool {
        canAct(pid: handle.pid, windowID: handle.cgWindowID ?? reader.cgWindowID(for: handle.element),
               element: handle.element)
    }

    @discardableResult
    func activateApplication(pid: pid_t, windowID: CGWindowID? = nil, element: AXUIElement? = nil) -> Bool {
        guard canAct(pid: pid, windowID: windowID, element: element) else { return false }
        let accepted = system.activate(pid)
        return accepted
    }

    enum MinimizeResult {
        case confirmed
        case buttonUnavailable
        case awaitingConfirmation
        case acceptedUnchanged
        case rejected

        var success: Bool { self == .confirmed }
    }

    struct WindowHandle {
        let pid: Int32
        let title: String?
        let bounds: CGRect?
        fileprivate let element: AXUIElement
        var cgWindowID: CGWindowID? = nil

        static func captured(from window: AXWindowSnapshot) -> Self {
            Self(pid: window.pid, title: window.title, bounds: window.bounds,
                 element: window.element, cgWindowID: window.cgWindowID)
        }
    }

    func captureHandleFromCache(
        _ cgWindowID: CGWindowID,
        pid: Int32,
        title: String?,
        bounds: CGRect?,
        expectedElement: AXElementKey? = nil
    ) -> WindowHandle? {
        guard isCurrent, budget?.canContinue != false else { return nil }
        guard let element = AXElementCache.shared.element(pid: pid, cgWindowID: cgWindowID) else {
            return nil
        }
        if let expectedElement, AXElementKey(e: element) != expectedElement { return nil }
        let matches = reader.matchesCGWindowID(cgWindowID, element: element, messagingTimeout: 0.05)
        guard isCurrent else { return nil }
        switch matches {
        case .some(true):
            return WindowHandle(pid: pid, title: title, bounds: bounds, element: element, cgWindowID: cgWindowID)
        case .some(false):
            AXElementCache.shared.remove(pid: pid, cgWindowID: cgWindowID, matching: element)
            return nil
        case .none:
            return nil
        }
    }

    func captureHandleByCGWindowID(
        _ cgWindowID: CGWindowID,
        pid: Int32,
        title: String?,
        bounds: CGRect?,
        expectedElement: AXElementKey? = nil
    ) -> WindowHandle? {
        guard isCurrent, budget?.canContinue != false else { return nil }
        let captureBudget = budget?.limited(to: 0.1)
            ?? OperationReadBudget(maximumDuration: 0.1, cancellation: cancellation)
        guard let handle = reader.withOperationBudget(captureBudget).captureHandle(
            forPID: pid,
            cgWindowID: cgWindowID,
            messagingTimeout: 0.1,
            expectedElement: expectedElement
        ) else { return nil }
        return Self.fastHandle(
            from: handle,
            target: AXWindowTarget(pid: pid, title: title, bounds: bounds, cgWindowID: cgWindowID)
        )
    }

    static func fastHandle(from handle: AXWindowHandle, target: AXWindowTarget) -> WindowHandle {
        return WindowHandle(
            pid: target.pid,
            title: target.title,
            bounds: target.bounds,
            element: handle.element,
            cgWindowID: target.cgWindowID
        )
    }

    func activateAppWithWindowRecovery(pid: Int32) -> Bool {
        let liveWindows: [AXWindowSnapshot]
        switch reader.inventoryWindows(forPID: pid, messagingTimeout: 0.3) {
        case .success(let windows): liveWindows = windows
        case .unread: liveWindows = []
        }
        if let window = liveWindows.first(where: { !$0.isMinimized }),
           canAct(pid: pid, windowID: window.cgWindowID, element: window.element) {
            raiseForActivation(window.element)
            return activateApplication(pid: pid)
        }

        return false
    }

    func captureHandle(
        for target: AXWindowTarget,
        attempts: Int = 1,
        retryIntervalMicroseconds: useconds_t = 0
    ) -> WindowHandle? {
        guard let handle = reader.captureHandle(
            for: target,
            attempts: attempts,
            retryIntervalMicroseconds: retryIntervalMicroseconds,
            messagingTimeout: 0.5,
            cancellation: cancellation
        ) else {
            return nil
        }
        return WindowHandle(
            pid: target.pid,
            title: handle.title,
            bounds: handle.bounds,
            element: handle.element,
            cgWindowID: target.cgWindowID
        )
    }

    private func minimizeButton(for handle: WindowHandle) -> AXUIElement? {
        for _ in 0..<2 {
            guard canAct(on: handle), prepare(handle.element) else { return nil }
            let (result, value) = reader.accessibility.copy(handle.element, kAXMinimizeButtonAttribute as CFString)
            guard isCurrent, budget?.canContinue != false else { return nil }
            if result == .success {
                return AXWindowReader.validatedElement(value)
            }
            guard result == .cannotComplete else { return nil }
            let wait = min(0.02, budget?.remaining ?? 0.02)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        }
        return nil
    }

    func minimize(_ handle: WindowHandle) -> MinimizeResult {
        guard budget != nil else {
            return withBudget(OperationReadBudget(maximumDuration: 3, cancellation: cancellation)).minimize(handle)
        }
        guard let write = setMinimized(true, for: handle) else { return .buttonUnavailable }
        switch write {
        case .success: return verifyMinimization(handle, pending: .acceptedUnchanged)
        case .cannotComplete: return verifyMinimization(handle)
        default: return pressMinimizeButton(for: handle)
        }
    }

    private func pressMinimizeButton(for handle: WindowHandle) -> MinimizeResult {
        guard let button = minimizeButton(for: handle) else {
            return verifyMinimization(handle).success ? .confirmed : .buttonUnavailable
        }
        return pressMinimizeButton(button, for: handle)
    }

    private func pressMinimizeButton(_ button: AXUIElement, for handle: WindowHandle) -> MinimizeResult {
        guard canAct(on: handle), prepare(button), canAct(on: handle) else { return .buttonUnavailable }
        let reply = reader.accessibility.perform(button, kAXPressAction as CFString)
        guard reply == .success || reply == .cannotComplete else { return .rejected }
        return verifyMinimization(handle)
    }

    private func verifyMinimization(_ handle: WindowHandle, pending: MinimizeResult = .awaitingConfirmation) -> MinimizeResult {
        guard canAct(on: handle), prepare(handle.element),
              let minimized = reader.boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element),
              isCurrent else { return .awaitingConfirmation }
        return minimized ? .confirmed : pending
    }

    private func recoverIgnoredWrite(_ handle: WindowHandle) -> MinimizeResult {
        guard let id = handle.cgWindowID, let button = minimizeButton(for: handle) else { return .rejected }
        let result = verifyMinimization(handle, pending: .acceptedUnchanged)
        guard result == .acceptedUnchanged else { return result }
        guard let rows = system.windowDescriptions(for: [id]), rows.count == 1,
              WindowCommandIdentity.ownerPID(for: id, in: rows) == handle.pid,
              rows[0][kCGWindowLayer as String] as? Int == 0,
              rows[0][kCGWindowIsOnscreen as String] as? Bool == true else { return .rejected }
        return pressMinimizeButton(button, for: handle)
    }

    private func waitToConfirm(_ delay: TimeInterval) -> Bool {
        guard isCurrent, let budget, budget.canContinue else { return false }
        let wait = min(delay, budget.remaining)
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        return isCurrent && budget.canContinue
    }

    fileprivate func minimizeAndConfirm(_ handle: WindowHandle, recoverFinder: (() -> WindowHandle?)?) -> Bool {
        let delay: TimeInterval = 0.12
        let attempts = 8
        var current = handle
        var result = minimize(current)
        for attempt in 0..<attempts {
            switch result {
            case .confirmed: return true
            case .rejected: return false
            case .awaitingConfirmation, .acceptedUnchanged:
                guard waitToConfirm(delay) else { return false }
                result = verifyMinimization(current, pending: result)
            case .buttonUnavailable:
                let recover = attempt == 0 && recoverFinder != nil
                guard waitToConfirm(recover ? 0.1 : delay) else { return false }
                if recover, let replacement = recoverFinder?() { current = replacement }
                result = minimize(current)
                if result == .acceptedUnchanged { result = .awaitingConfirmation }
            }
        }
        guard result == .acceptedUnchanged else { return result.success }
        result = recoverIgnoredWrite(current)
        for _ in 0..<attempts {
            guard result == .awaitingConfirmation else { break }
            guard waitToConfirm(delay) else { return false }
            result = verifyMinimization(current)
        }
        return result.success
    }

    func activate(
        _ handle: WindowHandle,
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
        var handle = handle
        var canRebind = false
        var restoredNumber = knownCGWindowID
        var rebindDeadline: TimeInterval = 0
        var visibleRetryDeadline: TimeInterval?
        var focusedReboundWindow: CGWindowID?

        func revalidateHandle() -> Bool {
            if canAct(on: handle) { return true }
            guard canRebind, isCurrent else { return false }
            let readBudget = OperationReadBudget(maximumDuration: 0.05, cancellation: cancellation)
            guard let number = reader.withOperationBudget(readBudget).cgWindowID(
                for: handle.element, maxAttempts: 1, messagingTimeout: 0.05
            ), number != handle.cgWindowID, readBudget.canContinue else { return false }
            var rebound = handle
            rebound.cgWindowID = number
            guard canAct(on: rebound) else { return false }
            handle = rebound
            restoredNumber = number
            if postSkyLightWindowFocus(pid: handle.pid, windowID: number, element: handle.element) {
                focusedReboundWindow = number
            }
            return true
        }

        func waitsForCurrentHandle() -> Bool {
            while !revalidateHandle() {
                guard isCurrent else { return false }
                let now = ProcessInfo.processInfo.systemUptime
                if canRebind {
                    guard now < rebindDeadline else { return false }
                } else {
                    guard !knownMinimized, knownCGWindowID != nil, canAct(pid: handle.pid) else { return false }
                    if visibleRetryDeadline == nil {
                        visibleRetryDeadline = now + min(0.15, max(0, confirmationTimeout))
                    }
                    guard let visibleRetryDeadline, now < visibleRetryDeadline else { return false }
                }
                usleep(2_000)
            }
            return true
        }

        guard waitsForCurrentHandle() else { return false }
        let wasMinimized = knownMinimized || reader.boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element) == true
        if wasMinimized {
            if preActivateForRestore, let wid = knownCGWindowID {
                postSkyLightFrontSwitchOnly(pid: handle.pid, windowID: wid, element: handle.element)
            }
            let restored = setMinimized(false, for: handle) == .success
            if rebindAfterRestore, isCurrent {
                let readBudget = OperationReadBudget(maximumDuration: 0.05, cancellation: cancellation)
                canRebind = restored || reader.withOperationBudget(readBudget)
                    .boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element, maxAttempts: 1) == false
                rebindDeadline = ProcessInfo.processInfo.systemUptime + min(0.9, max(0, confirmationTimeout))
            }
            if (awaitOnScreenBeforeFocus && !preActivateForRestore) || (canRebind && !revalidateHandle()) {
                let onScreen = waitForWindowOnScreen { revalidateHandle() ? restoredNumber : nil }
                _ = onScreen
            }
            if revalidateHandle() {
                let result = reader.accessibility.set(handle.element, kAXMainAttribute as CFString, kCFBooleanTrue)
                _ = result
            }
        }

        return WindowActivationAttempt.run(
            requestPrivateFocus: {
                if !wasMinimized, let earlyFocus, earlyFocus == handle.cgWindowID { return true }
                if let focusedReboundWindow, focusedReboundWindow == handle.cgWindowID { return true }
                return requestWindowFocusViaSkyLight(handle)
            },
            raise: { if canAct(on: handle) { raiseForActivation(handle.element) } },
            activateApplication: {
                _ = activateApplication(pid: handle.pid, windowID: handle.cgWindowID, element: handle.element)
            },
            confirm: { timeout in
                let confirmed = confirmFocused(pid: handle.pid, windowID: handle.cgWindowID, element: handle.element,
                               timeout: timeout, pollIntervalMicroseconds: pollIntervalMicroseconds,
                               requiresRestored: wasMinimized, owningApplication: owningApplication,
                               restoredWindowNumber: canRebind ? { revalidateHandle() ? handle.cgWindowID : nil } : nil,
                               onRestoredFocus: wasMinimized ? onRestoredFocus : nil)
                return confirmed
            },
            timeout: confirmationTimeout,
            isCancelled: { !waitsForCurrentHandle() }
        )
    }

    private func raiseForActivation(_ element: AXUIElement) {
        _ = reader.accessibility.perform(element, kAXRaiseAction as CFString)
    }

    @discardableResult
    private func waitForWindowOnScreen(windowNumber: () -> CGWindowID?, cap: TimeInterval = 0.9) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + cap
        repeat {
            guard isCurrent else { return false }
            if let windowID = windowNumber(), let list = system.windowDescriptions(for: [windowID]),
               let info = list.first,
               (info[kCGWindowIsOnscreen as String] as? Bool) == true,
               (info[kCGWindowLayer as String] as? Int) == 0 {
                return true
            }
            usleep(2_000)
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    func close(_ handle: WindowHandle, recoverHandle: (() -> WindowHandle?)? = nil) -> Bool {
        let localBudget = budget?.limited(to: 0.6)
            ?? OperationReadBudget(maximumDuration: 0.6, cancellation: cancellation)
        let attempt = withBudget(localBudget)
        if let button = attempt.closeButton(for: handle) {
            return attempt.pressCloseButton(button, for: handle)
        }
        guard isCurrent, budget?.canContinue != false, let replacement = recoverHandle?() else { return false }
        return close(replacement)
    }

    private func closeButton(for handle: WindowHandle) -> AXUIElement? {
        guard let budget else { return nil }
        repeat {
            guard canAct(on: handle), prepare(handle.element) else { return nil }
            let (status, raw) = reader.accessibility.copy(handle.element, kAXCloseButtonAttribute as CFString)
            if status == .success { return AXWindowReader.validatedElement(raw) }
            guard status == .cannotComplete else { return nil }
            let wait = min(0.05, budget.remaining)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        } while budget.canContinue
        return nil
    }

    private func pressCloseButton(_ button: AXUIElement, for handle: WindowHandle) -> Bool {
        guard canAct(on: handle), prepare(button), canAct(on: handle),
              cancellation.beginConfirmation() else { return false }
        let status = reader.accessibility.perform(button, kAXPressAction as CFString)
        if status == .success { return true }
        guard status == .cannotComplete, prepare(handle.element) else { return false }
        return reader.accessibility.copy(handle.element, kAXRoleAttribute as CFString).0 == .invalidUIElement
    }

    fileprivate func isCurrentActiveOwner(_ owner: ApplicationIdentity?) -> Bool {
        guard let owner, system.generation(owner.pid) == owner.generation,
              let application = system.app(owner.pid), !application.isTerminated, !application.isHidden,
              application.origin == owner.origin else { return false }
        return application.isActive
    }

    private func confirmFocused(
        pid: pid_t, windowID: CGWindowID?, element: AXUIElement? = nil,
        timeout: TimeInterval, pollIntervalMicroseconds: useconds_t = 10_000, requiresRestored: Bool = false,
        owningApplication: ApplicationIdentity? = nil,
        restoredWindowNumber: (() -> CGWindowID?)? = nil,
        onRestoredFocus: ((WindowFocusConfirmation) -> Void)? = nil
    ) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        repeat {
            guard isCurrent else { return false }
            let windowID = restoredWindowNumber.map { $0() } ?? windowID
            let remaining = max(0.001, deadline - ProcessInfo.processInfo.systemUptime)
            let observedAt = onRestoredFocus.map { _ in ProcessInfo.processInfo.systemUptime }
            let focused: AXUIElement?
            if restoredWindowNumber != nil, windowID == nil {
                focused = nil
            } else if system.app(pid)?.isActive == true {
                focused = reader.focusedWindow(forPID: pid, messagingTimeout: min(remaining, 0.025))
            } else if isCurrentActiveOwner(owningApplication), let windowID {
                let observation = reader.systemFocusedWindowRead(
                    messagingTimeout: min(remaining, 0.025), cancellation: cancellation)
                if case let .window(focusedPID, focusedID) = observation.result,
                   focusedPID == pid, focusedID == windowID {
                    focused = observation.windowElement?.e
                } else { focused = nil }
            } else { focused = nil }
            if let focused, reader.accessibility.pid(focused) == pid {
                let matches: Bool
                if let element, CFEqual(focused, element) { matches = true }
                else if let windowID {
                    matches = reader.matchesCGWindowID(windowID, element: focused,
                        messagingTimeout: min(max(0.001, deadline - ProcessInfo.processInfo.systemUptime), 0.025)) == true
                } else { matches = false }
                if matches {
                    var restored = !requiresRestored
                    if requiresRestored {
                        _ = reader.accessibility.setTimeout(focused, Float(min(remaining, 0.025)))
                        restored = reader.boolAttribute(kAXMinimizedAttribute as CFString, from: focused, maxAttempts: 1) == false
                    }
                    if restored, canAct(pid: pid, windowID: windowID, element: focused),
                       system.app(pid)?.isActive == true || isCurrentActiveOwner(owningApplication) {
                        if let onRestoredFocus, let observedAt, let windowID, windowID != 0,
                           let element, CFEqual(focused, element), isCurrent {
                            onRestoredFocus(WindowFocusConfirmation(pid: pid, windowID: windowID, element: AXElementKey(e: focused),
                                                                    observedAt: observedAt))
                        }
                        return true
                    }
                }
            }
            guard isCurrent else { return false }
            let wait = min(Double(pollIntervalMicroseconds) / 1_000_000,
                           deadline - ProcessInfo.processInfo.systemUptime)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    func findBackgroundActivationTarget(
        for handle: WindowHandle,
        record: WindowRecord,
        snapshot: DockSnapshot,
        focusedReadBudget: TimeInterval = 0
    ) -> MinimizeHandoffTarget.Verdict {
        guard canAct(on: handle), system.app(handle.pid)?.isActive == true else { return .none }

        let appElement = reader.accessibility.application(handle.pid)
        _ = reader.accessibility.setTimeout(appElement, 0.2)
        let deadline = Date().addingTimeInterval(focusedReadBudget)
        var focused: AXUIElement?
        var readError = AXError.success
        repeat {
            guard isCurrent else { return .none }
            var raw: CFTypeRef?
            (readError, raw) = reader.accessibility.copy(appElement, kAXFocusedWindowAttribute as CFString)
            if readError == .success {
                focused = AXWindowReader.validatedElement(raw)
            }
            guard readError == .cannotComplete, Date() < deadline else { break }
            usleep(20_000)
        } while true
        guard let focused, CFEqual(focused, handle.element) else {
            return .none
        }

        let ourPID = pid_t(ProcessInfo.processInfo.processIdentifier)
        guard let list = system.windowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else { return .none }

        var zOrder: [MinimizeHandoffTarget.ZOrderedWindow] = []
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else { continue }
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t, ownerPID != ourPID else { continue }
            guard let wid = nativeWindowNumber(in: info) else { continue }
            zOrder.append(.init(pid: ownerPID, cgWindowID: CGWindowID(wid)))
        }

        let verdict = MinimizeHandoffTarget.select(zOrder: zOrder, target: record, snapshot: snapshot)
        return verdict
    }

    fileprivate func sourceAllowsTransfer(_ source: WindowHandle) -> Bool {
        guard isCurrent, let remaining = budget?.remaining, remaining > 0 else { return false }
        let focus = reader.focusedWindowRead(forPID: source.pid, messagingTimeout: min(0.025, remaining / 2),
                                             cancellation: cancellation)
        guard isCurrent, budget?.canContinue == true else { return false }
        switch focus.result {
        case .none: return true
        case .unread: return false
        case .window(let id):
            return id == source.cgWindowID && focus.windowElement == AXElementKey(e: source.element)
        }
    }

    func focusAfterHandoff(pid: pid_t, windowID: CGWindowID, element: AXUIElement?,
                           stillRelevant: () -> Bool) -> Bool {
        func authorized() -> Bool {
            isCurrent && stillRelevant() && canAct(pid: pid, windowID: windowID, element: element)
        }
        guard authorized() else { return false }
        let switched = focusBackend.setFrontmost(pid: pid, windowID: windowID, mode: Self.kCPSNoWindows)
        guard switched || activateApplicationViaAccessibility(pid: pid, authorized: authorized) else { return false }
        guard authorized(), focusBackend.makeKey(pid: pid, windowID: windowID) else { return false }
        return confirmFocused(pid: pid, windowID: windowID, element: element, timeout: 0.1)
    }

    func canSwitchForHandoff(to candidate: WindowRecord, windowID: CGWindowID, element: AXUIElement?,
                             from source: WindowHandle, original: WindowRecord) -> Bool {
        guard canAct(pid: candidate.pid, windowID: windowID, element: element), canAct(on: source) else { return false }
        let originalAXID = original.cgWindowID
        if let originalAXID {
            guard reader.matchesCGWindowID(originalAXID, element: source.element, messagingTimeout: 0.05) == true else { return false }
        }
        if let element {
            guard reader.accessibility.pid(element) == candidate.pid,
                  reader.matchesCGWindowID(windowID, element: element, messagingTimeout: 0.05) == true else { return false }
        }
        guard isCurrent, budget?.canContinue != false else { return false }
        let descriptions = system.windowDescriptions(for: [candidate.cgWindowID, originalAXID].compactMap { $0 })
        guard reader.accessibility.pid(source.element) == original.pid else { return false }
        let candidateOwner = WindowCommandIdentity.ownerPID(for: windowID, in: descriptions)
        let originalOwner = originalAXID.flatMap { WindowCommandIdentity.ownerPID(for: $0, in: descriptions) }
        return WindowCommandIdentity.permits(candidate, currentGeneration: system.generation(candidate.pid), ownerPID: candidateOwner,
                    accessibilityOwnerPID: element.flatMap { reader.accessibility.pid($0) }, accessibilityWindowID: element == nil ? nil : windowID)
            && WindowCommandIdentity.permits(original, currentGeneration: system.generation(original.pid), ownerPID: originalOwner,
                    accessibilityOwnerPID: original.pid, accessibilityWindowID: originalAXID)
            && isCurrent && budget?.canContinue != false
    }

    private func activateApplicationViaAccessibility(pid: pid_t, authorized: () -> Bool) -> Bool {
        let app = reader.accessibility.application(pid)
        _ = reader.accessibility.setTimeout(app, 0.2)
        guard authorized() else { return false }
        return reader.accessibility.set(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue) == .success
    }

    fileprivate static let kCPSUserGenerated: UInt32 = 0x200
    fileprivate static let kCPSNoWindows: UInt32 = 0x400

    @discardableResult
    fileprivate func postSkyLightFrontSwitchOnly(
        pid: pid_t, windowID: CGWindowID,
        mode: UInt32 = AccessibilityWindowActionExecutor.kCPSUserGenerated,
        element: AXUIElement?
    ) -> Bool {
        guard canAct(pid: pid, windowID: windowID, element: element) else { return false }
        return focusBackend.setFrontmost(pid: pid, windowID: windowID, mode: mode)
    }

    @discardableResult
    fileprivate func postSkyLightWindowFocus(pid: pid_t, windowID: CGWindowID, element: AXUIElement) -> Bool {
        let switched = postSkyLightFrontSwitchOnly(pid: pid, windowID: windowID, element: element)
        guard switched else { return false }
        let madeKey = postSkyLightMakeKeyDown(pid: pid, windowID: windowID, element: element)
        return madeKey
    }

    @discardableResult
    fileprivate func postSkyLightMakeKeyDown(pid: pid_t, windowID: CGWindowID, element: AXUIElement?) -> Bool {
        guard canAct(pid: pid, windowID: windowID, element: element) else { return false }
        return focusBackend.makeKey(pid: pid, windowID: windowID)
    }

    @discardableResult
    func requestWindowFocusViaSkyLight(_ handle: WindowHandle) -> Bool {
        guard let windowID = handle.cgWindowID ?? reader.cgWindowID(for: handle.element) else { return false }
        return postSkyLightWindowFocus(pid: handle.pid, windowID: windowID, element: handle.element)
    }

    private func setMinimized(_ minimized: Bool, for handle: WindowHandle) -> AXError? {
        guard canAct(on: handle) else { return nil }
        if budget != nil, !prepare(handle.element) { return nil }
        guard canAct(on: handle) else { return nil }
        return reader.setMinimized(minimized, on: handle.element)
    }

}

struct ActionExecutionSwitches: Equatable {
    let fastWindowHandleEnabled: Bool
    let axElementCacheEnabled: Bool

    init(fastWindowHandleEnabled: Bool = true, axElementCacheEnabled: Bool = true) {
        self.fastWindowHandleEnabled = fastWindowHandleEnabled
        self.axElementCacheEnabled = axElementCacheEnabled
    }
}

enum WindowHandleCaptureOutcome<Handle> {
    case found(Handle)
    case notFound
    case accessDenied

    init(_ handle: Handle?, accessDenied: Bool = false) {
        if accessDenied { self = .accessDenied }
        else if let handle { self = .found(handle) }
        else { self = .notFound }
    }

    var handle: Handle? {
        if case .found(let handle) = self { return handle }
        return nil
    }
}

enum WindowHandleCapturePlan {
    static func capture<Handle>(
        cachedEnabled: Bool,
        fastEnabled: Bool,
        cgWindowID: CGWindowID?,
        justUnhid: Bool,
        cached: (CGWindowID) -> WindowHandleCaptureOutcome<Handle>,
        fast: (CGWindowID) -> WindowHandleCaptureOutcome<Handle>,
        fallback: (CGWindowID?) -> WindowHandleCaptureOutcome<Handle>
    ) -> WindowHandleCaptureOutcome<Handle> {
        if let cgWindowID, !justUnhid {
            if cachedEnabled {
                switch cached(cgWindowID) {
                case .notFound: break
                case let outcome: return outcome
                }
            }
            if fastEnabled {
                switch fast(cgWindowID) {
                case .notFound: break
                case let outcome: return outcome
                }
            }
        }
        return fallback(cgWindowID)
    }

    static func usesAppFallbackAfterCaptureFailure(
        requestKind: PlatformActionRequest.ActionKind,
        isFinderWindow: Bool,
        knownMinimized: Bool,
        expectedCGWindowID: CGWindowID? = nil
    ) -> Bool {
        expectedCGWindowID == nil && requestKind == .activateWindow && !isFinderWindow && !knownMinimized
    }
}

enum MinimizedRestorePreActivation {
    static func canPreActivate(snapshot: DockSnapshot, target: WindowRecord) -> Bool {
        !snapshot.windows.values.contains {
            $0.pid == target.pid && $0.id != target.id && $0.status != .minimized
        }
    }
}

struct PlatformActionExecutor: WindowActionExecuting {
    private let windowExecutor: AccessibilityWindowActionExecutor
    private let switches: ActionExecutionSwitches
    private static let postMinimizeActivateDelayMicroseconds: useconds_t = 50_000

    private let reader: AXWindowReader
    private let system: any WindowSystemAccess

    init(switches: ActionExecutionSwitches = ActionExecutionSwitches(), reader: AXWindowReader = AXWindowReader(),
         system: any WindowSystemAccess = NativeWindowSystem(), focusBackend: any WindowFocusRequesting = SkyLightWindowFocus()) {
        self.switches = switches
        self.reader = reader
        self.system = system
        windowExecutor = AccessibilityWindowActionExecutor(reader: reader,
            focusBackend: focusBackend, system: system)
    }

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
        } else if windowExecutor.isCurrentActiveOwner(record.owningApplication) {
            let observation = reader.systemFocusedWindowRead(messagingTimeout: 0.05, cancellation: cancellation)
            if observation.result == .unread(.apiDisabled) || tracking.wasDenied { return .accessDenied }
            guard observation.result == .window(pid: record.pid, windowID: windowID),
                  windowExecutor.isCurrentActiveOwner(record.owningApplication) else { return .unfocused }
            focused = observation.windowElement
        } else {
            return .unfocused
        }
        return !cancellation.isCancelled && (record.actionTarget.map { $0.element == focused } ?? true)
            ? .focused : .unfocused
    }

    @discardableResult
    func execute(
        _ request: PlatformActionRequest,
        snapshot: DockSnapshot,
        forcedMinimizedPrior: Bool,
        cancellation: OperationCancellation,
        onHandoffTarget: (@Sendable (WindowID) -> Void)?
    ) -> Bool {
        let (reader, tracking) = self.reader.trackingDenial()
        let success = execute(request, snapshot: snapshot, forcedMinimizedPrior: forcedMinimizedPrior,
            cancellation: cancellation, onHandoffTarget: onHandoffTarget, onRestoredFocus: nil, reader: reader)
        return success && !tracking.wasDenied
    }

    func executeWithFocusConfirmation(
        _ request: PlatformActionRequest,
        snapshot: DockSnapshot,
        forcedMinimizedPrior: Bool,
        cancellation: OperationCancellation,
        onHandoffTarget: (@Sendable (WindowID) -> Void)?
    ) -> WindowActionResult {
        let (reader, tracking) = self.reader.trackingDenial()
        var focus: WindowFocusConfirmation?
        let success = execute(request, snapshot: snapshot, forcedMinimizedPrior: forcedMinimizedPrior,
            cancellation: cancellation, onHandoffTarget: onHandoffTarget, onRestoredFocus: { focus = $0 }, reader: reader)
        return WindowActionResult(success: success, focus: success && !cancellation.isCancelled ? focus : nil,
                                  accessDenied: tracking.wasDenied)
    }

    private func execute(
        _ request: PlatformActionRequest,
        snapshot: DockSnapshot,
        forcedMinimizedPrior: Bool,
        cancellation: OperationCancellation,
        onHandoffTarget: (@Sendable (WindowID) -> Void)?,
        onRestoredFocus: ((WindowFocusConfirmation) -> Void)?,
        reader: AXWindowReader
    ) -> Bool {
        let commandBudget: OperationReadBudget? = request.kind == .activateWindow ? nil
            : OperationReadBudget(maximumDuration: 3, cancellation: cancellation)
        guard !cancellation.isCancelled, let windowID = request.windowID,
              let record = snapshot.windows[windowID], WindowCommandIdentity.validateProcess(record, system: system) else {
            return false
        }
        let windowExecutor = windowExecutor.withCancellation(cancellation, budget: commandBudget, reader: reader) { pid, windowID, element in
            let authorizationRecord: WindowRecord
            if pid == record.pid {
                var selected = record
                if let windowID {
                    if let expected = record.cgWindowID {
                        if expected != windowID {
                            guard request.kind == .activateWindow, let element,
                                  record.actionTarget?.element == AXElementKey(e: element),
                                  !snapshot.windows.values.contains(where: { $0.id != record.id && $0.cgWindowID == windowID })
                            else { return false }
                            selected.cgWindowID = windowID
                        }
                    } else if snapshot.windows.values.contains(where: {
                        $0.id != record.id && $0.pid == pid && $0.cgWindowID == windowID
                    }) {
                        return false
                    }
                }
                authorizationRecord = selected
            } else {
                guard let windowID, let candidate = snapshot.windows.values.first(where: {
                    $0.pid == pid && $0.cgWindowID == windowID
                }) else { return false }
                authorizationRecord = candidate
            }
            if windowID == nil, element == nil {
                return WindowCommandIdentity.validateProcess(authorizationRecord, system: system)
            }
            let identityBudget = commandBudget?.limited(to: 0.05)
                ?? OperationReadBudget(maximumDuration: 0.05, cancellation: cancellation)
            return WindowCommandIdentity.validate(authorizationRecord, element: element,
                reader: reader.withOperationBudget(identityBudget), system: system,
                requiresCGOwner: pid == record.pid && authorizationRecord.cgWindowID != record.cgWindowID)
        }
        let effectiveKnownMinimized = forcedMinimizedPrior || record.status == .minimized

        let isFinderWindow = FinderWindowRules.isFinder(bundleIdentifier: record.bundleIdentifier)

        let hiddenFinder = isFinderWindow && system.app(record.pid)?.isHidden == true

        let target = AXWindowTarget(
            pid: record.pid, title: record.title, bounds: record.bounds, cgWindowID: record.cgWindowID,
            expectedElement: record.actionTarget?.element)
        let capture = WindowHandleCapturePlan.capture(
            cachedEnabled: switches.axElementCacheEnabled,
            fastEnabled: switches.fastWindowHandleEnabled,
            cgWindowID: record.cgWindowID,
            justUnhid: hiddenFinder,
            cached: {
                let h = windowExecutor.captureHandleFromCache(
                    $0,
                    pid: record.pid,
                    title: record.title,
                    bounds: record.bounds,
                    expectedElement: target.expectedElement
                )
                return WindowHandleCaptureOutcome(h, accessDenied: reader.wasDenied)
            },
            fast: {
                let h = windowExecutor.captureHandleByCGWindowID(
                    $0,
                    pid: record.pid,
                    title: record.title,
                    bounds: record.bounds,
                    expectedElement: target.expectedElement
                )
                return WindowHandleCaptureOutcome(h, accessDenied: reader.wasDenied)
            },
            fallback: { expectedCGWindowID in
                var fallbackTarget = target
                fallbackTarget.cgWindowID = expectedCGWindowID
                let h = windowExecutor.captureHandle(
                    for: fallbackTarget,
                    attempts: isFinderWindow ? 3 : 1,
                    retryIntervalMicroseconds: isFinderWindow ? 150_000 : 0
                )
                return WindowHandleCaptureOutcome(h, accessDenied: reader.wasDenied)
            }
        )

        guard windowExecutor.isCurrent else { return false }
        guard case .found(let handle) = capture else {
            guard case .notFound = capture, !hiddenFinder, target.expectedElement == nil,
                  WindowHandleCapturePlan.usesAppFallbackAfterCaptureFailure(
                requestKind: request.kind,
                isFinderWindow: isFinderWindow,

                knownMinimized: effectiveKnownMinimized,
                expectedCGWindowID: record.cgWindowID
            ) else {
                return false
            }
            return executeAppFallback(request: request, record: record, executor: windowExecutor)
        }
        guard WindowCommandIdentity.permitsElement(record, element: handle.element) else { return false }
        if hiddenFinder {
            let identityBudget = commandBudget?.limited(to: 0.05)
                ?? OperationReadBudget(maximumDuration: 0.05, cancellation: cancellation)
            guard WindowCommandIdentity.validate(record, element: handle.element,
                reader: reader.withOperationBudget(identityBudget), system: system),
                windowExecutor.isCurrent else { return false }
            system.unhide(record.pid)
            let deadline = ContinuousClock.now + .milliseconds(200)
            while windowExecutor.isCurrent, system.app(record.pid)?.isHidden == true, ContinuousClock.now < deadline {
                usleep(20_000)
            }
        }

        switch request.kind {
        case .activateWindow:
            let earlyFocus: CGWindowID?
            if !forcedMinimizedPrior, let number = record.cgWindowID,
               record.status == .active || record.status == .inactive,
               system.app(record.pid)?.isActive != true, windowExecutor.requestWindowFocusViaSkyLight(handle) {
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
            return windowExecutor.activate(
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
        case .minimizeWindow:
            let handoff = planHandoff(handle: handle, record: record, snapshot: snapshot,
                                       onHandoffTarget: onHandoffTarget, executor: windowExecutor, focusedReadBudget: 0)

            let recoverFinder: (() -> AccessibilityWindowActionExecutor.WindowHandle?)? = hiddenFinder ? {
                windowExecutor.captureHandle(for: target, attempts: 2, retryIntervalMicroseconds: 100_000)
            } : nil
            guard windowExecutor.minimizeAndConfirm(handle, recoverFinder: recoverFinder) else { return false }
            finishHandoff(handoff, executor: windowExecutor)
            return true
        case .closeWindow:
            let handoff = planHandoff(handle: handle, record: record, snapshot: snapshot,
                                       onHandoffTarget: onHandoffTarget, executor: windowExecutor, focusedReadBudget: 0.5)
            let closed = windowExecutor.close(handle) {
                guard hiddenFinder else { return nil }
                usleep(100_000)
                return windowExecutor.captureHandle(for: target, attempts: 2, retryIntervalMicroseconds: 100_000)
            }
            if closed, let handoff, let id = record.cgWindowID,
               windowDidClose(id, executor: windowExecutor) {
                finishHandoff(handoff, executor: windowExecutor)
            }
            return closed
        }
    }

    private func windowDidClose(_ id: CGWindowID, executor: AccessibilityWindowActionExecutor) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(200)
        while executor.isCurrent, ContinuousClock.now < deadline {
            guard let remaining = system.windowDescriptions(for: [id]) else { return false }
            if remaining.isEmpty { return true }
            usleep(20_000)
        }
        return false
    }

    private struct Handoff {
        let source: AccessibilityWindowActionExecutor.WindowHandle
        let sourceGeneration: ProcessGeneration?
        let pid: pid_t
        let windowID: CGWindowID
        let element: AXUIElement?

        func isRelevant(in system: any WindowSystemAccess, executor: AccessibilityWindowActionExecutor) -> Bool {
            guard sourceStillAllowsTransfer(in: system, executor: executor), destinationIsVisible(in: system) else { return false }
            let current = system.frontmostPID()
            return current == nil || current == source.pid || current == pid
        }

        private func sourceStillAllowsTransfer(in system: any WindowSystemAccess,
                                               executor: AccessibilityWindowActionExecutor) -> Bool {
            let foreground = system.frontmostPID()
            if foreground == pid { return true }
            guard foreground == nil || foreground == source.pid else { return false }
            if system.app(source.pid)?.isTerminated == true { return foreground == nil }
            guard let sourceGeneration, system.generation(source.pid) == sourceGeneration else { return false }
            return executor.sourceAllowsTransfer(source)
        }

        private func destinationIsVisible(in system: any WindowSystemAccess) -> Bool {
            guard let app = system.app(pid), !app.isTerminated, !app.isHidden,
                  let rows = system.windowDescriptions(for: [windowID]), rows.count == 1, let row = rows.first,
                  WindowCommandIdentity.ownerPID(for: windowID, in: rows) == pid,
                  row[kCGWindowLayer as String] as? Int == 0 else { return false }
            if let value = row[kCGWindowIsOnscreen as String] { return value as? Bool == true }
            let snapshot = AppTrackerCGWindowSnapshot.capture(windowID: windowID, system: system, descriptions: rows)
            return snapshot.ownerPIDByWindowID[windowID] == pid && snapshot.onScreenWindowIDs.contains(windowID)
        }
    }

    private func planHandoff(
        handle: AccessibilityWindowActionExecutor.WindowHandle,
        record: WindowRecord,
        snapshot: DockSnapshot,
        onHandoffTarget: (@Sendable (WindowID) -> Void)?,
        executor windowExecutor: AccessibilityWindowActionExecutor,
        focusedReadBudget: TimeInterval
    ) -> Handoff? {
        let verdict = windowExecutor.findBackgroundActivationTarget(
            for: handle, record: record, snapshot: snapshot, focusedReadBudget: focusedReadBudget
        )
        switch verdict {
        case .siblingTakesOver(let windowID):
            guard windowExecutor.canAct(on: handle) else { return nil }
            onHandoffTarget?(windowID)
            return nil
        case .none:
            return nil
        case .switchTo(let pid, let wid, let windowID):
            guard let candidate = snapshot.windows[windowID], candidate.pid == pid, candidate.cgWindowID == wid else { return nil }
            let element: AXUIElement?
            if let expectedElement = candidate.actionTarget?.element {
                guard let candidateHandle = windowExecutor.captureHandleByCGWindowID(wid, pid: pid, title: candidate.title,
                    bounds: candidate.bounds, expectedElement: expectedElement) else { return nil }
                element = candidateHandle.element
            } else {
                element = nil
            }
            guard windowExecutor.canAct(on: handle) else { return nil }
            onHandoffTarget?(windowID)
            guard windowExecutor.canSwitchForHandoff(to: candidate, windowID: wid, element: element,
                                                     from: handle, original: record) else { return nil }
            return Handoff(source: handle, sourceGeneration: record.processGeneration,
                           pid: pid, windowID: wid, element: element)
        }
    }

    private func finishHandoff(_ handoff: Handoff?, executor windowExecutor: AccessibilityWindowActionExecutor) {
        guard let handoff, windowExecutor.isCurrent else { return }
        func stillRelevant() -> Bool { handoff.isRelevant(in: system, executor: windowExecutor) }
        if windowExecutor.focusAfterHandoff(pid: handoff.pid, windowID: handoff.windowID,
                                            element: handoff.element, stillRelevant: stillRelevant) { return }
        guard windowExecutor.isCurrent else { return }
        usleep(Self.postMinimizeActivateDelayMicroseconds)
        guard stillRelevant() else { return }
        _ = windowExecutor.activateApplication(pid: handoff.pid, windowID: handoff.windowID, element: handoff.element)
    }

    private func executeAppFallback(request: PlatformActionRequest, record: WindowRecord, executor windowExecutor: AccessibilityWindowActionExecutor) -> Bool {
        guard request.kind == .activateWindow else { return false }
        return windowExecutor.activateAppWithWindowRecovery(pid: record.pid)
    }

}
