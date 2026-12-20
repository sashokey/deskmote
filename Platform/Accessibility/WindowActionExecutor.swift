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
    func windowInfo(_ options: CGWindowListOption, _ relative: CGWindowID) -> [WindowDescription]?
    func windowDescriptions(for ids: [CGWindowID]) -> [WindowDescription]?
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
    func windowInfo(_ options: CGWindowListOption, _ relative: CGWindowID) -> [WindowDescription]? {
        WindowDescription.decode(CGWindowListCopyWindowInfo(options, relative))
    }
    func windowDescriptions(for ids: [CGWindowID]) -> [WindowDescription]? {
        guard !ids.isEmpty else { return [] }
        var values = unsafe ids.map { unsafe UnsafeRawPointer(bitPattern: UInt($0)) }
        guard let array = values.withUnsafeMutableBufferPointer({ unsafe CFArrayCreate(nil, $0.baseAddress, $0.count, nil) }) else { return nil }
        return WindowDescription.decode(CGWindowListCreateDescriptionFromArray(array))
    }
}

enum WindowCommandIdentity {
    static func isActive(_ owner: ApplicationIdentity?, in system: any WindowSystemAccess) -> Bool {
        guard let owner, system.generation(owner.pid) == owner.generation,
              let application = system.app(owner.pid), !application.isTerminated, !application.isHidden,
              application.origin == owner.origin else { return false }
        return application.isActive
    }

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
            accessibilityPID = reader.session.accessibility.pid(element)
            guard accessibilityPID == record.pid else { return false }
        }
        let owner = record.cgWindowID.flatMap { ownerPID(for: $0, in: system.windowDescriptions(for: [$0])) }
        guard !requiresCGOwner || owner == record.pid else { return false }
        let accessibilityWindowID = record.cgWindowID == nil ? nil : element.flatMap {
            reader.session.cgWindowID(for: $0, maxAttempts: 1, messagingTimeout: 0.05)
        }
        return permits(record, currentGeneration: generation, ownerPID: owner,
                       accessibilityOwnerPID: accessibilityPID, accessibilityWindowID: accessibilityWindowID)
    }

    static func ownerPID(for windowID: CGWindowID, in descriptions: [WindowDescription]?) -> pid_t? {
        descriptions?.first(where: { $0.id == windowID })?.ownerPID
    }
}

struct AccessibilityWindowActionExecutor: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess
    let focus: WindowFocusRequests
    var capture: WindowCommandCapture { WindowCommandCapture(access: access) }
    var activation: WindowActivation { WindowActivation(access: access, system: system, focus: focus) }
    var minimization: WindowMinimization { WindowMinimization(access: access, system: system) }
    var closing: WindowClosing { WindowClosing(access: access, system: system) }
    private var transfer: WindowHandoff {
        WindowHandoff(access: access, system: system, focus: focus, capture: capture)
    }

    init(reader: AXWindowReader = AXWindowReader(),
         focusBackend: any WindowFocusRequesting = SkyLightWindowFocus(),
         system: any WindowSystemAccess = NativeWindowSystem(),
         cancellation: OperationCancellation = OperationCancellation(),
         budget: OperationReadBudget? = nil,
         authorization: @escaping @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool = { _, _, _ in true }) {
        let access = AXCommandAccess(reader: reader.session, cancellation: cancellation,
                                     budget: budget, authorization: authorization)
        self.access = access
        self.system = system
        focus = WindowFocusRequests(access: access, system: system, focusBackend: focusBackend)
    }

    func execute(_ request: PlatformActionRequest, record: WindowRecord, snapshot: DockSnapshot,
                 switches: ActionExecutionSwitches, forcedMinimizedPrior: Bool,
                 onHandoffTarget: (@Sendable (WindowID) -> Void)?,
                 onRestoredFocus: ((WindowFocusConfirmation) -> Void)?) -> Bool {
        let effectiveKnownMinimized = forcedMinimizedPrior || record.status == .minimized

        let isFinderWindow = FinderWindowRules.isFinder(bundleIdentifier: record.bundleIdentifier)

        let hiddenFinder = isFinderWindow && system.app(record.pid)?.isHidden == true

        let target = AXWindowTarget(
            pid: record.pid, title: record.title, bounds: record.bounds, cgWindowID: record.cgWindowID,
            expectedElement: record.actionTarget?.element)
        let result = capture.resolve(target, record: record, switches: switches,
                                     hiddenFinder: hiddenFinder, isFinderWindow: isFinderWindow)
        guard access.isCurrent else { return false }
        guard case .found(let handle) = result else {
            guard case .notFound = result, !hiddenFinder, target.expectedElement == nil,
                  WindowHandleCapturePlan.usesAppFallbackAfterCaptureFailure(
                requestKind: request.kind,
                isFinderWindow: isFinderWindow,
                knownMinimized: effectiveKnownMinimized,
                expectedCGWindowID: record.cgWindowID
            ) else {
                return false
            }
            return request.kind == .activateWindow && activation.activateAppWithWindowRecovery(pid: record.pid)
        }
        guard WindowCommandIdentity.permitsElement(record, element: handle.element) else { return false }
        if hiddenFinder, !revealFinder(record, handle: handle) { return false }

        switch request.kind {
        case .activateWindow:
            return activation.activate(handle, record: record, snapshot: snapshot, forcedMinimizedPrior: forcedMinimizedPrior,
                                       isFinderWindow: isFinderWindow, onRestoredFocus: onRestoredFocus)
        case .minimizeWindow:
            let handoff = transfer.planHandoff(handle: handle, record: record, snapshot: snapshot,
                                       onHandoffTarget: onHandoffTarget, focusedReadBudget: 0)

            let recoverFinder: (() -> AXActionHandle?)? = hiddenFinder ? {
                self.capture.captureHandle(for: target, attempts: 2, retryIntervalMicroseconds: 100_000)
            } : nil
            guard minimization.minimizeAndConfirm(handle, recoverFinder: recoverFinder) else { return false }
            transfer.finishHandoff(handoff)
            return true
        case .closeWindow:
            let handoff = transfer.planHandoff(handle: handle, record: record, snapshot: snapshot,
                                       onHandoffTarget: onHandoffTarget, focusedReadBudget: 0.5)
            let closed = closing.close(handle) {
                guard hiddenFinder else { return nil }
                usleep(100_000)
                return self.capture.captureHandle(for: target, attempts: 2, retryIntervalMicroseconds: 100_000)
            }
            if closed, let handoff, let id = record.cgWindowID,
               closing.windowDidClose(id) {
                transfer.finishHandoff(handoff)
            }
            return closed
        }
    }

    private func revealFinder(_ record: WindowRecord, handle: AXActionHandle) -> Bool {
        let identityBudget = access.budget?.limited(to: 0.05)
            ?? OperationReadBudget(maximumDuration: 0.05, cancellation: access.cancellation)
        guard WindowCommandIdentity.validate(record, element: handle.element,
            reader: AXWindowReader(session: access.reader.withOperationBudget(identityBudget)), system: system),
            access.isCurrent else { return false }
        system.unhide(record.pid)
        let deadline = ContinuousClock.now + .milliseconds(200)
        while access.isCurrent, system.app(record.pid)?.isHidden == true, ContinuousClock.now < deadline {
            usleep(20_000)
        }
        return true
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

    #if DESKMOTE_TEST
    var handle: Handle? {
        if case .found(let handle) = self { return handle }
        return nil
    }
    #endif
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
    private let focusBackend: any WindowFocusRequesting
    private let switches: ActionExecutionSwitches
    private let reader: AXWindowReader
    private let system: any WindowSystemAccess

    init(switches: ActionExecutionSwitches = ActionExecutionSwitches(), reader: AXWindowReader = AXWindowReader(),
         system: any WindowSystemAccess = NativeWindowSystem(), focusBackend: any WindowFocusRequesting = SkyLightWindowFocus()) {
        self.switches = switches
        self.reader = reader
        self.system = system
        self.focusBackend = focusBackend
    }

    func hasNativeFocus(_ record: WindowRecord, cancellation: OperationCancellation) -> WindowCommandFocus {
        WindowCommandFocusProbe(reader: reader, system: system).hasNativeFocus(record, cancellation: cancellation)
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
        let validation = WindowCommandAuthorization(record: record, kind: request.kind, snapshot: snapshot,
            reader: reader.session, system: system, cancellation: cancellation, budget: commandBudget)
        let executor = AccessibilityWindowActionExecutor(reader: reader, focusBackend: focusBackend,
            system: system, cancellation: cancellation, budget: commandBudget, authorization: { pid, number, element in
                validation.permits(pid: pid, windowID: number, element: element)
            })
        return executor.execute(request, record: record, snapshot: snapshot, switches: switches,
                                forcedMinimizedPrior: forcedMinimizedPrior, onHandoffTarget: onHandoffTarget,
                                onRestoredFocus: onRestoredFocus)
    }
}
