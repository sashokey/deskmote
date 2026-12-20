import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryPolling {
    private let attribution: InventoryDisplayEvidence
    private let discovery: InventoryDiscovery
    private let eligibility: InventoryEligibility
    private let events: InventoryEventReads
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let scanState: InventoryDiscoveryCache
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(attribution: InventoryDisplayEvidence, discovery: InventoryDiscovery,
         eligibility: InventoryEligibility, events: InventoryEventReads,
         processLife: InventoryProcessLifecycle, publication: InventoryPublication,
         readScheduler: InventoryReadScheduler, registry: InventoryProcesses,
         scanState: InventoryDiscoveryCache, source: InventorySources, work: AsyncWorkScope) {
        self.attribution = attribution
        self.discovery = discovery
        self.eligibility = eligibility
        self.events = events
        self.processLife = processLife
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.scanState = scanState
        self.source = source
        self.work = work
    }

    private var onScreenProbes: [pid_t: OnScreenProbe] = [:]

    private struct OnScreenProbe {
        private static let retryDelays: [TimeInterval] = [0.5, 1, 2, 5]
        let windows: Set<CGWindowID>
        let attempt: Int
        let nextReadAt: TimeInterval

        init(windows: Set<CGWindowID>, previous: Self?, now: TimeInterval) {
            let lastAttempt = previous?.windows == windows ? previous?.attempt ?? -1 : -1
            attempt = min(lastAttempt + 1, Self.retryDelays.count - 1)
            self.windows = windows
            nextReadAt = now + Self.retryDelays[attempt]
        }
    }

    func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant) {
        guard work.isActive, scanState.lastOnScreenPollAt.map({ $0 < capturedAt }) ?? true,
              attribution.isInCurrentOverlapEpoch(capturedAt) else { return }
        scanState.recordPoll(at: capturedAt)
        guard !snapshot.captureFailed else {
            clearPollEvidence()
            return
        }
        if attribution.refreshDisplayAttributionFromCG(snapshot, onScreenPoll: true) {
            publication.rebuildSnapshot(onScreenCGIDs: snapshot.onScreenWindowIDs)
        }
        probeNewOnScreenWindows(in: snapshot)
    }

    func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant) {
        guard work.isActive, attribution.isInCurrentOverlapEpoch(capturedAt), let id = target.cgWindowID,
              let record = publication.snapshot.windows[target.windowID], record.actionIdentity == target,
              record.status == .active,
              let app = registry.apps[target.pid], app.processGeneration == target.processGeneration,
              var seat = app.windowsByID[id], seat.token == target.groupID,
              seat.actionTarget?.id == target.targetID, seat.borderlessFullscreenFrame != nil,
              attribution.updateBorderlessFullscreen(in: &seat, frame: frame, at: capturedAt) else { return }
        registry.updateSeat(pid: target.pid, id: id) { $0 = seat }
        publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs)
    }

    func resetOnScreenInventory() {
        scanState.recordPoll(at: nil)
        clearPollEvidence()
    }

    private func clearPollEvidence() {
        attribution.discardAllPending()
        onScreenProbes.removeAll()
        scanState.clearPollEvidence()
    }

    private func validatePollExclusions(in snapshot: AppTrackerCGWindowSnapshot, now: TimeInterval) {
        for (pid, memo) in scanState.scanMemos {
            guard let expiry = memo.pollExpiry else { continue }
            let ids = snapshot.windowIDsByPID[pid] ?? []
            let visible = ids == memo.lastCGIDs && ids.allSatisfy {
                snapshot.ownerPIDByWindowID[$0] == pid && snapshot.alphaByWindowID[$0] != 0
            }
            if visible, now < expiry, !scanState.scanDirtyPIDs.contains(pid),
               let app = eligibility.applicationForAdmission(pid: pid) {
                let current = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
                let decision = ScanProbeGateDecision.decisionFromEvidence(.init(
                    captureFailed: snapshot.captureFailed, cgWindowIDs: ids,
                    cgParents: ScanProbeGateDecision.parents(for: ids, in: snapshot.parentWindowIDs),
                    memo: memo, currentIdentity: current, workspaceDirty: false, slowFullScanDue: false))
                if decision == .skipMemoized { continue }
            }
            scanState.remember(nil, for: pid)
            onScreenProbes[pid] = nil
        }
    }

    private func probeNewOnScreenWindows(in snapshot: AppTrackerCGWindowSnapshot) {
        let now = source.uptimeProvider()
        var untracked: Set<pid_t> = []
        var remaining: [pid_t: OnScreenProbe] = [:]
        if scanState.scanGateEnabled { validatePollExclusions(in: snapshot, now: now) }
        for (pid, ids) in snapshot.windowIDsByPID {
            let app = registry.apps[pid]
            if app == nil, scanState.scanGateEnabled, scanState.scanMemos[pid]?.pollExpiry != nil { continue }
            guard app?.isHidden != true else { continue }
            let unresolved = ids.filter { id in
                guard snapshot.alphaByWindowID[id] != 0, snapshot.ownerPIDByWindowID[id] == pid else { return false }
                if let seat = app?.windowsByID[id] {
                    guard !seat.isMinimized, seat.acceptsDisplayEvidence(snapshot.capturedAt) else { return false }
                    if let parent = snapshot.parentWindowIDs[id] { return parent != 0 }
                    let display = WindowDisplayAttribution.displayUUID(for: snapshot.boundsByWindowID[id], table: attribution.displayTable)
                    return display.map { $0 != seat.displayUUID } ?? false
                }
                return app?.shadowTabCgIDs.contains(id) != true && snapshot.isNormalRoot(windowID: id, pid: pid)
            }
            guard !unresolved.isEmpty else { continue }
            let previous = onScreenProbes[pid]
            if let previous, previous.windows == unresolved {
                remaining[pid] = previous
                if now < previous.nextReadAt { continue }
            }
            if let app {
                let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
                guard !events.hasActiveInventoryRead(pid: pid), processLife.canReadTrackedProcess(pid: pid, identity: identity),
                      readScheduler.canRetryInventory(identity: identity, isPeriodic: true) else { continue }
                events.scheduleEventRead(pid: pid, source: .periodicReconcile, isPeriodic: true)
            } else {
                guard !scanState.isScanningCandidates, let running = eligibility.applicationForAdmission(pid: pid),
                      eligibility.isWindowCandidate(running), !eligibility.isTerminatedForAdmission(running) else { continue }
                untracked.insert(pid)
            }
            remaining[pid] = OnScreenProbe(windows: unresolved, previous: previous, now: now)
        }
        onScreenProbes = remaining
        if !untracked.isEmpty { discovery.scanNonAdmittedApps(onScreenPIDs: untracked, poll: snapshot) }
    }
}
