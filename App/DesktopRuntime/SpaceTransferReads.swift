import AppKit
import Synchronization

final class TransferAdmission: Sendable {
    private enum State { case reserved, entered, withdrawn }
    private let state = Mutex(State.reserved)

    func enter() -> Bool { transition(to: .entered) }
    func withdraw() -> Bool { transition(to: .withdrawn) }
    var hasEntered: Bool { state.withLock { $0 == .entered } }

    private func transition(to next: State) -> Bool {
        state.withLock {
            guard $0 == .reserved else { return false }
            $0 = next
            return true
        }
    }
}

@MainActor
final class SpaceTransferReads {
    typealias Layouts = TaskbarSpaceStore.Layouts
    weak var output: (any SpacePublication)?
    private let work: AsyncWorkScope
    private let sourceReads: SpaceReadSources
    private let windows: SpaceWindowEvidence
    private let failures: SpaceReadFailures
    private let layout: SpaceLayoutReads

    init(work: AsyncWorkScope, sourceReads: SpaceReadSources, windows: SpaceWindowEvidence,
         failures: SpaceReadFailures, layout: SpaceLayoutReads) {
        self.work = work
        self.sourceReads = sourceReads
        self.windows = windows
        self.failures = failures
        self.layout = layout
    }

    private enum TransferAttempt: Sendable {
        case initial
        case followUp(after: ContinuousClock.Instant, priorMembership: Set<Int>?, priorOverlap: WindowDisplayOverlap?)
    }

    private struct TransferEntry: Sendable {
        let request: WindowSpaceRequest
        let admission = TransferAdmission()
    }

    private enum TransferPhase {
        case ready(TransferAttempt)
        case reading(batch: UInt64, admission: TransferAdmission, attempt: TransferAttempt)
        case exhausted
    }

    private struct TransferRead {
        let request: WindowSpaceRequest
        var phase: TransferPhase

        var batch: UInt64? {
            guard case let .reading(batch, _, _) = phase else { return nil }
            return batch
        }
    }

    private var transferRevision: UInt64 = 0
    private var transferReads: [UInt64: Task<Void, Never>] = [:]
    private var activeTransfers: [WindowSpaceIdentity: TransferRead] = [:]
    private var pendingTransferEvents: Set<WindowSpaceIdentity> = []

    func isTracking(_ request: WindowSpaceRequest) -> Bool {
        guard let transfer = activeTransfers[request.identity] else { return false }
        return request.matchesTransferIntent(of: transfer.request)
    }

    func refresh(_ transfers: [WindowSpaceRequest]) {
        var withdrawn: [UInt64] = []
        for request in transfers {
            let identity = request.identity
            if case let .reading(batch, admission, _) = activeTransfers[identity]?.phase {
                guard admission.withdraw() else {
                    pendingTransferEvents.insert(identity)
                    continue
                }
                withdrawn.append(batch)
            }
            activeTransfers[identity] = nil
        }
        cancelUnusedTransferBatches(withdrawn)
        requestTransfers(transfers)
    }

    func cancelTransfers() {
        for transfer in activeTransfers.values {
            if case let .reading(_, admission, _) = transfer.phase { _ = admission.withdraw() }
        }
        transferReads.values.forEach { $0.cancel() }
        transferReads.removeAll()
        activeTransfers.removeAll()
        pendingTransferEvents.removeAll()
    }

    func invalidateTransfersForSpaceChange() {
        var withdrawn: [UInt64] = []
        for (identity, transfer) in activeTransfers {
            switch transfer.phase {
            case .ready(.followUp):
                activeTransfers[identity]?.phase = .exhausted
            case let .reading(batch, admission, attempt) where admission.withdraw():
                switch attempt {
                case .initial: activeTransfers[identity]?.phase = .ready(.initial)
                case .followUp: activeTransfers[identity]?.phase = .exhausted
                }
                withdrawn.append(batch)
            default:
                break
            }
        }
        pendingTransferEvents.removeAll()
        cancelUnusedTransferBatches(withdrawn)
    }

    func discardTransfers(where invalid: (WindowSpaceRequest) -> Bool) {
        let obsolete = activeTransfers.filter { invalid($0.value.request) }
        guard !obsolete.isEmpty else { return }
        for (identity, transfer) in obsolete {
            if case let .reading(_, admission, _) = transfer.phase { _ = admission.withdraw() }
            activeTransfers.removeValue(forKey: identity)
            pendingTransferEvents.remove(identity)
        }
        cancelUnusedTransferBatches(obsolete.values.compactMap(\.batch))
    }

    private func cancelUnusedTransferBatches(_ candidates: [UInt64]) {
        let remaining = Set(activeTransfers.values.compactMap(\.batch))
        for batch in Set(candidates).subtracting(remaining) {
            transferReads.removeValue(forKey: batch)?.cancel()
        }
    }

    func replaceReservedTransfers() {
        var replaced: [UInt64] = []
        for (identity, transfer) in activeTransfers {
            guard case let .reading(batch, admission, attempt) = transfer.phase,
                  admission.withdraw() else { continue }
            activeTransfers[identity]?.phase = .ready(attempt)
            replaced.append(batch)
        }
        cancelUnusedTransferBatches(replaced)
    }

    func requestTransfers(_ candidates: [WindowSpaceRequest]) {
        guard let output else { return }
        guard !layout.isAwaitingTopologyLayout, output.confirmedSpaceRevision == layout.revisions.spaceRevision,
              sourceReads.readLayouts == nil || !output.activeLayouts.isEmpty else { return }
        var initial: [WindowSpaceRequest] = []
        for request in candidates {
            let identity = request.identity
            if activeTransfers[identity] == nil {
                activeTransfers[identity] = .init(request: request, phase: .ready(.initial))
            }
            guard case let .ready(attempt) = activeTransfers[identity]?.phase else { continue }
            switch attempt {
            case .initial:
                initial.append(request)
            case .followUp:
                if destinationLayout(for: request, in: output.activeLayouts) != nil {
                    beginTransferRead([request], attempt: attempt)
                }
            }
        }
        if !initial.isEmpty { beginTransferRead(initial, attempt: .initial) }
    }

    private func beginTransferRead(_ transfers: [WindowSpaceRequest], attempt: TransferAttempt) {
        guard let output else { return }
        transferRevision &+= 1
        let batch = transferRevision
        let entries = transfers.map { TransferEntry(request: $0) }
        for entry in entries {
            activeTransfers[entry.request.identity]?.phase = .reading(batch: batch, admission: entry.admission, attempt: attempt)
        }
        let windowRevision = windows.beginWindowRead(transfers, output: output)
        let layouts = output.activeLayouts
        let requestedLayout = layout.revisions.layoutRevision
        let requestedSpace = layout.revisions.spaceRevision
        let observedLayoutsRevision = layout.revisions.observedLayoutsRevision
        let readMemberships = sourceReads.readMemberships
        let readSnapshot = sourceReads.readSnapshot
        let cancellation = OperationCancellation()
        transferReads[batch] = work.launch(priority: .userInitiated) { [weak self] generation in
            if case let .followUp(start, _, _) = attempt {
                do { try await Task.sleep(until: start, clock: .continuous) }
                catch { return }
            }
            let sample = await AsyncWorkScope.performBlocking(cancellation: cancellation) { () -> SpaceMembershipSample? in
                let admitted = entries.filter { $0.admission.enter() }.map(\.request)
                guard !admitted.isEmpty else { return nil }
                return SpaceReadSources.sampleMemberships(admitted, layouts: layouts, cancellation: cancellation,
                                              readMemberships: readMemberships, readSnapshot: readSnapshot)
            } ?? nil
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation),
                      self.transferReads.removeValue(forKey: batch) != nil else { return }
                self.completeTransferRead(sample, entries: entries.filter { $0.admission.hasEntered }, batch: batch,
                    attempt: attempt, windowRevision: windowRevision, layoutRevision: requestedLayout,
                    spaceRevision: requestedSpace, observedLayoutsRevision: observedLayoutsRevision,
                    wasCancelled: cancellation.isCancelled)
            }
        }
    }

    private func completeTransferRead(_ sample: SpaceMembershipSample?, entries: [TransferEntry], batch: UInt64,
                                      attempt: TransferAttempt, windowRevision: UInt64, layoutRevision: UInt64,
                                      spaceRevision: UInt64, observedLayoutsRevision: UInt64, wasCancelled: Bool) {
        guard let output else { return }
        let completed = entries.map(\.request).filter { activeTransfers[$0.identity]?.batch == batch }
        guard !completed.isEmpty else { return }
        let observation = failures.acceptSample(sample, source: "display-transfer")
        let current = Dictionary(windows.requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let liveLayouts = output.activeLayouts.isEmpty ? observation?.layouts ?? [:] : output.activeLayouts
        let layoutIsCurrent = layoutRevision == layout.revisions.layoutRevision &&
            observedLayoutsRevision == layout.revisions.observedLayoutsRevision && observation?.layouts == liveLayouts
        let validSpace = spaceRevision == layout.revisions.spaceRevision && !wasCancelled
        var accepted: [WindowSpaceIdentity: Set<Int>] = [:]
        var corroborated: [WindowSpaceIdentity: Set<Int>] = [:]
        let nextAttempt = ContinuousClock.now + .milliseconds(100)
        for request in completed {
            let identity = request.identity
            activeTransfers[identity]?.phase = .exhausted
            if pendingTransferEvents.remove(identity) != nil {
                activeTransfers[identity] = nil
                continue
            }
            guard validSpace, windows.windowRevisions[identity] == windowRevision, let live = current[identity],
                  request.matchesTransferIntent(of: live) else { continue }
            let overlap = windows.hasCurrentOverlap(live) && request.displayOverlap == live.displayOverlap ? live.displayOverlap : nil
            let row = observation?.memberships[identity]
            if layoutIsCurrent, let row, let destination = destinationLayout(for: request, in: liveLayouts),
               !row.isDisjoint(with: destination.orderedSpaceIDs) {
                activeTransfers[identity] = nil
                accepted[identity] = row
            } else if permitsTransferRetry(sample, row: row) {
                switch attempt {
                case .initial:
                    activeTransfers[identity]?.phase = .ready(.followUp(after: nextAttempt, priorMembership: row,
                                                                       priorOverlap: overlap))
                case let .followUp(_, priorMembership, priorOverlap):
                    if layoutIsCurrent, let overlap, overlap == priorOverlap, let row, !row.isEmpty, row == priorMembership {
                        corroborated[identity] = row
                    }
                }
            }
        }
        let hasNewEvidence = !accepted.isEmpty || !corroborated.isEmpty
        if hasNewEvidence, sourceReads.readLayouts == nil { layout.acceptLayouts(liveLayouts) }
        var updated = output.snapshot
        if hasNewEvidence {
            let observed = WindowSpaceSnapshot(layouts: liveLayouts, memberships: accepted)
            updated = output.snapshot.updating(with: observed, requests: windows.requests,
                afterSpaceChange: sourceReads.readLayouts != nil && output.snapshot.layouts.isEmpty,
                attachedDisplays: layout.attachedDisplays, targetedTransferRead: true)
            let landed = completed.compactMap { current[$0.identity] }
            windows.recordHeightMemberships(observed, requested: landed.filter { accepted[$0.identity] != nil },
                                    windowRevision: windowRevision, layoutRevision: layoutRevision, spaceRevision: layout.revisions.spaceRevision, into: &updated)
            for request in landed where windows.hasCurrentOverlap(request) {
                updated.recordOverlapMembership(for: request, spaces: corroborated[request.identity],
                                                attachedDisplays: layout.attachedDisplays)
                if corroborated[request.identity] != nil, let attachedDisplays = layout.attachedDisplays,
                   updated.resolveAlternateTransfer(for: request, attachedDisplays: attachedDisplays) {
                    activeTransfers[request.identity] = nil
                }
            }
        }
        for request in completed {
            if case .exhausted = activeTransfers[request.identity]?.phase {
                updated.releaseUnconfirmedTransferPlacement(for: request.identity)
            }
        }
        output.publish(updated)
        requestTransfers(output.snapshot.transfers(in: windows.requests, attachedDisplays: layout.attachedDisplays))
    }

    private func permitsTransferRetry(_ sample: SpaceMembershipSample?, row: Set<Int>?) -> Bool {
        guard case let .success((observation, failures))? = sample, observation != nil,
              !failures.contains(where: \.isInterruption) else { return false }
        return row != nil || failures.allSatisfy { $0.reason == .nullResponse }
    }

    private func destinationLayout(for request: WindowSpaceRequest, in layouts: Layouts) -> SpaceLayoutSnapshot? {
        guard let display = request.displayUUID, display != "Main", layout.attachedDisplays?.contains(display) != false,
              let layout = layouts[display], layout.orderedSpaceIDs.contains(layout.currentSpaceID) else { return nil }
        return layout
    }
}
