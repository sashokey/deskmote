import AppKit
import Combine

@MainActor
final class SpaceLayoutRevisions {
    private(set) var spaceRevision: UInt64 = 0
    private(set) var minimumProjectionRevision: UInt64 = 0
    private(set) var layoutRevision: UInt64 = 0
    private(set) var verifiedHeightFallbackLayout: UInt64?
    private(set) var membershipRevision: UInt64 = 0
    private(set) var observedLayoutsRevision: UInt64 = 0
    private(set) var corroboratedSpaceRevision: UInt64?
    private(set) var invalidatedDisplays: Set<String> = []

    func retireSession() {
        spaceRevision &+= 1
        minimumProjectionRevision = spaceRevision
    }

    func invalidateMemberships() { membershipRevision &+= 1 }

    func noteInvalidatedDisplays(_ layouts: TaskbarSpaceStore.Layouts) {
        if invalidatedDisplays.isEmpty { invalidatedDisplays = Set(layouts.keys) }
    }

    func verifyHeightFallback(_ revision: UInt64) { verifiedHeightFallbackLayout = revision }

    func invalidateHeight() { verifiedHeightFallbackLayout = nil }

    func activeSpaceChanged(displays: Set<String>) {
        invalidatedDisplays = displays
        spaceRevision &+= 1
        topologyChanged()
    }

    func topologyChanged() {
        layoutRevision &+= 1
        invalidateMemberships()
    }

    func lostLayout(displays: Set<String>) {
        retireSession()
        invalidateMemberships()
        invalidatedDisplays = displays
    }

    func observe(_ layouts: TaskbarSpaceStore.Layouts, replacing prior: TaskbarSpaceStore.Layouts,
                 confirmedRevision: UInt64, corroborates: Bool) -> Set<String> {
        if corroborates { corroboratedSpaceRevision = spaceRevision }
        let changed = Set(prior.keys).union(layouts.keys).filter { prior[$0] != layouts[$0] }
        if !layouts.isEmpty && (!changed.isEmpty || corroborates) {
            verifiedHeightFallbackLayout = layoutRevision
        }
        if !changed.isEmpty {
            invalidateMemberships()
            if confirmedRevision != spaceRevision, confirmedRevision >= minimumProjectionRevision {
                invalidatedDisplays = changed
            }
        }
        return changed
    }

    func replaceObservedLayouts() { observedLayoutsRevision &+= 1 }
}

@MainActor
final class SpaceLayoutReads {
    typealias Layouts = TaskbarSpaceStore.Layouts
    weak var output: (any SpacePublication)?
    weak var transfers: SpaceTransferReads?
    weak var memberships: SpaceMembershipReads?
    private let work: AsyncWorkScope
    private let sourceReads: SpaceReadSources
    private let windows: SpaceWindowEvidence
    private let failures: SpaceReadFailures

    init(work: AsyncWorkScope, sourceReads: SpaceReadSources, windows: SpaceWindowEvidence,
         failures: SpaceReadFailures) {
        self.work = work
        self.sourceReads = sourceReads
        self.windows = windows
        self.failures = failures
    }

    enum LayoutTrigger: String {
        case start
        #if DESKMOTE_TEST
        case explicitRefresh = "explicit-refresh"
        #endif
        case activeSpace = "active-space-notification"
        case applicationActivated = "application-activated"
        case windowEvent = "window-event"
        case interfaceTopology = "display-topology"
        case windowInventory = "window-inventory"

        var corroboratesLayout: Bool {
            switch self {
            case .start, .activeSpace, .windowInventory: false
            case .applicationActivated, .windowEvent, .interfaceTopology: true
            #if DESKMOTE_TEST
            case .explicitRefresh: true
            #endif
            }
        }
    }

    private let layoutQueue = DispatchQueue(label: "io.github.sashokey.deskmote.space-layout", qos: .userInitiated)
    let revisions = SpaceLayoutRevisions()
    private(set) var layoutInFlight = false
    private(set) var isAwaitingTopologyLayout = false
    private(set) var attachedDisplays: Set<String>?
    private var nextLayoutSource: LayoutTrigger?
    private var screenTopology: ScreenTopologySnapshot?
    private(set) var isAwaitingPanelLayout = false

    var usesSeparateReader: Bool { sourceReads.readLayouts != nil }

    func stop() {
        isAwaitingPanelLayout = false
        revisions.invalidateHeight()
        layoutInFlight = false
        isAwaitingTopologyLayout = false
        nextLayoutSource = nil
    }

    func activeSpaceChanged() {
        guard let output else { return }
        isAwaitingPanelLayout = true
        windows.invalidateOverlapInputs()
        revisions.activeSpaceChanged(displays: Set(output.snapshot.layouts.keys))
        transfers?.invalidateTransfersForSpaceChange()
        output.announceSpaceChange()
        output.revokeHeightMemberships()
        output.publish(output.snapshot.updating(with: nil, requests: windows.requests, afterSpaceChange: true))
        requestLayout(source: .activeSpace)
    }

    func updateTopology(_ snapshot: ScreenTopologySnapshot) {
        guard let output else { return }
        guard screenTopology != snapshot else { return }
        screenTopology = snapshot
        isAwaitingTopologyLayout = usesSeparateReader
        windows.invalidateOverlapInputs()
        revisions.topologyChanged()
        transfers?.replaceReservedTransfers()
        output.revokeHeightMemberships()
        var updated = output.snapshot.clearingConfirmedTransfers()
        updated.revokeOverlapMemberships()
        output.publish(updated)
        let identifiers = Set(snapshot.identifiedDisplayUUIDs)
        attachedDisplays = snapshot.physicalDisplayCount > 0 &&
            identifiers.count == snapshot.physicalDisplayCount ? identifiers : nil
        requestLayout(source: .interfaceTopology)
    }

    func requestLayout(source: LayoutTrigger) {
        guard output?.isRunning == true else { return }
        guard let readLayouts = sourceReads.readLayouts else {
            memberships?.requestMembership(Set(windows.requests.map(\.identity)))
            return
        }
        if layoutInFlight {
            if nextLayoutSource?.corroboratesLayout != true || source.corroboratesLayout {
                nextLayoutSource = source
            }
            return
        }
        layoutInFlight = true
        let requestedRevision = revisions.layoutRevision
        let queue = layoutQueue
        work.launch(priority: .userInitiated) { [weak self] generation in
            let result = await AsyncWorkScope.performBlocking(on: queue) {
                readLayouts()
            }
            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation), self.output?.isRunning == true else { return }
                self.layoutInFlight = false
                if requestedRevision == self.revisions.layoutRevision, let result {
                    self.applyLayoutResult(result, source: source)
                }
                if let pending = self.nextLayoutSource {
                    self.nextLayoutSource = nil
                    self.requestLayout(source: pending)
                }
            }
        }
    }

    private func applyLayoutResult(_ result: Result<Layouts, SpaceReadFailure>, source: LayoutTrigger) {
        guard let output else { return }
        switch result {
        case let .failure(failure):
            revisions.invalidateHeight()
            if !output.activeLayouts.isEmpty {
                revisions.lostLayout(displays: Set(output.snapshot.layouts.keys))
                transfers?.invalidateTransfersForSpaceChange()
                output.announceSpaceChange()
                output.revokeHeightMemberships()
                output.publishLayouts([:])
            }
            failures.report(failure, source: source.rawValue, reportToUser: true)
        case let .success(layouts):
            let observedRevision = revisions.layoutRevision
            let confirmedTopology = isAwaitingTopologyLayout && !layouts.isEmpty
            if confirmedTopology { isAwaitingTopologyLayout = false }
            let changed = revisions.observe(layouts, replacing: output.activeLayouts,
                                              confirmedRevision: output.confirmedSpaceRevision,
                                              corroborates: source.corroboratesLayout)
            if !changed.isEmpty {
                acceptLayouts(layouts)
            } else if confirmedTopology {
                output.publishLayouts(layouts)
            }
            if !changed.isEmpty || output.confirmedSpaceRevision != revisions.spaceRevision {
                let relevant = windows.requests.filter { request in
                    if request.displayOverlap != nil { return true }
                    return request.displayUUID.map { changed.isEmpty || changed.contains($0) || changed.contains("Main") } ?? true
                }
                memberships?.requestMembership(Set(relevant.map(\.identity)))
            }
            transfers?.requestTransfers(output.snapshot.transfers(in: windows.requests, attachedDisplays: attachedDisplays))
            if memberships?.needsMembershipRead == true { memberships?.beginMembership() }
            confirmPanelLayout(for: observedRevision)
        }
    }

    func confirmPanelLayout(for revision: UInt64) {
        guard let output else { return }
        guard isAwaitingPanelLayout, revisions.layoutRevision == revision, !output.activeLayouts.isEmpty else { return }
        isAwaitingPanelLayout = false
        output.confirmPanels()
    }

    func acceptLayouts(_ layouts: Layouts) {
        guard let output else { return }
        let prior = output.activeLayouts
        guard prior != layouts else { return }
        var next = output.snapshot
        next.revokeOverlapMemberships()
        for request in windows.requests where SpaceWindowEvidence.effectiveLayout(for: request, in: prior)
            != SpaceWindowEvidence.effectiveLayout(for: request, in: layouts) {
            next.heightMembershipStamps[request.identity] = nil
        }
        output.publish(next)
        if !prior.isEmpty { revisions.replaceObservedLayouts() }
        output.publishLayouts(layouts)
        if !prior.isEmpty { transfers?.replaceReservedTransfers() }
        let returned = Set(layouts.compactMap { display, current in
            guard let previous = prior[display], previous.fullscreenSpaceIDs.contains(previous.currentSpaceID),
                  !current.fullscreenSpaceIDs.contains(current.currentSpaceID) else { return nil as String? }
            return display
        })
        if !returned.isEmpty { output.announceReturns(returned) }
    }
}
