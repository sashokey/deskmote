import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryOverlapRecovery {
    private let attribution: InventoryDisplayEvidence
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(attribution: InventoryDisplayEvidence, publication: InventoryPublication,
         registry: InventoryProcesses, source: InventorySources, work: AsyncWorkScope) {
        self.attribution = attribution
        self.publication = publication
        self.registry = registry
        self.source = source
        self.work = work
    }

    struct OverlapRecovery: Equatable, Sendable {
        let pid: pid_t
        let id: CGWindowID
        let target: WindowActionTarget
        let process: ProcessGeneration
        let invalidatedAt: ContinuousClock.Instant?
        let topologyRevision: UInt64
        let spaceRevision: UInt64
    }

    struct OverlapRecoveryWork {
        let active: OverlapRecovery
        var pending: OverlapRecovery? = nil
    }

    private nonisolated static let overlapRetryDelay: Duration = .milliseconds(100)

    private var overlapRecoveries: [UUID: OverlapRecoveryWork] = [:]

    private var spaceRevision: UInt64 = 0

    func reset() { overlapRecoveries.removeAll() }

    func activeSpaceChanged() {
        spaceRevision &+= 1
        invalidateDisplayEvidence()
    }

    func invalidateDisplayEvidence() {
        let invalidatedAt = ContinuousClock.now
        attribution.invalidateOverlap(at: invalidatedAt)
        var changed = false
        for pid in registry.appOrder {
            guard let app = registry.apps[pid] else { continue }
            for id in app.windowOrder {
                guard let seat = app.windowsByID[id],
                      seat.needsOverlapRecovery || seat.borderlessFullscreenFrame != nil else { continue }
                changed = changed || seat.displayOverlap != nil || seat.borderlessFullscreenFrame != nil
                registry.updateSeat(pid: pid, id: id) { $0.invalidateDisplayEvidence(at: invalidatedAt) }
                if seat.needsOverlapRecovery { scheduleOverlapCapture(pid: pid, id: id) }
            }
        }
        if changed { publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs) }
    }

    func scheduleOverlapCapture(pid: pid_t, id: CGWindowID) {
        guard let app = registry.apps[pid], !app.isHidden, let process = app.processGeneration,
              let seat = app.windowsByID[id], !seat.isMinimized, seat.needsOverlapRecovery, seat.displayOverlap == nil,
              let target = seat.actionTarget else { return }
        let request = OverlapRecovery(pid: pid, id: id, target: target, process: process, invalidatedAt: seat.displayEvidenceInvalidatedAt,
                                      topologyRevision: attribution.displayTopologyRevision, spaceRevision: spaceRevision)
        if let work = overlapRecoveries[target.id] {
            if work.active != request { overlapRecoveries[target.id]?.pending = request }
        } else {
            beginOverlapCapture(request)
        }
    }

    private func currentSeat(for request: OverlapRecovery) -> WindowEntry? {
        guard attribution.displayTopologyRevision == request.topologyRevision, spaceRevision == request.spaceRevision,
              let app = registry.apps[request.pid], !app.isHidden, app.processGeneration == request.process,
              let seat = app.windowsByID[request.id], !seat.isMinimized, seat.actionTarget == request.target,
              seat.displayEvidenceInvalidatedAt == request.invalidatedAt, seat.needsOverlapRecovery, seat.displayOverlap == nil,
              registry.destroyedWindows[request.pid]?[request.id] == nil else { return nil }
        return seat
    }

    private func beginOverlapCapture(_ request: OverlapRecovery) {
        guard work.isActive, currentSeat(for: request) != nil, let capture = source.captureOverlapSnapshot else { return }
        let table = attribution.displayTable
        overlapRecoveries[request.target.id] = OverlapRecoveryWork(active: request)
        work.launch { [weak self] generation in
            let sample = await Self.captureVisibleOverlap(
                shouldRead: { [weak self] in
                    await MainActor.run { [weak self] in
                        guard let self, self.work.isCurrent(generation) else { return false }
                        return self.currentSeat(for: request) != nil
                    }
                },
                read: {
                    DisplaySample.visibleRoot(for: request.id, pid: request.pid, table: table,
                                              snapshot: capture(request.id))
                }
            )
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                let pending = self.overlapRecoveries.removeValue(forKey: request.target.id)?.pending
                if let sample, let seat = self.currentSeat(for: request), sample.display == seat.displayUUID,
                   let app = self.registry.apps[request.pid],
                   self.registry.processGeneration(self.registry.processIdentity(pid: request.pid, bundleID: app.bundleIdentifier)) == request.process,
                   self.attribution.applyDisplaySample(sample, to: seat, pid: request.pid, id: request.id,
                                           updatesConfirmedBounds: seat.confirmedCGDisplayBounds != nil) {
                    self.publication.rebuildSnapshot(onScreenCGIDs: self.publication.lastOnScreenCGIDs)
                }
                if let pending { self.beginOverlapCapture(pending) }
            }
        }
    }

    private nonisolated static func captureVisibleOverlap(
        shouldRead: @Sendable () async -> Bool,
        read: @escaping @Sendable () -> DisplaySample?
    ) async -> DisplaySample? {
        for attempt in 0..<2 {
            if attempt == 1 {
                guard await waitForOverlapRetry() else { return nil }
            }
            guard await shouldRead() else { return nil }
            if let sample = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), operation: { read() }) ?? nil {
                return sample
            }
        }
        return nil
    }

    private nonisolated static func waitForOverlapRetry() async -> Bool {
        do {
            try await Task.sleep(for: overlapRetryDelay)
            return true
        } catch {
            return false
        }
    }
}
