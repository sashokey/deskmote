import AppKit
import Combine
import CoreGraphics
import Foundation

@MainActor
protocol DisplayTopologyUpdating: AnyObject {
    func updateDisplayTopology(_ snapshot: ScreenTopologySnapshot)
}

#if DESKMOTE_TEST
@MainActor
final class WindowFeedbackTestProbe: ObservableObject {
    @Published private(set) var feedbackEntriesByWindowID: [String: IntentFeedbackState.Entry] = [:]

    func setFeedbackEntries(_ entries: [String: IntentFeedbackState.Entry]) {
        guard entries != feedbackEntriesByWindowID else { return }
        feedbackEntriesByWindowID = entries
    }

}
#endif

@MainActor
final class AppRuntime: ObservableObject, WindowCommandInventory {
    @Published private(set) var snapshot: DockSnapshot = .empty {
        didSet { heightFallbackIndex = nil }
    }
    private var heightFallbackIndex: [HeightWriteKey: HeightFallbackInventory]?
    var effectiveActiveWindowID: WindowID? {
        snapshot.orderedWindowIDs.first { snapshot.windows[$0]?.status == .active }
    }

    private let tracker: any WindowInventoryTracking
    private let commands: WindowCommandSession
    private var snapshotSubscription: AnyCancellable?

    init(
        tracker: (any WindowInventoryTracking)? = nil,
        actionExecutor: any WindowActionExecuting = PlatformActionExecutor(),
        displayTableProvider: @escaping @MainActor () -> WindowDisplayAttribution.Table = {
            DisplayIdentity.attributionTable()
        },
        isAppFrontmost: @escaping (pid_t) -> Bool = { NSRunningApplication(processIdentifier: $0)?.isActive == true },
        monotonicNow: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.tracker = tracker ?? AppTracker(displayTableProvider: displayTableProvider)
        commands = WindowCommandSession(tracker: self.tracker, executor: actionExecutor,
                                        isAppFrontmost: isAppFrontmost, monotonicNow: monotonicNow)
        commands.inventory = self
    }

    func start() {
        guard snapshotSubscription == nil else { return }
        let generation = commands.restart()
        snapshotSubscription = tracker.snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newSnapshot in
                guard let self, self.commands.isCurrent(generation) else { return }
                self.handleSnapshotUpdate(newSnapshot)
            }
        tracker.start()
    }

    var isRunning: Bool { snapshotSubscription != nil }

    func stop() {
        commands.cancelAll()
        tracker.stop()
        snapshotSubscription?.cancel()
        snapshotSubscription = nil
        commands.resetFeedback()
        snapshot = .empty
    }

    isolated deinit { stop() }

    func updateDisplayTopology(_ snapshot: ScreenTopologySnapshot) {
        (tracker as? any DisplayTopologyUpdating)?.updateDisplayTopology(snapshot)
        if isRunning { handleSnapshotUpdate(self.snapshot) }
    }

    var windowSpaceInvalidations: AnyPublisher<CGWindowID, Never> { tracker.windowSpaceInvalidations }
    func refreshFrontmostWindow() { tracker.refreshFrontmostWindow() }

    func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant) {
        tracker.acceptOnScreenInventory(snapshot, capturedAt: capturedAt)
    }

    func resetOnScreenInventory() { tracker.resetOnScreenInventory() }

    func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant) {
        tracker.acceptBorderlessFrame(frame, for: target, capturedAt: capturedAt)
    }

    func heightFallbackInventory(for key: HeightWriteKey) -> HeightFallbackInventory {
        if heightFallbackIndex == nil {
            heightFallbackIndex = HeightFallbackInventory.index(snapshot.windows.values)
        }
        return heightFallbackIndex?[key] ?? .unknown
    }

    private func handleSnapshotUpdate(_ newSnapshot: DockSnapshot) {
        commands.retainTargets(in: newSnapshot)
        if snapshot != newSnapshot { snapshot = newSnapshot }
        commands.reconcileFeedback(with: newSnapshot)
    }

    #if DESKMOTE_TEST
    var actionTokenWindowIDsForTesting: Set<String> { commands.actionTokenWindowIDsForTesting }
    var pendingActionsForTesting: [Task<Void, Never>] { commands.pendingActionsForTesting }
    var feedbackTestProbe: WindowFeedbackTestProbe { commands.feedbackTestProbe }
    var pendingMinimizations: [String: WindowCommandSession.PendingMinimization] { commands.pendingMinimizations }

    func toggle(windowID: String) { commands.trigger(.toggle(WindowID(rawValue: windowID))) }
    func activate(windowID: String) { commands.trigger(.activate(WindowID(rawValue: windowID))) }
    func close(windowID: String) { commands.trigger(.close(WindowID(rawValue: windowID))) }
    #endif

    func trigger(_ intent: UserIntent, expected: WindowActionIdentity,
                 projectionInvalidations: AnyPublisher<Void, Never>,
                 isProjectionCurrent: @escaping @MainActor @Sendable () -> Bool) {
        commands.trigger(intent, expected: expected, projectionInvalidations: projectionInvalidations,
                         isProjectionCurrent: isProjectionCurrent)
    }
}
