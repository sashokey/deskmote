import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryEventReads {
    private let captures: InventoryCaptureCache
    private let finder: InventoryFinderRetries
    private let focusTracker: WindowFocusTracker
    private let history: InventoryCaptureHistory
    private let landing: InventoryReadResults
    private let launches: InventoryLaunchObservations
    private let probes: InventoryAbsenceProbes
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let observations: EventWindowObservations
    private let acquisition: EventSnapshotAcquisition
    private let work: AsyncWorkScope

    init(captures: InventoryCaptureCache, finder: InventoryFinderRetries,
         focusTracker: WindowFocusTracker, history: InventoryCaptureHistory,
         landing: InventoryReadResults, launches: InventoryLaunchObservations,
         probes: InventoryAbsenceProbes, processLife: InventoryProcessLifecycle,
         publication: InventoryPublication, readScheduler: InventoryReadScheduler,
         registry: InventoryProcesses, source: InventorySources, work: AsyncWorkScope) {
        self.captures = captures
        self.finder = finder
        self.focusTracker = focusTracker
        self.history = history
        self.landing = landing
        self.launches = launches
        self.probes = probes
        self.processLife = processLife
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        observations = EventWindowObservations(reader: source.reader)
        acquisition = EventSnapshotAcquisition(cgSnapshotProvider: source.cgSnapshotProvider,
            probeProvider: source.onScreenWindowIDsProvider, prober: source.absentSeatProber)
        self.work = work
    }

    func invalidateEventReads(pid: pid_t) {
        guard registry.apps[pid] != nil else { return }
        registry.invalidateReads(pid)
        finder.cancelFinderCreationRetry(pid: pid)
        readScheduler.supersedeEventRead(pid: pid)
    }

    func scheduleEventRead(
        pid: pid_t,
        source: InventoryReconcileSource,
        isPeriodic: Bool = false
    ) {
        scheduleEventRead(pid: pid, intent: EventReadIntent(source: source), isPeriodic: isPeriodic)
    }

    func scheduleEventRead(
        pid: pid_t,
        intent incoming: EventReadIntent,
        isPeriodic: Bool = false
    ) {
        guard work.isActive, let app = registry.apps[pid] else { return }
        let launch = launches.launchObservations[pid]
        let context = InventoryReadScheduler.Context(pid: pid, mutation: registry.mutationGenerations[pid, default: 0],
            finderRetryActive: finder.isActive(pid),
            awaitsFirstWindow: launch?.admittedFirstWindow == false && app.windowOrder.isEmpty,
            launchFocus: launch.map { _ in (focusTracker.revision(for: pid), focusTracker.foregroundRevision) })
        guard let admission = readScheduler.admit(incoming, in: context, isPeriodic: isPeriodic, currentIdentity: {
            let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
            return processLife.canReadTrackedProcess(pid: pid, identity: identity) ? identity : nil
        }, takeProbes: { probes.takeDueAbsenceProbes(pid: pid) }) else { return }
        launchEventRead(pid: pid, admission: admission)
    }

    private func launchEventRead(pid: pid_t, admission: InventoryReadScheduler.Admission) {
        let request = admission.request
        let observations = observations
        let snapshots = acquisition
        let ticket = captures.makeCGSnapshotReuseTicket(pid: pid)

        work.launch { [weak self] generation in
            let cancellation = OperationCancellation()
            guard let completed = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                () -> (EventAXRead, CGSnapshotAcquisition, [AbsentSeatProbeEvidence])? in
                guard let result = observations.read(pid: pid, admission: admission, cancellation: cancellation),
                      !cancellation.isCancelled else { return nil }
                return snapshots.capture(result, request: request, ticket: ticket, cancellation: cancellation)
            }), let read = completed else { return }
            let (result, acquisition, landedEvidence) = read
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), let pending = self.readScheduler.pending(pid),
                      pending.token == request.token else { return }
                let superseded = pending.isSuperseded
                if !superseded { self.captures.noteCGSnapshotAcquisition(acquisition) }
                self.completeEventRead(
                    pid: pid,
                    request: request,
                    result: result,
                    cgSnapshot: superseded ? acquisition.snapshot : self.history.current(acquisition.snapshot),
                    absenceEvidence: landedEvidence
                )
            }
        }
    }

    private func completeEventRead(
        pid: pid_t,
        request: PendingEventRead,
        result: EventAXRead,
        cgSnapshot: AppTrackerCGWindowSnapshot,
        absenceEvidence: [AbsentSeatProbeEvidence] = []
    ) {
        let landing = self.landing.landEventRead(
            pid: pid, request: request, result: result, cgSnapshot: cgSnapshot,
            absenceEvidence: absenceEvidence
        )
        switch landing {
        case .staleToken:
            return
        case .skipped:
            break
        case .reconciled(let seatsChanged):
            if case .unread? = result.inventory, request.intent.requestsInventory, !request.intent.isBackground {
                var retry = request.intent
                if retry.prioritizesCreationRead {
                    retry.clearCreationHints()
                } else if case .created(let windows, _) = result {
                    let readElements = Set(windows.map { AXElementKey(e: $0.element) })
                    retry.createdElements.removeAll { readElements.contains($0) }
                }
                readScheduler.deferEventRead(pid: pid, mergingOlder: retry)
            }
            let onScreenChanged = request.intent.source == .frontmostRefresh && !cgSnapshot.captureFailed
                && cgSnapshot.onScreenWindowIDs != publication.lastOnScreenCGIDs
            if seatsChanged || onScreenChanged {
                publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.captureFailed ? publication.lastOnScreenCGIDs : cgSnapshot.onScreenWindowIDs)
            }
            if case .inventory(_, let finderRetries) = result, !finderRetries.isEmpty {
                finder.queueFinderCreationRetry(finderRetries, after: request, cgSnapshot: cgSnapshot)
            }
        }
        if result.inventory == nil, request.intent.requestsInventory || (request.intent.launchProbe && launches.launchObservations[pid] != nil) {
            var remaining = request.intent
            remaining.clearCreationHints()
            readScheduler.deferEventRead(pid: pid, mergingOlder: remaining)
        }
        consumeNextEventRead(pid: pid, cgSnapshot: cgSnapshot)
        probes.armAbsenceProbes(pid: pid)
    }

    func consumeNextEventRead(pid: pid_t, cgSnapshot: AppTrackerCGWindowSnapshot) {
        guard readScheduler.pending(pid) == nil else { return }
        guard finder.isActive(pid) || finder.hasQueuedRead(pid) else {
            consumeTrailingEventRead(pid: pid)
            return
        }
        let hasTrailingCreation = readScheduler.trailing(pid)?.createdElements.isEmpty == false
        if hasTrailingCreation {
            consumeTrailingEventRead(pid: pid)
            guard readScheduler.pending(pid) == nil else { return }
        }
        let cgSnapshot = finder.applyFinderCreationRetryIfReady(pid: pid) ?? cgSnapshot
        guard !hasActiveInventoryRead(pid: pid) else { return }
        finder.consumeFinderCreationRetry(pid: pid, cgSnapshot: cgSnapshot)
        if !hasTrailingCreation, !hasActiveInventoryRead(pid: pid) { consumeTrailingEventRead(pid: pid) }
    }

    func hasActiveInventoryRead(pid: pid_t) -> Bool {
        readScheduler.pending(pid) != nil || finder.isActive(pid)
    }

    private func consumeTrailingEventRead(pid: pid_t, isPeriodic: Bool = false) {
        if let trailing = readScheduler.takeTrailing(pid), registry.apps[pid] != nil {
            scheduleEventRead(pid: pid, intent: trailing, isPeriodic: isPeriodic)
        }
    }

    func resumeDeferredInventoryEvents(processes: [pid_t]? = nil) {
        let ready = readScheduler.readyProcesses(among: processes) { finder.isActive($0) }
        for pid in ready { consumeTrailingEventRead(pid: pid, isPeriodic: true) }
    }
}
