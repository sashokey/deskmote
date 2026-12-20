import AppKit
import Combine

@MainActor
final class SpaceMembershipReads {
    weak var output: (any SpacePublication)?
    private let work: AsyncWorkScope
    private let sourceReads: SpaceReadSources
    private let windows: SpaceWindowEvidence
    private let failures: SpaceReadFailures
    private let layout: SpaceLayoutReads
    private let transfers: SpaceTransferReads

    init(work: AsyncWorkScope, sourceReads: SpaceReadSources, windows: SpaceWindowEvidence,
         failures: SpaceReadFailures, layout: SpaceLayoutReads, transfers: SpaceTransferReads) {
        self.work = work
        self.sourceReads = sourceReads
        self.windows = windows
        self.failures = failures
        self.layout = layout
        self.transfers = transfers
    }

    private let membershipQueue = DispatchQueue(label: "io.github.sashokey.deskmote.window-spaces", qos: .utility)
    private var membershipInFlight = false
    private var pendingMemberships: Set<WindowSpaceIdentity> = []
    private var pendingRetries: Set<WindowSpaceIdentity> = []
    private(set) var needsMembershipRead = false

    func stop() {
        membershipInFlight = false
        pendingMemberships.removeAll()
        pendingRetries.removeAll()
        needsMembershipRead = false
    }

    func requestMembership(_ identities: Set<WindowSpaceIdentity>) {
        guard output?.isRunning == true else { return }
        pendingRetries.subtract(identities)
        pendingMemberships.formUnion(identities)
        needsMembershipRead = true
        beginMembership()
    }

    private func retryMissingMemberships(_ sample: SpaceMembershipSample?, requested: [WindowSpaceRequest],
                                         windowRevision: UInt64, retries: Set<WindowSpaceIdentity>) {
        let failed: [WindowSpaceRequest]
        switch sample {
        case let .success((observation, failures)) where !failures.isEmpty && failures.allSatisfy({ $0.reason == .nullResponse }):
            failed = requested.filter { observation?.memberships[$0.identity] == nil }
        case let .failure(error) where error.reason == .deadlineExceeded || error.reason == .nullResponse:
            failed = requested
        default:
            return
        }
        let missing = failed.filter { !retries.contains($0.identity) }
        guard !missing.isEmpty else { return }
        let revision = layout.revisions.membershipRevision
        work.launch(after: 0.15) { [weak self] generation in
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.layout.revisions.membershipRevision == revision else { return }
                let current = self.windows.currentIdentities(missing, windowRevision: windowRevision)
                    .subtracting(self.pendingMemberships)
                guard !current.isEmpty else { return }
                self.pendingMemberships.formUnion(current)
                self.pendingRetries.formUnion(current)
                self.needsMembershipRead = true
                self.beginMembership()
            }
        }
    }

    func beginMembership() {
        guard let output, output.isRunning else { return }
        guard !layout.isAwaitingTopologyLayout, needsMembershipRead, !membershipInFlight, windows.receivedInventory,
              sourceReads.readLayouts == nil || !output.activeLayouts.isEmpty else { return }
        membershipInFlight = true
        needsMembershipRead = false
        let unresolved = Set(output.snapshot.transfers(in: windows.requests).map(\.identity))
        let requested = windows.requests.filter { pendingMemberships.contains($0.identity) && !unresolved.contains($0.identity) }
        let windowRevision = windows.beginWindowRead(requested, output: output)
        let expectedLayouts = output.activeLayouts
        let requestedRevision = layout.revisions.membershipRevision
        let requestedLayout = layout.revisions.layoutRevision
        let eventRevision = layout.revisions.spaceRevision
        let readMemberships = sourceReads.readMemberships
        let readSnapshot = sourceReads.readSnapshot
        let queue = membershipQueue
        let retries = pendingRetries
        pendingRetries.removeAll()
        pendingMemberships.removeAll()
        let cancellation = OperationCancellation()
        work.launch { [weak self] generation in
            let sampled = await AsyncWorkScope.performBlocking(on: queue, cancellation: cancellation) {
                SpaceReadSources.sampleMemberships(requested, layouts: expectedLayouts, cancellation: cancellation,
                                       readMemberships: readMemberships, readSnapshot: readSnapshot)
            }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.output?.isRunning == true else { return }
                self.membershipInFlight = false
                if self.layout.revisions.membershipRevision == requestedRevision {
                    let observation = self.failures.acceptSample(sampled, source: "window-membership")
                    self.applyMembership(observation, requested: requested, windowRevision: windowRevision,
                                         eventRevision: eventRevision, requestedLayout: requestedLayout)
                    self.retryMissingMemberships(sampled, requested: requested, windowRevision: windowRevision,
                                                 retries: retries)
                } else {
                    self.pendingMemberships.formUnion(requested.lazy.map(\.identity))
                    self.needsMembershipRead = true
                }
                self.beginMembership()
            }
        }
    }

    private func applyMembership(_ observation: WindowSpaceSnapshot?, requested: [WindowSpaceRequest], windowRevision: UInt64,
                                 eventRevision: UInt64, requestedLayout: UInt64) {
        guard let output else { return }
        guard let observation, !observation.layouts.isEmpty else { return }
        let changed = output.confirmedSpaceRevision != eventRevision
        let priorLayouts = output.snapshot.layouts
        if changed { layout.revisions.noteInvalidatedDisplays(observation.layouts) }
        let unchangedWithoutEvidence = changed && observation.layouts == priorLayouts &&
            output.confirmedSpaceRevision >= layout.revisions.minimumProjectionRevision && layout.revisions.corroboratedSpaceRevision != eventRevision
        let stillCurrent = windows.currentIdentities(requested, windowRevision: windowRevision).subtracting(pendingMemberships)
        let relevant = WindowSpaceSnapshot(layouts: observation.layouts,
            memberships: observation.memberships.filter { stillCurrent.contains($0.key) })
        if sourceReads.readLayouts == nil {
            if !unchangedWithoutEvidence, requestedLayout == layout.revisions.layoutRevision, eventRevision == layout.revisions.spaceRevision {
                layout.revisions.verifyHeightFallback(requestedLayout)
            }
            layout.acceptLayouts(observation.layouts)
        }
        var updated = output.snapshot.updating(with: relevant, requests: windows.requests,
            afterSpaceChange: changed || (sourceReads.readLayouts != nil && priorLayouts.isEmpty), attachedDisplays: layout.attachedDisplays)
        if requestedLayout == layout.revisions.layoutRevision && eventRevision == layout.revisions.spaceRevision {
            let current = requested.filter { stillCurrent.contains($0.identity) }
            windows.recordHeightMemberships(relevant, requested: current, windowRevision: windowRevision,
                                    layoutRevision: requestedLayout, spaceRevision: layout.revisions.spaceRevision, into: &updated)
            for request in current where windows.hasCurrentOverlap(request) {
                updated.recordOverlapMembership(for: request, spaces: relevant.memberships[request.identity],
                                                attachedDisplays: layout.attachedDisplays)
            }
        }
        output.publish(updated)
        if changed && !unchangedWithoutEvidence {
            output.confirmSpace(eventRevision)
            transfers.requestTransfers(output.snapshot.transfers(in: windows.requests, attachedDisplays: layout.attachedDisplays))
        }
        if sourceReads.readLayouts == nil, eventRevision == layout.revisions.spaceRevision { layout.confirmPanelLayout(for: requestedLayout) }
    }
}
