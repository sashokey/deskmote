import AppKit
import Combine

@MainActor
final class SpaceWindowEvidence {
    typealias Layouts = TaskbarSpaceStore.Layouts
    private(set) var requests: [WindowSpaceRequest] = []
    private(set) var nextWindowRevision: UInt64 = 0
    private(set) var windowRevisions: [WindowSpaceIdentity: UInt64] = [:]
    private(set) var receivedInventory = false
    private var invalidatedOverlapProofs: [WindowSpaceIdentity: WindowDisplayOverlap] = [:]

    func reset() {
        invalidatedOverlapProofs.removeAll()
        windowRevisions.removeAll()
        receivedInventory = false
    }

    func retainCurrent(_ current: [WindowSpaceIdentity: WindowSpaceRequest]) {
        if !invalidatedOverlapProofs.isEmpty {
            invalidatedOverlapProofs = invalidatedOverlapProofs.filter { current[$0.key]?.displayOverlap == $0.value }
        }
        windowRevisions = windowRevisions.filter { current[$0.key] != nil }
    }

    func accept(_ next: [WindowSpaceRequest]) {
        receivedInventory = true
        requests = next
    }

    func invalidateOverlapInputs() {
        for request in requests {
            if let proof = request.displayOverlap { invalidatedOverlapProofs[request.identity] = proof }
        }
    }

    func hasCurrentOverlap(_ request: WindowSpaceRequest) -> Bool {
        guard let proof = request.displayOverlap else { return false }
        return proof != invalidatedOverlapProofs[request.identity]
    }

    func revise(_ identities: [WindowSpaceIdentity]) {
        guard !identities.isEmpty else { return }
        nextWindowRevision &+= 1
        for identity in identities { windowRevisions[identity] = nextWindowRevision }
    }

    func beginWindowRead(_ requested: [WindowSpaceRequest], output: any SpacePublication) -> UInt64 {
        revise(requested.map(\.identity))
        var next = output.snapshot
        for request in requested { next.heightMembershipStamps[request.identity] = nil }
        output.publish(next)
        return nextWindowRevision
    }

    func currentIdentities(_ sampled: [WindowSpaceRequest], windowRevision: UInt64) -> Set<WindowSpaceIdentity> {
        let current = Dictionary(requests.map { ($0.identity, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(sampled.lazy.filter {
            current[$0.identity] == $0 && self.windowRevisions[$0.identity] == windowRevision
        }.map(\.identity))
    }

    func recordHeightMemberships(
        _ relevant: WindowSpaceSnapshot, requested: [WindowSpaceRequest], windowRevision: UInt64,
        layoutRevision: UInt64, spaceRevision: UInt64, into next: inout WindowSpaceSnapshot
    ) {
        for request in requested where windowRevisions[request.identity] == windowRevision {
            next.heightMembershipStamps[request.identity] = nil
            guard !request.isParked, request.isOnDesktop, let display = request.displayUUID,
                  let layout = Self.effectiveLayout(for: request, in: relevant.layouts),
                  let row = relevant.memberships[request.identity], !row.isEmpty else { continue }
            next.heightMembershipStamps[request.identity] = HeightMembershipStamp(displayUUID: display,
                spaceRevision: spaceRevision, layoutRevision: layoutRevision, windowRevision: windowRevision,
                spaceID: layout.currentSpaceID, isMember: row.contains(layout.currentSpaceID))
        }
    }

    static func effectiveLayout(for request: WindowSpaceRequest, in layouts: Layouts) -> SpaceLayoutSnapshot? {
        request.displayUUID.flatMap { layouts[$0] } ?? layouts["Main"]
    }
}

@MainActor
struct SpaceProjection {
    let layout: SpaceLayoutReads
    let windows: SpaceWindowEvidence
    let activeLayouts: TaskbarSpaceStore.Layouts
    let snapshot: WindowSpaceSnapshot
    let confirmedSpaceRevision: UInt64
    let isRunning: Bool

    func heightMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> HeightFallbackMembership {
        HeightFallbackMembership(confirmed: confirmedDesktopMembership(for: identity, on: displayUUID),
                                 revision: windows.windowRevisions[identity])
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> Bool? {
        confirmedDesktopMembership(for: identity, on: displayUUID, sample: snapshot,
                                   confirmedRevision: confirmedSpaceRevision)
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String,
                                    sample: WindowSpaceSnapshot, confirmedRevision: UInt64) -> Bool? {
        guard confirmedRevision == layout.revisions.spaceRevision, confirmedRevision >= layout.revisions.minimumProjectionRevision,
              let stamp = sample.heightMembershipStamps[identity], stamp.spaceRevision == layout.revisions.spaceRevision,
              stamp.layoutRevision == layout.revisions.layoutRevision, stamp.windowRevision == windows.windowRevisions[identity],
              let currentLayout = activeLayouts[displayUUID] ?? (activeLayouts.count == 1 ? activeLayouts["Main"] : nil),
              sample.permitsProjection(on: displayUUID) else { return nil }
        return sample.confirmedMembership(for: identity, on: displayUUID, active: currentLayout)
    }

    func canUseProjection(on displayUUID: String?, renderedSpaceRevision: UInt64,
                          includePendingTransfers: Bool = false) -> Bool {
        guard !layout.isAwaitingTopologyLayout, renderedSpaceRevision >= layout.revisions.minimumProjectionRevision,
              confirmedSpaceRevision >= layout.revisions.minimumProjectionRevision,
              snapshot.permitsProjection(on: displayUUID) else { return false }
        if layout.usesSeparateReader {
            guard !activeLayouts.isEmpty, !snapshot.layouts.isEmpty,
                  windows.requests.isEmpty || snapshot.hasProjectionMembership ||
                    (includePendingTransfers && snapshot.hasRetainedTransferPlacement) else { return false }
            if let displayUUID {
                guard let active = activeLayouts[displayUUID] ?? activeLayouts["Main"],
                      active == (snapshot.layouts[displayUUID] ?? snapshot.layouts["Main"]) else { return false }
            } else if activeLayouts != snapshot.layouts { return false }
        }
        if renderedSpaceRevision == layout.revisions.spaceRevision { return true }
        guard let displayUUID else { return layout.revisions.invalidatedDisplays.isEmpty }
        return !layout.revisions.invalidatedDisplays.contains(displayUUID) && !layout.revisions.invalidatedDisplays.contains("Main")
    }

    var heightFallbackLayoutEpoch: UInt64? {
        guard isRunning, layout.revisions.verifiedHeightFallbackLayout == layout.revisions.layoutRevision else { return nil }
        return layout.revisions.verifiedHeightFallbackLayout
    }

    func heightFallbackDesktop(on display: String) -> Int? {
        guard heightFallbackLayoutEpoch != nil, layout.attachedDisplays?.contains(display) != false,
              let currentLayout = activeLayouts[display] ?? (activeLayouts.count == 1 ? activeLayouts["Main"] : nil),
              currentLayout.orderedSpaceIDs.contains(currentLayout.currentSpaceID),
              !currentLayout.fullscreenSpaceIDs.contains(currentLayout.currentSpaceID) else { return nil }
        return currentLayout.currentSpaceID
    }
}
