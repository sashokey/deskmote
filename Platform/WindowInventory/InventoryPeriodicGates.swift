import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryPeriodicGates {
    private let captures: InventoryCaptureCache
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions

    init(captures: InventoryCaptureCache, source: InventorySources,
         subscriptions: InventorySubscriptions) {
        self.captures = captures
        self.source = source
        self.subscriptions = subscriptions
    }

    struct ReconcileGateState {
        var lastCGIDs: Set<CGWindowID>
        var lastFullReadUptime: TimeInterval
        var dirty: Bool
        var lastReadWasUnread: Bool
        var lastRoundChanged: Bool
        var lastSeatOnScreenIDs: Set<CGWindowID>
    }

    private var gateStates: [pid_t: ReconcileGateState] = [:]

    func reset() { gateStates.removeAll() }

    func retire(_ pid: pid_t) { gateStates.removeValue(forKey: pid) }

    func markUnread(_ pid: pid_t) { gateStates[pid]?.lastReadWasUnread = true }

    func record(_ state: ReconcileGateState, for pid: pid_t) { gateStates[pid] = state }

    func markReconcileGateDirty(pid: pid_t) {
        gateStates[pid]?.dirty = true
        captures.invalidate()
    }

    func shouldSkipPeriodicRead(
        pid: pid_t,
        app: AppEntry,
        cgSnapshot: AppTrackerCGWindowSnapshot
    ) -> Bool {
        if !cgSnapshot.captureFailed, app.windowOrder.contains(where: {
            guard let owner = cgSnapshot.ownerPIDByWindowID[$0] else { return false }
            return owner != pid || cgSnapshot.parentWindowIDs[$0].map { $0 != 0 } == true
        }) { return false }
        let gate = gateStates[pid]
        let input = PeriodicReconcileSkipDecision.Input(
            captureFailed: cgSnapshot.captureFailed,
            currentCGIDs: cgSnapshot.windowIDsByPID[pid] ?? [],
            lastObservedCGIDs: gate?.lastCGIDs,
            dirtySinceLastRead: gate?.dirty ?? true,
            hasPendingAbsenceCheck: app.windowOrder.contains { app.windowsByID[$0]?.minAbsentSince != nil },
            hasUnresolvedPhantomSeat: app.windowOrder.contains { app.windowsByID[$0]?.everSeenVisible == false },
            lastReadWasUnread: gate?.lastReadWasUnread ?? true,
            lastRoundChanged: gate?.lastRoundChanged ?? true,
            hasActiveWindowObserver: subscriptions.observerActive(pid: pid),
            allSeatsSubscribed: subscriptions.allSeatsSubscribed(pid: pid, app: app),
            uptimeSinceLastFullRead: gate.map { source.uptimeProvider() - $0.lastFullReadUptime } ?? .infinity,
            seatOnScreenChanged: source.absentSeatReleaseEnabled && gate.map {
                $0.lastSeatOnScreenIDs != Set(app.windowOrder).intersection(cgSnapshot.onScreenWindowIDs)
            } ?? false
        )
        return PeriodicReconcileSkipDecision.decisionFromEvidence(input) == .skip
    }
}

@MainActor
final class InventoryPeriodicReads {
    private let attribution: InventoryDisplayEvidence
    private let discovery: InventoryDiscovery
    private let focusReads: InventoryFocusReads
    private let focusTracker: WindowFocusTracker
    private let foregroundState: InventoryForeground
    private let history: InventoryCaptureHistory
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let source: InventorySources
    let batch: PeriodicWindowBatch

    init(attribution: InventoryDisplayEvidence, discovery: InventoryDiscovery,
         focusReads: InventoryFocusReads, focusTracker: WindowFocusTracker,
         foregroundState: InventoryForeground, history: InventoryCaptureHistory,
         processLife: InventoryProcessLifecycle, publication: InventoryPublication,
         source: InventorySources, batch: PeriodicWindowBatch) {
        self.attribution = attribution
        self.discovery = discovery
        self.focusReads = focusReads
        self.focusTracker = focusTracker
        self.foregroundState = foregroundState
        self.history = history
        self.processLife = processLife
        self.publication = publication
        self.source = source
        self.batch = batch
    }

    func reconcile() {
        let previousForeground = focusTracker.foregroundRevision
        let foreground = foregroundState.sampleFocusForeground()
        var changed = foreground.revision != previousForeground

        if processLife.retireInvalidProcesses() { changed = true }

        let cgSnapshot = history.current(source.cgSnapshotProvider())
        if attribution.refreshDisplayAttributionFromCG(cgSnapshot) { changed = true }

        focusReads.requestSystemFocusedWindowRead(invalidate: false, foreground: foreground)
        if changed {
            publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.captureFailed ? publication.lastOnScreenCGIDs : cgSnapshot.onScreenWindowIDs,
                            foreground: foreground)
        }
        batch.scheduleDueProbes()
        batch.schedulePeriodicBatchRead(cgSnapshot: cgSnapshot, timeout: source.periodicReconcileTimeout)
        discovery.scanNonAdmittedApps(cgSnapshot: cgSnapshot)
    }
}

@MainActor
final class PeriodicWindowBatch {
    private let events: InventoryEventReads
    private let gates: InventoryPeriodicGates
    private let history: InventoryCaptureHistory
    private let landing: InventoryReadResults
    private let probes: InventoryAbsenceProbes
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions
    private let work: AsyncWorkScope

    init(events: InventoryEventReads, gates: InventoryPeriodicGates,
         history: InventoryCaptureHistory, landing: InventoryReadResults,
         probes: InventoryAbsenceProbes, processLife: InventoryProcessLifecycle,
         publication: InventoryPublication, readScheduler: InventoryReadScheduler,
         registry: InventoryProcesses, source: InventorySources, subscriptions: InventorySubscriptions,
         work: AsyncWorkScope) {
        self.events = events
        self.gates = gates
        self.history = history
        self.landing = landing
        self.probes = probes
        self.processLife = processLife
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.source = source
        self.subscriptions = subscriptions
        self.work = work
    }

    func scheduleDueProbes() {
        for pid in registry.appOrder where !events.hasActiveInventoryRead(pid: pid) && probes.hasDueAbsenceProbe(pid: pid) {
            events.scheduleEventRead(pid: pid, source: .absenceProbe, isPeriodic: true)
        }
    }

    func schedulePeriodicBatchRead(cgSnapshot: AppTrackerCGWindowSnapshot, timeout: TimeInterval) {
        guard work.isActive else { return }
        events.resumeDeferredInventoryEvents()
        subscriptions.startAll()
        var batch: [(pid: pid_t, request: QueuedPeriodicRead)] = []
        for pid in registry.appOrder {
            guard !events.hasActiveInventoryRead(pid: pid), !readScheduler.hasPeriodicRead(pid),
                  let app = registry.apps[pid] else { continue }
            let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
            guard processLife.canReadTrackedProcess(pid: pid, identity: identity),
                  readScheduler.canRetryInventory(identity: identity, isPeriodic: true) else { continue }
            if source.reconcileSkipEnabled, gates.shouldSkipPeriodicRead(pid: pid, app: app, cgSnapshot: cgSnapshot) {
                continue
            }
            let request = readScheduler.queuePeriodic(identity)
            batch.append((pid, request))
        }
        guard !batch.isEmpty else { return }
        let reader = self.source.reader
        let pending = batch

        work.launch { [weak self] generation in
            for entry in pending {
                guard !Task.isCancelled else { return }
                guard let request = await self?.beginPeriodicRead(
                    pid: entry.pid, request: entry.request, generation: generation
                ) else { continue }
                let cancellation = OperationCancellation()
                guard let result = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                    reader.inventoryWindows(forPID: entry.pid, messagingTimeout: timeout, cancellation: cancellation)
                }) else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.work.isCurrent(generation) else { return }
                    self.completePeriodicRead(pid: entry.pid, request: request, result: result,
                                              cgSnapshot: cgSnapshot, generation: generation)
                }
            }
        }
    }

    private func beginPeriodicRead(pid: pid_t, request: QueuedPeriodicRead, generation: UInt64) -> PendingEventRead? {
        guard work.isCurrent(generation), readScheduler.takePeriodic(request) else { return nil }
        guard !events.hasActiveInventoryRead(pid: pid), let app = registry.apps[pid],
              app.processGeneration == registry.processGeneration(request.identity) else { return nil }
        let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
        guard ScanAdmissionDecision.ProcessIdentity.matches(probed: request.identity, current: identity),
              readScheduler.canRetryInventory(identity: identity, isPeriodic: true) else { return nil }
        return readScheduler.startPeriodic(request, mutation: registry.mutationGenerations[pid, default: 0])
    }

    private func completePeriodicRead(pid: pid_t, request: PendingEventRead, result: AXWindowReadResult,
                                      cgSnapshot: AppTrackerCGWindowSnapshot, generation: UInt64) {
        guard let pending = readScheduler.pending(pid), pending.token == request.token else { return }
        let cgSnapshot = pending.isSuperseded ? cgSnapshot : history.current(cgSnapshot)
        switch landing.landEventRead(pid: pid, request: request, result: .inventory(result), cgSnapshot: cgSnapshot) {
        case .staleToken:
            return
        case .skipped:
            break
        case .reconciled(let changed):
            if changed { publication.schedulePeriodicSnapshot(request: request, cgSnapshot: cgSnapshot, generation: generation) }
        }
        events.consumeNextEventRead(pid: pid, cgSnapshot: cgSnapshot)
        probes.armAbsenceProbes(pid: pid)
    }
}
