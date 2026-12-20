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
final class AppRuntime: ObservableObject {
    @Published private(set) var snapshot: DockSnapshot = .empty {
        didSet { heightFallbackIndex = nil }
    }
    private var heightFallbackIndex: [HeightWriteKey: HeightFallbackInventory]?
    #if DESKMOTE_TEST
    let feedbackTestProbe = WindowFeedbackTestProbe()
    #endif
    var effectiveActiveWindowID: WindowID? {
        snapshot.orderedWindowIDs.first { snapshot.windows[$0]?.status == .active }
    }

    struct PendingMinimization {
        let requestedAt: ContinuousClock.Instant
        let token: UUID
    }

    private(set) var pendingMinimizations: [String: PendingMinimization] = [:]

    private let tracker: any WindowInventoryTracking
    private let work = WindowActionQueue()
    private var actionTokens: [String: UUID] = [:]
    private var activatingTargets: [String: WindowActionIdentity] = [:]
    private var projectionInvalidationSubscriptions: [String: AnyCancellable] = [:]
    private let intentPipeline: IntentPipeline
    private let monotonicNow: () -> ContinuousClock.Instant
    private let actionExecutor: any WindowActionExecuting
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
        self.monotonicNow = monotonicNow
        self.intentPipeline = IntentPipeline(actionPlanning: LifecycleActionPlanner(isAppFrontmost: isAppFrontmost),
                                             monotonicNow: monotonicNow)
        self.tracker = tracker ?? AppTracker(displayTableProvider: displayTableProvider)
        self.actionExecutor = actionExecutor
    }

    func start() {
        guard snapshotSubscription == nil else { return }
        work.restart()
        let generation = work.generation
        snapshotSubscription = tracker.snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newSnapshot in
                guard let self, self.work.isCurrent(generation) else { return }
                self.handleSnapshotUpdate(newSnapshot)
            }
        tracker.start()
    }

    private var isRunning: Bool { snapshotSubscription != nil }

    func stop() {
        work.stop()
        actionTokens.removeAll()
        activatingTargets.removeAll()
        projectionInvalidationSubscriptions.removeAll()
        tracker.stop()
        snapshotSubscription?.cancel()
        snapshotSubscription = nil
        pendingMinimizations.removeAll()
        intentPipeline.reset()
        #if DESKMOTE_TEST
        publishFeedbackEntries()
        #endif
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

    #if DESKMOTE_TEST
    func toggle(windowID: String) { trigger(.toggle(WindowID(rawValue: windowID))) }
    func activate(windowID: String) { trigger(.activate(WindowID(rawValue: windowID))) }
    func close(windowID: String) { trigger(.close(WindowID(rawValue: windowID))) }
    #endif

    func trigger(_ intent: UserIntent, expected: WindowActionIdentity,
                 projectionInvalidations: AnyPublisher<Void, Never>,
                 isProjectionCurrent: @escaping @MainActor @Sendable () -> Bool) {
        guard snapshot.windows[intent.windowID]?.actionIdentity == expected, isProjectionCurrent() else { return }
        trigger(intent, projectionInvalidations: projectionInvalidations, isProjectionCurrent: isProjectionCurrent)
    }

    private func trigger(_ intent: UserIntent, projectionInvalidations: AnyPublisher<Void, Never>? = nil,
                         isProjectionCurrent: (@MainActor @Sendable () -> Bool)? = nil) {
        guard isRunning, let current = snapshot.windows[intent.windowID] else { return }
        let key = intent.windowID.rawValue
        let token = UUID()
        let requestedAt = monotonicNow()
        if intent.action == .close {
            guard !work.contains(key: key, kind: .closeWindow) else { return }
            if !intentPipeline.canBegin(intent: intent) {
                intentPipeline.reconcile(with: snapshot, now: requestedAt)
                guard intentPipeline.canBegin(intent: intent) else { return }
            }
        }
        for (oldKey, target) in activatingTargets where oldKey != key && target.representsSameTarget(as: current.actionIdentity) {
            cancelAction(for: oldKey)
        }
        reconcilePendingMinimizations(now: requestedAt)
        let pendingMinimize = pendingMinimizations[key] != nil
        retireAction(for: key)
        let request = intentPipeline.plan(intent: intent, snapshot: snapshot, pendingMinimize: pendingMinimize)


        actionTokens[key] = token
        projectionInvalidationSubscriptions[key] = projectionInvalidations?.sink { [weak self] in
            guard let self, self.actionTokens[key] == token else { return }
            self.cancelAction(for: key)
        }
        if request.kind == .minimizeWindow {
            pendingMinimizations[key] = PendingMinimization(requestedAt: requestedAt, token: token)
        } else if pendingMinimize {
            pendingMinimizations.removeValue(forKey: key)
        }
        intentPipeline.registerPending(intent: intent, request: request, at: requestedAt)
        #if DESKMOTE_TEST
        publishFeedbackEntries()
        #endif

        dispatchToExecutor(intent: intent, request: request, forcedMinimizedPrior: pendingMinimize || current.status == .minimized,
                           isProjectionCurrent: isProjectionCurrent)
    }

    private func dispatchToExecutor(intent: UserIntent, request: PlatformActionRequest, forcedMinimizedPrior: Bool,
                                    isProjectionCurrent: (@MainActor @Sendable () -> Bool)?) {
        let executor = actionExecutor
        let capturedSnapshot = snapshot
        let key = intent.windowID.rawValue
        guard let token = actionTokens[key] else { return }
        let accepted = work.submit(key: key, kind: request.kind,
            maximumPendingKeys: max(32, snapshot.windows.count)) { [weak self] generation, cancellation in
            let admitted = await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), !cancellation.isCancelled,
                      self.actionTokens[key] == token else { return false }
                if isProjectionCurrent?() == false {
                    self.cancelAction(for: key)
                    return false
                }
                if request.kind == .activateWindow, let record = capturedSnapshot.windows[intent.windowID],
                   record.actionTarget != nil {
                    self.activatingTargets[key] = record.actionIdentity
                }
                return true
            }
            guard admitted else { return }
            let result = await AsyncWorkScope.performBlocking(cancellation: cancellation) {
                let focus: WindowCommandFocus
                if request.kind == .minimizeWindow, let record = capturedSnapshot.windows[intent.windowID] {
                    focus = executor.hasNativeFocus(record, cancellation: cancellation)
                } else {
                    focus = .unfocused
                }
                guard focus != .accessDenied else {
                    return (request, WindowActionResult(success: false, accessDenied: true))
                }
                let resolved = Self.resolve(request, hasFocus: focus == .focused)
                let outcome = executor.executeWithFocusConfirmation(resolved, snapshot: capturedSnapshot,
                    forcedMinimizedPrior: forcedMinimizedPrior, cancellation: cancellation, onHandoffTarget: nil)
                return (resolved, outcome)
            }
            guard let (resolved, outcome) = result else { return }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), !cancellation.isCancelled,
                      self.actionTokens[key] == token else { return }
                let success = outcome.success
                if success, let focus = outcome.focus, let target = capturedSnapshot.windows[intent.windowID]?.actionIdentity {
                    self.tracker.acceptRestoredWindowFocus(focus, target: target)
                }
                let focusChanged = resolved.kind != request.kind
                self.retireAction(for: key, preservingEffects: success && !focusChanged)
                if focusChanged {
                    self.intentPipeline.registerPending(intent: intent, request: resolved)
                    if !outcome.accessDenied { self.tracker.refreshFrontmostWindow() }
                }
                self.intentPipeline.registerExecutionResult(intent: intent, request: resolved, success: success)
                #if DESKMOTE_TEST
                self.publishFeedbackEntries()
                #endif
            }
        }
        if !accepted {
            retireAction(for: key)
            intentPipeline.registerExecutionResult(intent: intent, request: request, success: false)
            #if DESKMOTE_TEST
            publishFeedbackEntries()
            #endif
        }
    }

    nonisolated private static func resolve(_ request: PlatformActionRequest, hasFocus: Bool)
        -> PlatformActionRequest {
        guard request.kind == .minimizeWindow, !hasFocus else { return request }
        return PlatformActionRequest(kind: .activateWindow, windowID: request.windowID)
    }

    private func cancelAction(for key: String) {
        work.cancel(key: key)
        retireAction(for: key)
        intentPipeline.discardFeedback(for: [key])
        #if DESKMOTE_TEST
        publishFeedbackEntries()
        #endif
    }

    private func retireAction(for key: String, preservingEffects: Bool = false) {
        projectionInvalidationSubscriptions.removeValue(forKey: key)
        activatingTargets.removeValue(forKey: key)
        guard let token = actionTokens.removeValue(forKey: key), !preservingEffects else { return }
        if pendingMinimizations[key]?.token == token { pendingMinimizations.removeValue(forKey: key) }
    }

    private func handleSnapshotUpdate(_ newSnapshot: DockSnapshot) {
        var retainedActionIDs = Set<String>()
        var replacedIDs = Set<String>()
        for (id, window) in newSnapshot.windows {
            let replaced = snapshot.windows[id].map { $0.actionIdentity != window.actionIdentity }
                ?? work.isConfirmingClose(key: id.rawValue)
            if replaced {
                replacedIDs.insert(id.rawValue)
            } else {
                retainedActionIDs.insert(id.rawValue)
            }
        }
        for (key, target) in activatingTargets {
            if let atOriginalKey = newSnapshot.windows[target.windowID] {
                if !target.representsSameTarget(as: atOriginalKey.actionIdentity) {
                    retainedActionIDs.remove(key)
                    replacedIDs.insert(key)
                }
            } else if newSnapshot.windows.values.contains(where: { target.representsSameTarget(as: $0.actionIdentity) }) {
                retainedActionIDs.insert(key)
            }
        }
        for key in actionTokens.keys where !retainedActionIDs.contains(key) {
            let closed = !replacedIDs.contains(key) && work.contains(key: key, kind: .closeWindow)
            if closed && work.isConfirmingClose(key: key) {
                retainedActionIDs.insert(key)
                continue
            }
            retireAction(for: key, preservingEffects: closed)
        }
        work.retain(windowIDs: retainedActionIDs)
        if !replacedIDs.isEmpty {
            intentPipeline.discardFeedback(for: replacedIDs)
            for key in replacedIDs { pendingMinimizations.removeValue(forKey: key) }
        }
        if snapshot != newSnapshot { snapshot = newSnapshot }
        let now = monotonicNow()
        intentPipeline.reconcile(with: newSnapshot, now: now)
        #if DESKMOTE_TEST
        publishFeedbackEntries()
        #endif
        reconcilePendingMinimizations(now: now)
    }

    #if DESKMOTE_TEST
    private func publishFeedbackEntries() {
        feedbackTestProbe.setFeedbackEntries(intentPipeline.feedbackState.entriesByWindowID)
    }
    #endif


    #if DESKMOTE_TEST
    var pendingActionsForTesting: [Task<Void, Never>] { work.pendingForTesting }
    #endif

    private func reconcilePendingMinimizations(now: ContinuousClock.Instant) {
        guard !pendingMinimizations.isEmpty else { return }
        pendingMinimizations = pendingMinimizations.filter { id, request in
            guard let record = snapshot.windows[WindowID(rawValue: id)] else { return false }
            return record.status != .minimized && record.status != .hidden && record.status != .disappeared
                && request.requestedAt.duration(to: now) <= .seconds(4)
        }
    }
}
