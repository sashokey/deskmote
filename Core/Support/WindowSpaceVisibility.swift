import Foundation

struct SpaceLayoutSnapshot: Equatable, Sendable {
    let orderedSpaceIDs: [Int]
    let fullscreenSpaceIDs: Set<Int>
    let currentSpaceID: Int
    static let fullscreenSpaceType = 4
}

struct WindowSpaceIdentity: Hashable, Sendable {
    let actionIdentity: WindowActionIdentity
    let windowID: UInt32

    #if DESKMOTE_TEST
    var itemID: String { actionIdentity.groupID }
    #endif

    init?(_ actionIdentity: WindowActionIdentity) {
        guard let windowID = actionIdentity.cgWindowID else { return nil }
        self.actionIdentity = actionIdentity
        self.windowID = windowID
    }
}

struct WindowSpaceRequest: Equatable, Sendable {
    let identity: WindowSpaceIdentity
    let isParked: Bool
    let isOnDesktop: Bool
    let displayUUID: String?
    let displayOverlap: WindowDisplayOverlap?
    let isRecheckingDisplayOverlap: Bool

    init(identity: WindowSpaceIdentity, isParked: Bool, isOnDesktop: Bool, displayUUID: String? = nil,
         displayOverlap: WindowDisplayOverlap? = nil, isRecheckingDisplayOverlap: Bool = false) {
        self.identity = identity
        self.isParked = isParked
        self.isOnDesktop = isOnDesktop
        self.displayUUID = displayUUID
        self.displayOverlap = displayOverlap
        self.isRecheckingDisplayOverlap = isRecheckingDisplayOverlap
    }

    func matchesTransferIntent(of other: Self) -> Bool {
        identity == other.identity && displayUUID == other.displayUUID && isParked == other.isParked
            && isOnDesktop == other.isOnDesktop
    }
}

struct HeightMembershipStamp: Equatable, Sendable {
    let displayUUID: String
    let spaceRevision: UInt64
    let layoutRevision: UInt64
    let windowRevision: UInt64
    let spaceID: Int
    let isMember: Bool
}

private struct WindowNumberHistory: Equatable, Sendable {
    private var requestedIdentities: [UInt32: Set<WindowSpaceIdentity>] = [:]
    private var retiredWindowNumbers: [UInt32] = []

    mutating func track(_ identities: Set<WindowSpaceIdentity>, hasLayouts: Bool,
                        memberships: [WindowSpaceIdentity: Set<Int>], unconfirmedMemberships: Set<WindowSpaceIdentity>) {
        let previouslyRequested = !hasLayouts ? Set<WindowSpaceIdentity>() :
            Set(requestedIdentities.values.flatMap { $0 })
        let retired = Set(memberships.keys).union(unconfirmedMemberships).union(previouslyRequested).subtracting(identities)
        let added = Set(retired.map(\.windowID))
        retiredWindowNumbers.removeAll(where: added.contains)
        retiredWindowNumbers.append(contentsOf: added.sorted())
        retiredWindowNumbers = Array(retiredWindowNumbers.suffix(4096))
        requestedIdentities = Dictionary(grouping: identities, by: \.windowID).mapValues(Set.init)
    }

    mutating func confirm(_ identity: WindowSpaceIdentity) {
        retiredWindowNumbers.removeAll { $0 == identity.windowID }
    }

    func reuses(_ identity: WindowSpaceIdentity, hasEvidence: (WindowSpaceIdentity) -> Bool) -> Bool {
        retiredWindowNumbers.contains(identity.windowID) || (requestedIdentities[identity.windowID]?.contains { prior in
            prior != identity && hasEvidence(prior)
        } ?? false)
    }
}

private struct VisiblePlacement: Equatable, Sendable {
    let display: String
    let spaceID: Int
}

private struct SpaceDisplayTransfers: Equatable, Sendable {
    private struct DisplayTransfer: Equatable, Sendable {
        let source: String
        let destination: String
        var confirmed = false
        var retainedPlacement: VisiblePlacement?
    }

    private var displayTransfers: [WindowSpaceIdentity: DisplayTransfer] = [:]

    func isConfirmed(_ identity: WindowSpaceIdentity) -> Bool? { displayTransfers[identity]?.confirmed }

    func hasRetainedPlacement(where isCurrent: (VisiblePlacement) -> Bool) -> Bool {
        displayTransfers.values.contains { !$0.confirmed && $0.retainedPlacement.map(isCurrent) == true }
    }

    func placement(for identity: WindowSpaceIdentity) -> VisiblePlacement? {
        guard let transfer = displayTransfers[identity], !transfer.confirmed else { return nil }
        return transfer.retainedPlacement
    }

    mutating func releasePlacements() {
        for identity in displayTransfers.keys { displayTransfers[identity]?.retainedPlacement = nil }
    }

    mutating func releaseUnconfirmedTransferPlacement(for identity: WindowSpaceIdentity) {
        guard displayTransfers[identity]?.confirmed == false else { return }
        displayTransfers[identity]?.retainedPlacement = nil
    }

    func pending(in requests: [WindowSpaceRequest], attachedDisplays: Set<String>? = nil) -> [WindowSpaceRequest] {
        requests.filter { request in
            guard !request.isParked, let transfer = displayTransfers[request.identity], !transfer.confirmed else { return false }
            return request.displayUUID == transfer.destination && attachedDisplays?.contains(transfer.destination) != false
        }
    }

    mutating func clearConfirmed() {
        displayTransfers = displayTransfers.filter { !$0.value.confirmed }
    }

    mutating func remove(_ identity: WindowSpaceIdentity) {
        displayTransfers.removeValue(forKey: identity)
    }

    mutating func retain(for requests: [WindowSpaceRequest], canRetainConfirmedTransfer: Bool) {
        let priorTransfers = displayTransfers
        displayTransfers = Dictionary(requests.compactMap { request in
            guard var transfer = priorTransfers[request.identity],
                  transfer.destination == request.displayUUID else { return nil }
            if request.isParked || !request.isOnDesktop || !canRetainConfirmedTransfer {
                transfer.retainedPlacement = nil
            }
            return (request.identity, transfer)
        }, uniquingKeysWith: { first, _ in first })
    }

    mutating func begin(_ identity: WindowSpaceIdentity, from source: String, to destination: String,
                        retaining placement: VisiblePlacement?) {
        displayTransfers[identity] = DisplayTransfer(source: source, destination: destination, retainedPlacement: placement)
    }

    mutating func accepts(_ identity: WindowSpaceIdentity, spaces: Set<Int>?, attachedDisplays: Set<String>?,
                          targetedTransferRead: Bool, layouts: [String: SpaceLayoutSnapshot]) -> Bool {
        if let transfer = displayTransfers[identity] {
            let reachesDestination = spaces.map { membership in
                (layouts[transfer.destination] ?? layouts["Main"]).map { !membership.isDisjoint(with: $0.orderedSpaceIDs) } == true
            } == true && attachedDisplays?.contains(transfer.destination) != false
            if reachesDestination {
                if targetedTransferRead {
                    displayTransfers[identity]?.confirmed = true
                } else {
                    displayTransfers.removeValue(forKey: identity)
                }
            } else {
                guard transfer.confirmed else { return false }
                if let spaces, !spaces.isEmpty, let source = layouts[transfer.source] ?? layouts["Main"],
                   spaces.isSubset(of: source.orderedSpaceIDs) { return false }
            }
        }
        return true
    }
}

private struct SpaceOverlapPlacements: Equatable, Sendable {
    private struct OverlapMembership: Equatable, Sendable {
        let proof: WindowDisplayOverlap
        let spaces: Set<Int>
    }

    private var overlapMemberships: [WindowSpaceIdentity: OverlapMembership] = [:]
    private var retainedOverlapPlacements: [WindowSpaceIdentity: VisiblePlacement] = [:]
    private var retainedEarlyMembershipPlacements: [WindowSpaceIdentity: VisiblePlacement] = [:]

    var hasMembership: Bool { !overlapMemberships.isEmpty }
    func early(_ identity: WindowSpaceIdentity) -> VisiblePlacement? { retainedEarlyMembershipPlacements[identity] }

    func placement(for identity: WindowSpaceIdentity) -> VisiblePlacement? {
        return retainedOverlapPlacements[identity] ?? retainedEarlyMembershipPlacements[identity]
    }

    func hasPlacement(where isCurrent: (VisiblePlacement) -> Bool) -> Bool {
        retainedOverlapPlacements.values.contains(where: isCurrent)
            || retainedEarlyMembershipPlacements.values.contains(where: isCurrent)
    }

    func retainsOverlapPlacement(for identity: WindowSpaceIdentity) -> Bool {
        retainedOverlapPlacements[identity] != nil
    }

    mutating func forget(_ identity: WindowSpaceIdentity) {
        retainedOverlapPlacements[identity] = nil
        retainedEarlyMembershipPlacements[identity] = nil
    }

    mutating func retain(for requests: [WindowSpaceRequest], identities: Set<WindowSpaceIdentity>) {
        if !overlapMemberships.isEmpty {
            overlapMemberships = overlapMemberships.filter { identity, observation in
                requests.contains { $0.identity == identity && !$0.isParked && $0.displayOverlap == observation.proof }
            }
        }
        retainedOverlapPlacements = retainedOverlapPlacements.filter { identities.contains($0.key) }
        retainedEarlyMembershipPlacements = retainedEarlyMembershipPlacements.filter { identities.contains($0.key) }
    }

    mutating func revoke() {
        overlapMemberships.removeAll()
        retainedOverlapPlacements.removeAll()
        retainedEarlyMembershipPlacements.removeAll()
    }

    func alternateDisplay(for identity: WindowSpaceIdentity?, owner: String?,
                          overlap: WindowDisplayOverlap, attachedDisplays: Set<String>,
                          layouts: [String: SpaceLayoutSnapshot], confirmed: Bool) -> String? {
        guard let identity, let owner, overlap.displays.contains(owner),
              overlap.displays.isSubset(of: attachedDisplays), attachedDisplays.contains(owner),
              !confirmed,
              let observation = overlapMemberships[identity], observation.proof == overlap,
              observation.spaces.count == 1 else { return nil }
        var memberDisplay: String?
        for display in attachedDisplays {
            guard display != "Main", let layout = layouts[display],
                  layout.orderedSpaceIDs.contains(layout.currentSpaceID) else { return nil }
            guard !observation.spaces.isDisjoint(with: layout.orderedSpaceIDs) else { continue }
            guard memberDisplay == nil, display != owner, overlap.displays.contains(display),
                  observation.spaces.contains(layout.currentSpaceID),
                  !layout.fullscreenSpaceIDs.contains(layout.currentSpaceID) else { return nil }
            memberDisplay = display
        }
        return memberDisplay
    }

    mutating func recordOverlapMembership(for request: WindowSpaceRequest, spaces: Set<Int>?,
                                          attachedDisplays: Set<String>?, layouts: [String: SpaceLayoutSnapshot],
                                          confirmed: Bool) {
        guard !request.isParked, let proof = request.displayOverlap,
              let spaces, !spaces.isEmpty else {
            overlapMemberships[request.identity] = nil
            return
        }
        overlapMemberships[request.identity] = OverlapMembership(proof: proof, spaces: spaces)
        if request.isOnDesktop, let attachedDisplays,
           let display = alternateDisplay(for: request.identity, owner: request.displayUUID,
                                          overlap: proof, attachedDisplays: attachedDisplays,
                                          layouts: layouts, confirmed: confirmed),
           let layout = layouts[display] ?? layouts["Main"] {
            retainedOverlapPlacements[request.identity] = VisiblePlacement(display: display, spaceID: layout.currentSpaceID)
            retainedEarlyMembershipPlacements[request.identity] = nil
        }
    }

    mutating func reconcile(_ request: WindowSpaceRequest, spaces: Set<Int>?, layouts: [String: SpaceLayoutSnapshot],
                            canRetain: Bool, placement: (Set<Int>) -> VisiblePlacement?) {
        let identity = request.identity
        if let placement = retainedOverlapPlacements[identity] {
            let geometryPermitsPlacement = request.isRecheckingDisplayOverlap
                || request.displayOverlap?.displays.contains(placement.display) == true
            if request.isParked || !request.isOnDesktop || request.displayUUID == nil || !geometryPermitsPlacement {
                retainedOverlapPlacements[identity] = nil
            } else if let spaces {
                let layout = request.displayUUID.flatMap { layouts[$0] ?? layouts["Main"] }
                let confirmsOwner = layout.map {
                    !spaces.isDisjoint(with: $0.orderedSpaceIDs)
                } == true
                if confirmsOwner || !spaces.contains(placement.spaceID) {
                    retainedOverlapPlacements[identity] = nil
                }
            }
        }
        if request.isParked || !request.isOnDesktop || request.displayUUID == nil {
            retainedEarlyMembershipPlacements[identity] = nil
        } else if let spaces, canRetain {
            retainedEarlyMembershipPlacements[identity] = placement(spaces)
        }
    }
}

struct WindowSpaceSnapshot: Equatable, Sendable {
    var layouts: [String: SpaceLayoutSnapshot]
    var memberships: [WindowSpaceIdentity: Set<Int>]
    var heightMembershipStamps: [WindowSpaceIdentity: HeightMembershipStamp] = [:]
    private var numbers = WindowNumberHistory()
    private var transfers = SpaceDisplayTransfers()
    private var overlaps = SpaceOverlapPlacements()
    private var requiresFreshMembership = false
    private var unconfirmedMemberships: Set<WindowSpaceIdentity> = []
    private var externalDisplayUUIDs: [WindowSpaceIdentity: String] = [:]

    init(layouts: [String: SpaceLayoutSnapshot] = [:], memberships: [WindowSpaceIdentity: Set<Int>] = [:]) {
        self.layouts = layouts
        self.memberships = memberships
    }

    func confirmedMembership(for identity: WindowSpaceIdentity, on displayUUID: String,
                             active: SpaceLayoutSnapshot) -> Bool? {
        guard let stamp = heightMembershipStamps[identity], stamp.displayUUID == displayUUID,
              transfers.isConfirmed(identity) != false,
              (layouts[displayUUID] ?? (layouts.count == 1 ? layouts["Main"] : nil)) == active,
              stamp.spaceID == active.currentSpaceID else { return nil }
        return active.orderedSpaceIDs.contains(active.currentSpaceID)
            && !active.fullscreenSpaceIDs.contains(active.currentSpaceID)
            && stamp.isMember
    }

    var hasProjectionMembership: Bool { !memberships.isEmpty || overlaps.hasMembership }

    var hasRetainedTransferPlacement: Bool {
        overlaps.hasPlacement(where: isCurrent) || transfers.hasRetainedPlacement(where: isCurrent)
    }

    func retainsOverlapPlacement(for identity: WindowSpaceIdentity) -> Bool {
        overlaps.retainsOverlapPlacement(for: identity)
    }

    mutating func releaseUnconfirmedTransferPlacement(for identity: WindowSpaceIdentity) {
        transfers.releaseUnconfirmedTransferPlacement(for: identity)
    }

    func permitsProjection(on displayUUID: String?) -> Bool {
        guard let displayUUID, !layouts.isEmpty else { return true }
        return layouts[displayUUID] != nil || layouts["Main"] != nil
    }

    func matchesExternalDisplay(_ identity: WindowSpaceIdentity?, displayUUID: String?) -> Bool {
        guard let identity, let displayUUID, let previous = externalDisplayUUIDs[identity] else { return true }
        return previous == displayUUID
    }

    func retainedDisplayDuringTransfer(_ identity: WindowSpaceIdentity?, observedDisplay: String?,
                                       attachedDisplays: Set<String>) -> String? {
        guard let identity, let observedDisplay, attachedDisplays.contains(observedDisplay),
              let previousDisplay = externalDisplayUUIDs[identity] else { return nil }
        let placement = retainedPlacement(for: identity) ??
            (previousDisplay == observedDisplay ? nil : confirmedPlacement(for: identity, on: previousDisplay))
        guard let placement, attachedDisplays.contains(placement.display), isCurrent(placement) else { return nil }
        return placement.display
    }

    func transfers(in requests: [WindowSpaceRequest], attachedDisplays: Set<String>? = nil) -> [WindowSpaceRequest] {
        transfers.pending(in: requests, attachedDisplays: attachedDisplays)
    }

    func clearingConfirmedTransfers() -> Self {
        var next = self
        next.transfers.clearConfirmed()
        return next
    }

    func shows(_ identity: WindowSpaceIdentity?, on displayUUID: String?) -> Bool {
        guard permitsProjection(on: displayUUID) else { return false }
        guard let identity else { return true }
        guard let spaces = memberships[identity] else {
            return !unconfirmedMemberships.contains(identity) && !reusesWindowNumber(identity)
        }
        if let displayUUID, let layout = layouts[displayUUID] ?? layouts["Main"] {
            return spaces.contains(layout.currentSpaceID)
        }
        if displayUUID == nil, let main = layouts["Main"] {
            return spaces.contains(main.currentSpaceID)
        }
        guard displayUUID == nil, !layouts.isEmpty else { return true }
        return !spaces.isDisjoint(with: layouts.values.map(\.currentSpaceID))
    }

    func alternateDisplay(for identity: WindowSpaceIdentity?, owner: String?,
                          overlap: WindowDisplayOverlap, attachedDisplays: Set<String>) -> String? {
        guard let identity else { return nil }
        return overlaps.alternateDisplay(for: identity, owner: owner, overlap: overlap, attachedDisplays: attachedDisplays,
                                         layouts: layouts, confirmed: transfers.isConfirmed(identity) == true)
    }

    mutating func recordOverlapMembership(for request: WindowSpaceRequest, spaces: Set<Int>?,
                                          attachedDisplays: Set<String>? = nil) {
        overlaps.recordOverlapMembership(for: request, spaces: spaces, attachedDisplays: attachedDisplays,
                                         layouts: layouts, confirmed: transfers.isConfirmed(request.identity) == true)
    }

    mutating func resolveAlternateTransfer(for request: WindowSpaceRequest, attachedDisplays: Set<String>) -> Bool {
        guard transfers.isConfirmed(request.identity) == false, let overlap = request.displayOverlap,
              alternateDisplay(for: request.identity, owner: request.displayUUID, overlap: overlap,
                               attachedDisplays: attachedDisplays) != nil else { return false }
        transfers.remove(request.identity)
        return true
    }

    mutating func revokeOverlapMemberships() {
        overlaps.revoke()
        transfers.releasePlacements()
    }

    func uniqueDisplay(for identity: WindowSpaceIdentity?, among displays: Set<String>) -> String? {
        guard let identity, let spaces = memberships[identity], !spaces.isEmpty else { return nil }
        let matches = displays.filter { display in
            guard let layout = layouts[display] else { return false }
            return !spaces.isDisjoint(with: layout.orderedSpaceIDs)
        }
        return matches.count == 1 ? matches.first : nil
    }

    func updating(with observation: WindowSpaceSnapshot?, requests: [WindowSpaceRequest],
                  afterSpaceChange: Bool = false, attachedDisplays: Set<String>? = nil,
                  targetedTransferRead: Bool = false) -> Self {
        let identities = Set(requests.map(\.identity))
        let observation = observation.flatMap { $0.layouts.isEmpty ? nil : $0 }
        let canRetainConfirmedTransfer = !afterSpaceChange && (observation.map { $0.layouts == layouts } ?? true)
        var next = canRetainConfirmedTransfer ? self : clearingConfirmedTransfers()
        if !canRetainConfirmedTransfer { next.revokeOverlapMemberships() }
        next.overlaps.retain(for: requests, identities: identities)
        next.numbers.track(identities, hasLayouts: !layouts.isEmpty, memberships: memberships,
                           unconfirmedMemberships: unconfirmedMemberships)
        next.memberships = memberships.filter { identities.contains($0.key) }
        next.heightMembershipStamps = next.heightMembershipStamps.filter { identities.contains($0.key) }
        next.unconfirmedMemberships.formIntersection(identities)
        next.unconfirmedMemberships.formUnion(identities.filter(reusesWindowNumber))
        next.externalDisplayUUIDs = Dictionary(requests.compactMap { request in
            guard !request.isParked, let displayUUID = request.displayUUID else { return nil }
            return (request.identity, displayUUID)
        }, uniquingKeysWith: { first, _ in first })
        next.transfers.retain(for: requests, canRetainConfirmedTransfer: canRetainConfirmedTransfer)
        for request in requests where !request.isParked {
            let identity = request.identity
            guard let destination = request.displayUUID else { continue }
            if let source = externalDisplayUUIDs[identity], source != destination {
                let placement = request.isOnDesktop && canRetainConfirmedTransfer
                    ? retainedPlacement(for: identity) ?? confirmedPlacement(for: identity, on: source) : nil
                next.transfers.begin(identity, from: source, to: destination, retaining: placement)
                next.overlaps.forget(identity)
                next.memberships.removeValue(forKey: identity)
                next.unconfirmedMemberships.insert(identity)
            }
        }
        if let observation { next.layouts = observation.layouts }
        if afterSpaceChange, observation != nil { next.requiresFreshMembership = true }
        for request in requests {
            let identity = request.identity
            let spaces = observation?.memberships[identity]
            let canRetain = canRetainConfirmedTransfer && next.transfers.isConfirmed(identity) == nil
            next.overlaps.reconcile(request, spaces: spaces, layouts: next.layouts, canRetain: canRetain) { shown in
                placementBeforeDisplayAttribution(request, shownSpaces: shown, attachedDisplays: attachedDisplays)
            }
            guard next.transfers.accepts(identity, spaces: spaces, attachedDisplays: attachedDisplays,
                                        targetedTransferRead: targetedTransferRead, layouts: next.layouts) else { continue }
            if (request.isParked || next.requiresFreshMembership),
               !next.layouts.isEmpty, next.memberships[identity]?.isEmpty != false {
                next.unconfirmedMemberships.insert(identity)
            }
            guard let observation else { continue }
            let displayChanged = layoutChanged(on: request.displayUUID, to: observation.layouts)
            let unresolvedSpaceChange = afterSpaceChange &&
                (observation.layouts == layouts || layout(on: request.displayUUID) == nil ||
                    next.layout(on: request.displayUUID) == nil)
            if let spaces, !request.isParked || !spaces.isEmpty {
                next.memberships[identity] = spaces
                next.unconfirmedMemberships.remove(identity)
                next.numbers.confirm(identity)
            } else if (!request.isParked || next.memberships[identity]?.isEmpty != false),
                      displayChanged || unresolvedSpaceChange {
                next.memberships.removeValue(forKey: identity)
                next.unconfirmedMemberships.insert(identity)
            }
        }
        return next
    }

    private func retainedPlacement(for identity: WindowSpaceIdentity) -> VisiblePlacement? {
        transfers.placement(for: identity) ?? overlaps.placement(for: identity)
    }

    private func placementBeforeDisplayAttribution(_ request: WindowSpaceRequest, shownSpaces: Set<Int>,
                                                   attachedDisplays: Set<String>?) -> VisiblePlacement? {
        guard let display = request.displayUUID, externalDisplayUUIDs[request.identity] == display,
              let attachedDisplays, attachedDisplays.contains(display), let sourceLayout = layouts[display],
              shownSpaces.isDisjoint(with: sourceLayout.orderedSpaceIDs),
              let prior = overlaps.early(request.identity)
                ?? confirmedPlacement(for: request.identity, on: display),
              attachedDisplays.contains(where: { destination in
                  guard destination != display, let layout = layouts[destination] else { return false }
                  return shownSpaces.contains(layout.currentSpaceID)
                      && !layout.fullscreenSpaceIDs.contains(layout.currentSpaceID)
              }) else { return nil }
        return prior
    }

    private func confirmedPlacement(for identity: WindowSpaceIdentity, on display: String) -> VisiblePlacement? {
        guard let layout = layout(on: display), memberships[identity]?.contains(layout.currentSpaceID) == true,
              !layout.fullscreenSpaceIDs.contains(layout.currentSpaceID) else { return nil }
        return VisiblePlacement(display: display, spaceID: layout.currentSpaceID)
    }

    private func isCurrent(_ placement: VisiblePlacement) -> Bool {
        guard let layout = layout(on: placement.display) else { return false }
        return layout.currentSpaceID == placement.spaceID && !layout.fullscreenSpaceIDs.contains(placement.spaceID)
    }

    private func reusesWindowNumber(_ identity: WindowSpaceIdentity) -> Bool {
        numbers.reuses(identity) { prior in
            !layouts.isEmpty || memberships[prior] != nil || unconfirmedMemberships.contains(prior)
        }
    }

    private func layout(on displayUUID: String?) -> SpaceLayoutSnapshot? {
        if let displayUUID { return layouts[displayUUID] ?? layouts["Main"] }
        if let main = layouts["Main"] { return main }
        guard layouts.count == 1 else { return nil }
        return layouts.values.first
    }

    private func layoutChanged(on displayUUID: String?, to next: [String: SpaceLayoutSnapshot]) -> Bool {
        guard !layouts.isEmpty else { return false }
        guard let displayUUID else { return layouts != next }
        return (layouts[displayUUID] ?? layouts["Main"]) != (next[displayUUID] ?? next["Main"])
    }
}
