import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryCaptureHistory {
    private var latestCGSnapshot: AppTrackerCGWindowSnapshot?

    func current(_ snapshot: AppTrackerCGWindowSnapshot) -> AppTrackerCGWindowSnapshot {
        guard let capturedAt = snapshot.capturedAt else { return snapshot }
        if let latest = latestCGSnapshot, let latestCapturedAt = latest.capturedAt {
            if capturedAt <= latestCapturedAt { return latest }
        }
        latestCGSnapshot = snapshot
        return snapshot
    }

    func reset() {
        latestCGSnapshot = nil
    }
}
@MainActor
final class InventoryCaptureCache {
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions

    init(registry: InventoryProcesses, source: InventorySources, subscriptions: InventorySubscriptions) {
        self.registry = registry
        self.source = source
        self.subscriptions = subscriptions
    }

    private var cgEventGeneration: UInt64 = 0
    private(set) var cachedCGSnapshot: AppTrackerCGWindowSnapshot?
    private(set) var cachedCGProbeIDs: Set<CGWindowID>?
    private(set) var cachedCGAtUptime: TimeInterval = -.infinity
    private var cachedCGGeneration: UInt64 = 0

    func invalidate() { cgEventGeneration &+= 1 }

    func makeCGSnapshotReuseTicket(pid: pid_t) -> CGSnapshotReuseTicket {
        let now = source.uptimeProvider()
        let app = registry.apps[pid]
        let input = CGSnapshotReuseDecision.Input(
            usesSnapshotCache: source.cgSnapshotReuseEnabled,
            hasCachedSnapshot: cachedCGSnapshot != nil && cachedCGProbeIDs != nil,
            didCacheReadFail: cachedCGSnapshot?.captureFailed ?? true,
            cachedSnapshotAge: now - cachedCGAtUptime,
            isSnapshotGenerationCurrent: cachedCGGeneration == cgEventGeneration,
            hasPendingAbsenceCheck: app?.windowOrder.contains {
                app?.windowsByID[$0]?.minAbsentSince != nil
            } ?? false,
            hasUnresolvedPhantomSeat: app?.windowOrder.contains {
                app?.windowsByID[$0]?.everSeenVisible == false
            } ?? false,
            hasActiveWindowObserver: subscriptions.observerActive(pid: pid)
        )
        return CGSnapshotReuseTicket(
            input: input,
            cachedSnapshot: cachedCGSnapshot,
            cachedProbeIDs: cachedCGProbeIDs,
            uptime: now,
            generation: cgEventGeneration,
            seatedWindowIDs: Set(app?.windowOrder ?? [])
        )
    }

    func noteCGSnapshotAcquisition(_ acquisition: CGSnapshotAcquisition) {
        guard source.cgSnapshotReuseEnabled, acquisition.fresh, !acquisition.snapshot.captureFailed,
              let probe = acquisition.probeIDs,
              acquisition.ticket.uptime >= cachedCGAtUptime else { return }
        cachedCGSnapshot = acquisition.snapshot
        cachedCGProbeIDs = probe
        cachedCGAtUptime = acquisition.ticket.uptime
        cachedCGGeneration = acquisition.ticket.generation
    }

    func reset() {
        cgEventGeneration &+= 1
        cachedCGSnapshot = nil
    }
}
