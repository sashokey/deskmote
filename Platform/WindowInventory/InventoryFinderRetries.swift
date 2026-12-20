import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryFinderRetries {
    private let creation: InventoryCreatedWindows
    private let history: InventoryCaptureHistory
    private let launches: InventoryLaunchObservations
    private let probes: InventoryAbsenceProbes
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let work: AsyncWorkScope
    weak var events: InventoryEventReads?

    init(creation: InventoryCreatedWindows, history: InventoryCaptureHistory,
         launches: InventoryLaunchObservations, probes: InventoryAbsenceProbes,
         processLife: InventoryProcessLifecycle, publication: InventoryPublication,
         readScheduler: InventoryReadScheduler, registry: InventoryProcesses, source: InventorySources,
         work: AsyncWorkScope) {
        self.creation = creation
        self.history = history
        self.launches = launches
        self.probes = probes
        self.processLife = processLife
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.source = source
        self.work = work
    }

    struct QueuedFinderCreationRetry {
        let identity: ScanAdmissionDecision.ProcessIdentity
        let mutationGeneration: UInt64
        private(set) var batches: [[AXFinderCreationHint]] = []

        func contains(_ element: AXElementKey) -> Bool {
            batches.joined().contains { $0.element == element }
        }

        mutating func enqueue(_ hints: [AXFinderCreationHint], admitting accepts: (AXFinderCreationHint) -> Bool) -> Bool {
            var known = Set(batches.joined().map(\.element))
            let batch = hints.filter { accepts($0) && known.insert($0.element).inserted }
            guard !batch.isEmpty else { return false }
            batches.append(batch)
            return true
        }

        mutating func takeNext(admitting accepts: (AXFinderCreationHint) -> Bool) -> [AXFinderCreationHint]? {
            var knownIDs = Set<CGWindowID>()
            batches = batches.compactMap { batch in
                let eligible = batch.filter { hint in
                    accepts(hint) && (hint.windowID.map { knownIDs.insert($0).inserted } ?? true)
                }
                return eligible.isEmpty ? nil : eligible
            }
            return batches.isEmpty ? nil : batches.removeFirst()
        }
    }

    struct FinderCreationRetryResult {
        let windows: [AXWindowSnapshot]
        let cgSnapshot: AppTrackerCGWindowSnapshot

        func survivingWindows(in current: AppTrackerCGWindowSnapshot) -> [AXWindowSnapshot] {
            guard !cgSnapshot.captureFailed, !current.captureFailed,
                  let previousTime = cgSnapshot.capturedAt, let currentTime = current.capturedAt,
                  previousTime < currentTime else { return windows }
            var surviving = windows
            surviving.removeAll { window in
                guard let id = window.cgWindowID else { return false }
                return cgSnapshot.allWindowIDs.contains(id) && !current.allWindowIDs.contains(id)
            }
            return surviving
        }
    }

    struct ActiveFinderCreationRetry {
        let token: UInt64
        let identity: ScanAdmissionDecision.ProcessIdentity
        let mutationGeneration: UInt64
        let elements: [AXElementKey]
        let cancellation: OperationCancellation
        var result: FinderCreationRetryResult? = nil
    }

    private var queuedFinderCreationRetries: [pid_t: QueuedFinderCreationRetry] = [:]

    private var activeFinderCreationRetries: [pid_t: ActiveFinderCreationRetry] = [:]

    func isActive(_ pid: pid_t) -> Bool { activeFinderCreationRetries[pid] != nil }

    func hasQueuedRead(_ pid: pid_t) -> Bool { queuedFinderCreationRetries[pid] != nil }

    func contains(_ element: AXElementKey, pid: pid_t) -> Bool {
        if activeFinderCreationRetries[pid]?.elements.contains(element) == true { return true }
        guard let queued = queuedFinderCreationRetries[pid],
              queued.mutationGeneration == registry.mutationGenerations[pid, default: 0] else { return false }
        return queued.contains(element)
    }

    func queueFinderCreationRetry(_ hints: [AXFinderCreationHint], after request: PendingEventRead,
                                          cgSnapshot: AppTrackerCGWindowSnapshot) {
        let pid = request.identity.pid
        guard work.isActive, let app = registry.apps[pid], app.processGeneration == registry.processGeneration(request.identity),
              registry.mutationGenerations[pid, default: 0] == request.mutationGeneration else { return }
        var queued = QueuedFinderCreationRetry(identity: request.identity, mutationGeneration: request.mutationGeneration)
        if let previous = queuedFinderCreationRetries[pid], previous.identity == queued.identity,
           previous.mutationGeneration == queued.mutationGeneration {
            queued = previous
        }
        let added = queued.enqueue(hints) { hint in
            creation.canAdmitCreatedWindow(hint.element, id: hint.windowID, in: app, cgSnapshot: cgSnapshot)
        }
        if added { queuedFinderCreationRetries[pid] = queued }
    }

    func consumeFinderCreationRetry(pid: pid_t, cgSnapshot: AppTrackerCGWindowSnapshot) {
        guard var queued = queuedFinderCreationRetries.removeValue(forKey: pid), work.isActive, let app = registry.apps[pid],
              registry.mutationGenerations[pid, default: 0] == queued.mutationGeneration else { return }
        let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
        guard ScanAdmissionDecision.ProcessIdentity.matches(probed: queued.identity, current: identity),
              processLife.canReadTrackedProcess(pid: pid, identity: identity) else { return }

        guard let candidates = queued.takeNext(admitting: { hint in
            creation.canAdmitCreatedWindow(hint.element, id: hint.windowID, in: app, cgSnapshot: cgSnapshot)
        }) else { return }
        if !queued.batches.isEmpty { queuedFinderCreationRetries[pid] = queued }

        let token = readScheduler.nextToken()
        let cancellation = OperationCancellation()
        activeFinderCreationRetries[pid] = ActiveFinderCreationRetry(token: token, identity: identity,
            mutationGeneration: queued.mutationGeneration, elements: candidates.map(\.element), cancellation: cancellation)
        let reader = self.source.reader
        let captureCG = source.cgSnapshotProvider
        work.launch { [weak self] generation in
            guard let completed = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                () -> FinderCreationRetryResult? in
                let recovered = reader.recoverFinderCreatedWindows(forPID: pid, hints: candidates, messagingTimeout: 0.1,
                                                                   cancellation: cancellation) { id in
                    InventoryCreatedWindows.permitsCreatedWindowID(id, pid: pid, cgSnapshot: cgSnapshot)
                }
                guard !cancellation.isCancelled else { return nil }
                let windows = recovered.filter { window in
                    candidates.contains { hint in
                        CFEqual(hint.element.e, window.element) && (hint.windowID == nil || hint.windowID == window.cgWindowID)
                    }
                }
                return FinderCreationRetryResult(windows: windows, cgSnapshot: windows.isEmpty ? .failed : captureCG())
            }), let result = completed else { return }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation),
                      self.activeFinderCreationRetries[pid]?.token == token else { return }
                self.activeFinderCreationRetries[pid]?.result = result
                self.events?.consumeNextEventRead(pid: pid, cgSnapshot: result.cgSnapshot)
                self.probes.armAbsenceProbes(pid: pid)
            }
        }
    }

    func applyFinderCreationRetryIfReady(pid: pid_t) -> AppTrackerCGWindowSnapshot? {
        guard let active = activeFinderCreationRetries[pid], let result = active.result else { return nil }
        activeFinderCreationRetries.removeValue(forKey: pid)
        guard registry.mutationGenerations[pid, default: 0] == active.mutationGeneration,
              let app = registry.trackedApp(matching: active.identity) else { return nil }
        let cgSnapshot = history.current(result.cgSnapshot)
        let windows = result.survivingWindows(in: cgSnapshot)
        if creation.admitCreatedWindows(windows, for: app, cgSnapshot: cgSnapshot) {
            launches.recordLaunchWindowAdmission(pid: pid)
            launches.finishExhaustedLaunchFocus(pid: pid)
            publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.captureFailed ? publication.lastOnScreenCGIDs : cgSnapshot.onScreenWindowIDs)
        }
        return cgSnapshot.captureFailed ? nil : cgSnapshot
    }

    func cancelFinderCreationRetry(pid: pid_t) {
        queuedFinderCreationRetries.removeValue(forKey: pid)
        activeFinderCreationRetries.removeValue(forKey: pid)?.cancellation.cancel()
    }

    func reset() {
        queuedFinderCreationRetries.removeAll()
        activeFinderCreationRetries.removeAll()
    }
}
