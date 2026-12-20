import Combine
import CoreGraphics
import Foundation

struct WindowFocusConfirmation: Sendable {
    let pid: pid_t
    let windowID: CGWindowID
    let element: AXElementKey
    let observedAt: TimeInterval
}

struct WindowActionResult: Sendable {
    let success: Bool
    let focus: WindowFocusConfirmation?
    let accessDenied: Bool

    init(success: Bool, focus: WindowFocusConfirmation? = nil, accessDenied: Bool = false) {
        self.success = success && !accessDenied
        self.focus = accessDenied ? nil : focus
        self.accessDenied = accessDenied
    }
}

@MainActor
protocol WindowInventoryTracking: AnyObject {
    var snapshots: AnyPublisher<DockSnapshot, Never> { get }
    var windowSpaceInvalidations: AnyPublisher<CGWindowID, Never> { get }
    func start()
    func stop()
    func refreshFrontmostWindow()
    func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant)
    func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant)
    func resetOnScreenInventory()
    func acceptRestoredWindowFocus(_ focus: WindowFocusConfirmation, target: WindowActionIdentity)
}

#if DESKMOTE_TEST
extension WindowInventoryTracking {
    var windowSpaceInvalidations: AnyPublisher<CGWindowID, Never> { Empty().eraseToAnyPublisher() }
    func refreshFrontmostWindow() {}
    func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant) {}
    func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant) {}
    func resetOnScreenInventory() {}
    func acceptRestoredWindowFocus(_ focus: WindowFocusConfirmation, target: WindowActionIdentity) {}
}
#endif

enum WindowCommandFocus: Equatable, Sendable {
    case focused
    case unfocused
    case accessDenied
}

protocol WindowActionExecuting: Sendable {
    func hasNativeFocus(_ record: WindowRecord, cancellation: OperationCancellation) -> WindowCommandFocus
    func execute(_ request: PlatformActionRequest, snapshot: DockSnapshot,
                 forcedMinimizedPrior: Bool,
                 cancellation: OperationCancellation,
                 onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> Bool
    func executeWithFocusConfirmation(_ request: PlatformActionRequest, snapshot: DockSnapshot,
                                      forcedMinimizedPrior: Bool, cancellation: OperationCancellation,
                                      onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> WindowActionResult
}

#if DESKMOTE_TEST
extension WindowActionExecuting {
    func hasNativeFocus(_ record: WindowRecord, cancellation: OperationCancellation) -> WindowCommandFocus {
        !cancellation.isCancelled && record.status == .active ? .focused : .unfocused
    }

    func executeWithFocusConfirmation(_ request: PlatformActionRequest, snapshot: DockSnapshot,
                                      forcedMinimizedPrior: Bool, cancellation: OperationCancellation,
                                      onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> WindowActionResult {
        WindowActionResult(success: execute(request, snapshot: snapshot, forcedMinimizedPrior: forcedMinimizedPrior,
                                            cancellation: cancellation, onHandoffTarget: onHandoffTarget))
    }
}
#endif
