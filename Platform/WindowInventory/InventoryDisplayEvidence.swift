import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryDisplayEvidence {
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let spaceInvalidations: PassthroughSubject<CGWindowID, Never>

    init(registry: InventoryProcesses, source: InventorySources,
         spaceInvalidations: PassthroughSubject<CGWindowID, Never>) {
        self.registry = registry
        self.source = source
        self.spaceInvalidations = spaceInvalidations
        displayTable = source.displayTableProvider()
    }

    private(set) var displayTable: WindowDisplayAttribution.Table
    private(set) var screenTopology: ScreenTopologySnapshot?
    private(set) var displayTopologyRevision: UInt64 = 0

    struct CGDisplayEvidence {
        let pid: pid_t
        let seatCreatedAt: Date
        let actionTargetID: UUID?
        let key: String
        let size: CGSize
        let capturedAt: ContinuousClock.Instant?

        func confirms(_ prior: Self) -> Bool {
            guard pid == prior.pid, seatCreatedAt == prior.seatCreatedAt,
                  actionTargetID == prior.actionTargetID, key == prior.key, size == prior.size else { return false }
            guard let earlier = prior.capturedAt else { return true }
            return capturedAt.map { $0 > earlier } == true
        }
    }

    private var pendingCGDisplayKeys: [CGWindowID: CGDisplayEvidence] = [:]

    private(set) var overlapInvalidatedAt: ContinuousClock.Instant?

    private var nextOverlapRevision: UInt64 = 0

    @discardableResult
    func applyDisplaySample(_ sample: DisplaySample, to seat: WindowEntry,
                                    pid: pid_t, id: CGWindowID,
                                    updatesConfirmedBounds: Bool = true) -> Bool {
        guard seat.acceptsDisplayEvidence(sample.capturedAt), var app = registry.apps[pid] else { return false }
        var updated = seat
        let fullscreenChanged = sample.isVisibleRoot
            && updateBorderlessFullscreen(in: &updated, frame: sample.bounds, at: sample.capturedAt)
        if fullscreenChanged { app.windowsByID[id] = updated }
        let changed = applyDisplaySample(sample, in: &app, id: id, updatesConfirmedBounds: updatesConfirmedBounds)
        registry.commitSeats(app)
        pendingCGDisplayKeys.removeValue(forKey: id)
        return changed || fullscreenChanged
    }

    func applyDisplaySample(_ sample: DisplaySample, in app: inout AppEntry, id: CGWindowID,
                                    updatesConfirmedBounds: Bool = true) -> Bool {
        guard var updated = app.windowsByID[id] else { return false }
        let displayChanged = sample.display != updated.displayUUID
        let oldOverlap = updated.displayOverlap
        let wasRecheckingOverlap = updated.isRecheckingDisplayOverlap
        updated.displayUUID = sample.display
        if updatesConfirmedBounds { updated.confirmedCGDisplayBounds = sample.bounds }
        updated.displayEvidenceAt = sample.capturedAt
        if sample.isVisibleRoot, let capturedAt = sample.capturedAt, isInCurrentOverlapEpoch(capturedAt) {
            recordExactFrame(sample.bounds, at: capturedAt, on: &updated)
        } else if displayChanged {
            updated.displayOverlap = nil
        }
        app.windowsByID[id] = updated
        return displayChanged || updated.displayOverlap != oldOverlap
            || updated.isRecheckingDisplayOverlap != wasRecheckingOverlap
    }

    func isInCurrentOverlapEpoch(_ capturedAt: ContinuousClock.Instant) -> Bool {
        overlapInvalidatedAt.map { capturedAt >= $0 } ?? true
    }

    func matchesExactSource(_ bounds: CGRect, seat: WindowEntry) -> Bool {
        if let previous = seat.lastExactCGFrame, previous.bounds == bounds,
           previous.topologyRevision == displayTopologyRevision, previous.display == seat.displayUUID { return true }
        return WindowDisplayAttribution.displayUUID(for: bounds, table: displayTable) == seat.displayUUID
    }

    func recordExactFrame(_ bounds: CGRect, at capturedAt: ContinuousClock.Instant, on seat: inout WindowEntry) {
        let previous = seat.lastExactCGFrame
        seat.lastExactCGFrame = ExactWindowFrame(bounds: bounds, capturedAt: capturedAt,
                                                 topologyRevision: displayTopologyRevision, display: seat.displayUUID)
        seat.displayEvidenceAt = capturedAt
        if previous?.bounds == bounds, previous?.topologyRevision == displayTopologyRevision,
           seat.displayOverlap != nil || !seat.needsOverlapRecovery { return }
        let displays = WindowDisplayAttribution.overlappingDisplays(for: bounds, table: displayTable)
        seat.needsOverlapRecovery = displays.count > 1
        if displays.count > 1 {
            nextOverlapRevision &+= 1
            seat.displayOverlap = WindowDisplayOverlap(displays: displays, revision: nextOverlapRevision)
        } else {
            seat.displayOverlap = nil
        }
    }

    func updateBorderlessFullscreen(in seat: inout WindowEntry, frame: CGRect?,
                                            at time: ContinuousClock.Instant?) -> Bool {
        guard time.map(isInCurrentOverlapEpoch) ?? (overlapInvalidatedAt == nil),
              seat.acceptsDisplayEvidence(time) else { return false }
        if let prior = seat.borderlessFullscreenSampleAt, time.map({ $0 >= prior }) != true { return false }
        let fullscreenFrame = DisplayCoverage.display(for: frame, in: displayTable) == nil ? nil : frame
        let changed = fullscreenFrame != seat.borderlessFullscreenFrame
        seat.borderlessFullscreenSampleAt = time
        seat.borderlessFullscreenFrame = fullscreenFrame
        return changed
    }

    func beginObserving() {
        displayTable = screenTopology?.attributionTable ?? source.displayTableProvider()
    }

    func recordTopology(_ snapshot: ScreenTopologySnapshot?) { screenTopology = snapshot }

    func replaceTable(_ table: WindowDisplayAttribution.Table) {
        displayTable = table
        displayTopologyRevision &+= 1
        discardAllPending()
    }

    func invalidateOverlap(at time: ContinuousClock.Instant) { overlapInvalidatedAt = time }

    func discardPending(_ id: CGWindowID) { pendingCGDisplayKeys.removeValue(forKey: id) }

    func discardAllPending() { pendingCGDisplayKeys.removeAll() }

    func hasPendingEvidence(for id: CGWindowID, pid: pid_t) -> Bool {
        pendingCGDisplayKeys[id]?.pid == pid
    }

    func clearPendingCGDisplayKeys(pid: pid_t) {
        for id in registry.apps[pid]?.windowOrder ?? [] where pendingCGDisplayKeys[id]?.pid == pid {
            pendingCGDisplayKeys.removeValue(forKey: id)
        }
    }

    func refreshDisplayAttributionFromCG(_ cgSnapshot: AppTrackerCGWindowSnapshot, onScreenPoll: Bool = false) -> Bool {
        guard !displayTable.displays.isEmpty,
              cgSnapshot.capturedAt.map(isInCurrentOverlapEpoch) ?? (overlapInvalidatedAt == nil) else { return false }
        guard !cgSnapshot.captureFailed,
              !cgSnapshot.boundsByWindowID.isEmpty || cgSnapshot.allWindowIDs.isEmpty else {
            if let capturedAt = cgSnapshot.capturedAt {
                pendingCGDisplayKeys = pendingCGDisplayKeys.filter {
                    $0.value.capturedAt.map { $0 > capturedAt } == true
                }
            } else {
                pendingCGDisplayKeys.removeAll()
            }
            return false
        }
        var changed = false
        var pending = pendingCGDisplayKeys
        var moved: Set<CGWindowID> = []
        for pid in registry.appOrder {
            guard var app = registry.apps[pid], !app.isHidden else { continue }
            for cgID in app.windowOrder {
                guard var seat = app.windowsByID[cgID], !seat.isMinimized,
                      seat.acceptsDisplayEvidence(cgSnapshot.capturedAt) else { continue }
                let exactRoot = cgSnapshot.hasVisibleRoot(cgID, pid: pid)
                    && !cgSnapshot.belowNormalLayerWindowIDs.contains(cgID)
                let bounds = exactRoot ? cgSnapshot.boundsByWindowID[cgID] : nil
                if updateBorderlessFullscreen(in: &seat, frame: bounds, at: cgSnapshot.capturedAt) {
                    changed = true
                }
                app.windowsByID[cgID] = seat
                pending[cgID] = nil
                guard cgSnapshot.ownerPIDByWindowID[cgID] == pid,
                      let rect = cgSnapshot.boundsByWindowID[cgID],
                      let key = WindowDisplayAttribution.displayUUID(for: rect, table: displayTable) else { continue }
                if onScreenPoll, !exactRoot { continue }
                let sample = DisplaySample(bounds: rect, display: key, capturedAt: cgSnapshot.capturedAt,
                                                     isVisibleRoot: exactRoot)
                let frameChanged = rect != (seat.lastExactCGFrame?.bounds ?? seat.bounds)
                if key == seat.displayUUID {
                    if exactRoot || seat.confirmedCGDisplayBounds != nil {
                        changed = applyDisplaySample(sample, in: &app, id: cgID,
                            updatesConfirmedBounds: seat.confirmedCGDisplayBounds != nil) || changed
                        if onScreenPoll, frameChanged { moved.insert(cgID) }
                    }
                    continue
                }
                let evidence = CGDisplayEvidence(pid: pid, seatCreatedAt: seat.createdAt,
                                                 actionTargetID: seat.actionTarget?.id, key: key,
                                                 size: rect.size, capturedAt: cgSnapshot.capturedAt)
                guard let prior = pendingCGDisplayKeys[cgID], evidence.confirms(prior) else {
                    pending[cgID] = evidence
                    if onScreenPoll, seat.displayOverlap != nil {
                        app.windowsByID[cgID]?.displayOverlap = nil
                        app.windowsByID[cgID]?.displayEvidenceAt = sample.capturedAt
                        moved.insert(cgID)
                        changed = true
                    }
                    continue
                }
                changed = applyDisplaySample(sample, in: &app, id: cgID) || changed
                if onScreenPoll { moved.insert(cgID) }
            }
            registry.commitSeats(app)
        }
        pendingCGDisplayKeys = pending
        for id in moved { spaceInvalidations.send(id) }
        return changed
    }
}

@MainActor
final class InventoryTopology {
    private let attribution: InventoryDisplayEvidence
    private let overlap: InventoryOverlapRecovery
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(attribution: InventoryDisplayEvidence, overlap: InventoryOverlapRecovery,
         publication: InventoryPublication, registry: InventoryProcesses, source: InventorySources,
         work: AsyncWorkScope) {
        self.attribution = attribution
        self.overlap = overlap
        self.publication = publication
        self.registry = registry
        self.source = source
        self.work = work
    }

    private var screenParametersObserver: (any NSObjectProtocol)?

    func handleScreenParametersChanged() {
        guard attribution.screenTopology == nil else { return }
        updateDisplayTopology(source.displayTableProvider())
    }

    func updateDisplayTopology(_ snapshot: ScreenTopologySnapshot) {
        guard attribution.screenTopology != snapshot else { return }
        attribution.recordTopology(snapshot)
        applyDisplayTopology(snapshot.attributionTable)
    }

    func updateDisplayTopology(_ table: WindowDisplayAttribution.Table) {
        guard attribution.displayTable != table else { return }
        applyDisplayTopology(table)
    }

    private func applyDisplayTopology(_ table: WindowDisplayAttribution.Table) {
        let tableChanged = attribution.displayTable != table
        attribution.replaceTable(table)
        var changed = false
        if tableChanged {
            for pid in registry.appOrder {
                guard let app = registry.apps[pid], !app.isHidden else { continue }
                for cgID in app.windowOrder {
                    guard let seat = app.windowsByID[cgID], !seat.isMinimized else { continue }
                    let bounds = seat.confirmedCGDisplayBounds ?? seat.bounds
                    guard let key = WindowDisplayAttribution.displayUUID(for: bounds, table: attribution.displayTable),
                          key != seat.displayUUID else { continue }
                    registry.updateSeat(pid: pid, id: cgID) { $0.displayUUID = key }
                    changed = true
                }
            }
        }
        overlap.invalidateDisplayEvidence()
        if changed { publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs) }
    }

    func start() {
        let generation = work.generation
        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.handleScreenParametersChanged()
            }
        }
        attribution.beginObserving()
    }

    func stop() {
        attribution.recordTopology(nil)
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
    }
}
