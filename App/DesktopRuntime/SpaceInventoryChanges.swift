import AppKit
import Combine

@MainActor
final class SpaceInventoryChanges {
    weak var output: (any SpacePublication)?
    private let work: AsyncWorkScope
    private let windows: SpaceWindowEvidence
    private let layout: SpaceLayoutReads
    private let transfers: SpaceTransferReads
    private let memberships: SpaceMembershipReads

    init(work: AsyncWorkScope, windows: SpaceWindowEvidence, layout: SpaceLayoutReads,
         transfers: SpaceTransferReads, memberships: SpaceMembershipReads) {
        self.work = work
        self.windows = windows
        self.layout = layout
        self.transfers = transfers
        self.memberships = memberships
    }

    func updateWindows(from source: DockSnapshot) {
        guard let output else { return }
        let next = StripItem.openWindows(from: source).compactMap { item -> WindowSpaceRequest? in
            guard let identity = item.spaceIdentity else { return nil }
            return WindowSpaceRequest(identity: identity,
                isParked: item.status.isParked,
                isOnDesktop: item.isOnDesktop, displayUUID: item.displayUUID,
                displayOverlap: item.displayOverlap, isRecheckingDisplayOverlap: item.isRecheckingDisplayOverlap)
        }
        guard !windows.receivedInventory || next != windows.requests else { return }
        let previous = Dictionary(windows.requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let current = Dictionary(next.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        let changedRequests = next.filter { previous[$0.identity] != $0 }
        windows.retainCurrent(current)
        let revisedRequests = changedRequests.filter { !transfers.isTracking($0) }
        windows.revise(revisedRequests.map(\.identity))
        transfers.discardTransfers { previous in
            current[previous.identity]?.matchesTransferIntent(of: previous) != true
        }
        windows.accept(next)
        let priorSnapshot = output.snapshot
        let updated = priorSnapshot.updating(with: nil, requests: next,
                                             afterSpaceChange: output.confirmedSpaceRevision != layout.revisions.spaceRevision)
        output.publish(updated)
        let moving = updated.transfers(in: next, attachedDisplays: layout.attachedDisplays)
        transfers.requestTransfers(moving)
        let transferring = Set(moving.map(\.identity))
        let changed = changedRequests.filter { request in
            guard !transferring.contains(request.identity) else { return false }
            return request.displayOverlap != nil || priorSnapshot.retainsOverlapPlacement(for: request.identity)
                || previous[request.identity].map {
                $0.displayOverlap == nil || $0.displayUUID != request.displayUUID || $0.isParked != request.isParked
                    || $0.isOnDesktop != request.isOnDesktop
            } != false
        }
        if !layout.usesSeparateReader {
            if !changed.isEmpty || !memberships.needsMembershipRead && output.snapshot.layouts.isEmpty && moving.isEmpty {
                memberships.requestMembership(Set(next.lazy.map(\.identity).filter { !transferring.contains($0) }))
            } else {
                memberships.beginMembership()
            }
        } else {
            if output.activeLayouts.isEmpty && !layout.layoutInFlight || output.confirmedSpaceRevision != layout.revisions.spaceRevision {
                layout.requestLayout(source: .windowInventory)
            }
            if !changed.isEmpty { memberships.requestMembership(Set(changed.map(\.identity))) }
            memberships.beginMembership()
        }
    }

    func windowChanged(_ id: CGWindowID) {
        guard let output else { return }
        if output.confirmedSpaceRevision != layout.revisions.spaceRevision || output.activeLayouts.isEmpty { layout.requestLayout(source: .windowEvent) }
        let matching = windows.requests.filter { $0.identity.windowID == id }
        var next = output.snapshot
        for request in matching {
            next.heightMembershipStamps[request.identity] = nil
            if request.displayOverlap != nil { next.recordOverlapMembership(for: request, spaces: nil) }
        }
        windows.revise(matching.map(\.identity))
        let revision = windows.nextWindowRevision
        output.publish(next)
        refreshExactMemberships(matching, revision: revision)
    }

    private func refreshExactMemberships(_ matching: [WindowSpaceRequest], revision: UInt64) {
        guard let output else { return }
        let moving = output.snapshot.transfers(in: matching, attachedDisplays: layout.attachedDisplays)
        transfers.refresh(moving)
        let transferring = Set(moving.map(\.identity))
        let ordinary = Set(matching.lazy.map(\.identity).filter { !transferring.contains($0) })
        guard !ordinary.isEmpty else { return }
        let generation = work.generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.work.isCurrent(generation) else { return }
            let unchanged = ordinary.filter { self.windows.windowRevisions[$0] == revision }
            if !unchanged.isEmpty { self.memberships.requestMembership(unchanged) }
        }
    }
}
