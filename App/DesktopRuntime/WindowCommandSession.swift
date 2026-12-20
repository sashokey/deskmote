import AppKit
import Combine
import CoreGraphics
import Foundation

@MainActor
protocol WindowCommandInventory: AnyObject {
    var snapshot: DockSnapshot { get }
    var isRunning: Bool { get }
}

@MainActor
final class WindowCommandSession {
    weak var inventory: (any WindowCommandInventory)?
    private var snapshot: DockSnapshot { inventory?.snapshot ?? .empty }

    #if DESKMOTE_TEST
    let feedbackTestProbe = WindowFeedbackTestProbe()
    #endif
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

    init(tracker: any WindowInventoryTracking, executor: any WindowActionExecuting,
         isAppFrontmost: @escaping (pid_t) -> Bool, monotonicNow: @escaping () -> ContinuousClock.Instant) {
        self.tracker = tracker
        self.actionExecutor = executor
        self.monotonicNow = monotonicNow
        self.intentPipeline = IntentPipeline(actionPlanning: LifecycleActionPlanner(isAppFrontmost: isAppFrontmost),
                                             monotonicNow: monotonicNow)
    }

    func restart() -> UInt64 {
        work.restart()
        return work.generation
    }

    func isCurrent(_ generation: UInt64) -> Bool { work.isCurrent(generation) }

    func cancelAll() {
        work.stop()
        actionTokens.removeAll()
        activatingTargets.removeAll()
        projectionInvalidationSubscriptions.removeAll()
    }

    func resetFeedback() {
        pendingMinimizations.removeAll()
        intentPipeline.reset()
        #if DESKMOTE_TEST
        publishFeedbackEntries()
        #endif
    }

    func trigger(_ intent: UserIntent, expected: WindowActionIdentity,
                 projectionInvalidations: AnyPublisher<Void, Never>,
                 isProjectionCurrent: @escaping @MainActor @Sendable () -> Bool) {
        guard snapshot.windows[intent.windowID]?.actionIdentity == expected, isProjectionCurrent() else { return }
        trigger(intent, projectionInvalidations: projectionInvalidations, isProjectionCurrent: isProjectionCurrent)
    }

    func trigger(_ intent: UserIntent, projectionInvalidations: AnyPublisher<Void, Never>? = nil,
                         isProjectionCurrent: (@MainActor @Sendable () -> Bool)? = nil) {
        guard inventory?.isRunning == true, let current = snapshot.windows[intent.windowID] else { return }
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
            let result = await WindowCommandExecution(executor: executor, capturedSnapshot: capturedSnapshot,
                intent: intent, request: request, forcedMinimizedPrior: forcedMinimizedPrior).run(cancellation)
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

    func retainTargets(in newSnapshot: DockSnapshot) {
        var retention = CommandTargetRetention(previous: snapshot, current: newSnapshot,
                                               activating: activatingTargets, queue: work)
        for key in actionTokens.keys where !retention.retained.contains(key) {
            let closed = !retention.replaced.contains(key) && work.contains(key: key, kind: .closeWindow)
            if closed && work.isConfirmingClose(key: key) {
                retention.confirmClose(key)
                continue
            }
            retireAction(for: key, preservingEffects: closed)
        }
        work.retain(windowIDs: retention.retained)
        if !retention.replaced.isEmpty {
            intentPipeline.discardFeedback(for: retention.replaced)
            for key in retention.replaced { pendingMinimizations.removeValue(forKey: key) }
        }
    }

    func reconcileFeedback(with newSnapshot: DockSnapshot) {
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
    var actionTokenWindowIDsForTesting: Set<String> { Set(actionTokens.keys) }
    var pendingActionsForTesting: [Task<Void, Never>] { work.pendingForTesting }
    #endif

    private func reconcilePendingMinimizations(now: ContinuousClock.Instant) {
        guard !pendingMinimizations.isEmpty else { return }
        let snapshot = self.snapshot
        pendingMinimizations = pendingMinimizations.filter { id, request in
            guard let record = snapshot.windows[WindowID(rawValue: id)] else { return false }
            return record.status != .minimized && record.status != .hidden && record.status != .disappeared
                && request.requestedAt.duration(to: now) <= .seconds(4)
        }
    }
}

private struct WindowCommandExecution: Sendable {
    let executor: any WindowActionExecuting
    let capturedSnapshot: DockSnapshot
    let intent: UserIntent
    let request: PlatformActionRequest
    let forcedMinimizedPrior: Bool

    nonisolated func run(_ cancellation: OperationCancellation) async -> (PlatformActionRequest, WindowActionResult)? {
        await AsyncWorkScope.performBlocking(cancellation: cancellation) {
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
    }

    nonisolated private static func resolve(_ request: PlatformActionRequest, hasFocus: Bool)
        -> PlatformActionRequest {
        guard request.kind == .minimizeWindow, !hasFocus else { return request }
        return PlatformActionRequest(kind: .activateWindow, windowID: request.windowID)
    }
}

@MainActor
private struct CommandTargetRetention {
    private(set) var retained = Set<String>()
    private(set) var replaced = Set<String>()

    init(previous: DockSnapshot, current: DockSnapshot, activating: [String: WindowActionIdentity],
         queue: WindowActionQueue) {
        for (id, window) in current.windows {
            let changed = previous.windows[id].map { $0.actionIdentity != window.actionIdentity }
                ?? queue.isConfirmingClose(key: id.rawValue)
            if changed {
                replaced.insert(id.rawValue)
            } else {
                retained.insert(id.rawValue)
            }
        }
        for (key, target) in activating {
            if let atOriginalKey = current.windows[target.windowID] {
                if !target.representsSameTarget(as: atOriginalKey.actionIdentity) {
                    retained.remove(key)
                    replaced.insert(key)
                }
            } else if current.windows.values.contains(where: { target.representsSameTarget(as: $0.actionIdentity) }) {
                retained.insert(key)
            }
        }
    }

    mutating func confirmClose(_ key: String) { retained.insert(key) }
}
