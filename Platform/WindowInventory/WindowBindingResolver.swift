import ApplicationServices
import Foundation

extension WindowEntry {
    func acceptsDisplayEvidence(_ time: ContinuousClock.Instant?) -> Bool {
        if let exact = lastExactCGFrame, time.map({ $0 >= exact.capturedAt }) != true { return false }
        if let evidence = displayEvidenceAt, time.map({ $0 >= evidence }) != true { return false }
        if let invalidatedAt = displayEvidenceInvalidatedAt, time.map({ $0 >= invalidatedAt }) != true { return false }
        return true
    }
}

extension AppTrackerCGWindowSnapshot {
    func hasVisibleRoot(_ id: CGWindowID, pid: pid_t) -> Bool {
        isNormalRoot(windowID: id, pid: pid) && ownerPIDByWindowID[id] == pid
            && onScreenWindowIDs.contains(id) && alphaByWindowID[id] != 0
    }
}

struct WindowObservationBatch {
    let eligible: [AXWindowSnapshot]
    let observations: [AXWindowSnapshot]
    let observedByID: [CGWindowID: AXWindowSnapshot]
    private let suppliedIDs: Set<CGWindowID>?
    private let hasRawWindows: Bool
    let startedAt: ContinuousClock.Instant?

    init(app: AppEntry, eligible: [AXWindowSnapshot], rawWindows: [AXWindowSnapshot]?,
         rawIDs: Set<CGWindowID>? = nil, startedAt: ContinuousClock.Instant? = nil) {
        self.eligible = eligible
        observations = (rawWindows ?? eligible).filter { $0.pid == app.pid }
        observedByID = InventoryWindowSelection.preferredByID(observations, matching: app.windowsByID)
        suppliedIDs = rawIDs
        hasRawWindows = rawWindows != nil
        self.startedAt = startedAt
    }

    func rawIDs(including held: some Sequence<CGWindowID>) -> Set<CGWindowID>? {
        hasRawWindows ? Set(observedByID.keys).union(held) : suppliedIDs
    }

    func isCurrent(for seat: WindowEntry, capture: AppTrackerCGWindowSnapshot) -> Bool {
        guard let exact = seat.lastExactCGFrame else { return true }
        return (startedAt ?? capture.capturedAt).map { $0 >= exact.capturedAt } == true
    }
}

struct WindowOwnership {
    let processIDs: Set<CGWindowID>
    let liveIDs: Set<CGWindowID>
    let retired: Set<CGWindowID>
    let subscriptionIDs: Set<CGWindowID>
    let destroyed: Set<CGWindowID>
    let excluded: Set<CGWindowID>
    let contested: Set<CGWindowID>
    let roots: Set<CGWindowID>
    let claims: Set<CGWindowID>

    init(app: AppEntry, batch: WindowObservationBatch, capture: AppTrackerCGWindowSnapshot,
         destroyed previous: [CGWindowID: AXUIElement?], heldByAnotherProcess: (CGWindowID) -> Bool) {
        let pid = app.pid
        processIDs = capture.windowIDsByPID[pid] ?? []
        func isCurrent(_ id: CGWindowID) -> Bool {
            app.windowsByID[id]?.acceptsDisplayEvidence(capture.capturedAt) ?? true
        }
        let foreign = capture.captureFailed ? [] : Set(capture.ownerPIDByWindowID.compactMap { id, owner in
            owner != pid && isCurrent(id) ? id : nil
        })
        liveIDs = capture.allWindowIDs.subtracting(foreign)
        let children = capture.captureFailed ? [] : Set(processIDs.filter {
            isCurrent($0) && capture.parentWindowIDs[$0].map { $0 != 0 } == true
        })
        let inaccessible = children.union(foreign)
        let eligible = Set(batch.eligible.compactMap(\.cgWindowID))
        contested = eligible.union(batch.observedByID.keys).filter {
            (capture.captureFailed || capture.ownerPIDByWindowID[$0] == nil) && heldByAnotherProcess($0)
        }
        let tracked = app.windowsByID.values.reduce(into: app.shadowTabCgIDs.union(app.windowOrder)) {
            $0.formUnion($1.priorTabWindowNumbers)
        }
        let replacements = Set(previous.compactMap { id, element -> CGWindowID? in
            guard eligible.contains(id), let element, let observed = batch.observedByID[id],
                  !CFEqual(element, observed.element) else { return nil }
            return id
        })
        retired = inaccessible.intersection(tracked).union(replacements)
        subscriptionIDs = liveIDs.union(eligible)
        destroyed = Set(previous.keys).subtracting(replacements).subtracting(foreign)
        excluded = inaccessible.union(destroyed)
        roots = processIDs.filter { capture.isNormalRoot(windowID: $0, pid: pid) && capture.alphaByWindowID[$0] != 0 }
        claims = capture.captureFailed ? [] : processIDs.filter { capture.ownerPIDByWindowID[$0] == pid }
    }
}

struct WindowBindings {
    let ordered: [AXWindowSnapshot]
    let byID: [CGWindowID: AXWindowSnapshot]
    let held: [CGWindowID: AXWindowSnapshot]
    let rawIDs: Set<CGWindowID>?
    let rebindings: [CGWindowID: CGWindowID]
    let pendingSources: Set<CGWindowID>
    let protectedIDs: Set<CGWindowID>
}

enum WindowBindingResolver {
    static func resolve(app: AppEntry, batch: WindowObservationBatch, capture: AppTrackerCGWindowSnapshot,
                        excluded: Set<CGWindowID> = [], contested: Set<CGWindowID> = [],
                        destroyed: Set<CGWindowID> = []) -> WindowBindings {
        var protected = Set<CGWindowID>()
        let candidates = batch.eligible.filter { window in
            guard window.pid == app.pid else { return false }
            guard let id = window.cgWindowID else { return true }
            guard !excluded.contains(id), !contested.contains(id) else { return false }
            if let seat = app.windowsByID[id], seat.actionTarget != nil, !seat.matchesAXElement(window.element),
               !batch.isCurrent(for: seat, capture: capture) {
                protected.insert(id)
                return false
            }
            return true
        }
        let seats = Dictionary(grouping: app.windowsByID.values.compactMap { seat in
            seat.actionTarget.map { (element: $0.element, id: seat.cgWindowID) }
        }, by: \.element).compactMapValues { $0.count == 1 ? $0.first?.id : nil }
        var preferred = InventoryWindowSelection.preferredByID(candidates, matching: app.windowsByID)
        let held = heldObservations(app: app, batch: batch, capture: capture, seats: seats, preferred: preferred,
                                    excluded: excluded.union(contested))
        let rawIDs = batch.rawIDs(including: held.keys)
        for id in held.keys { preferred.removeValue(forKey: id) }

        var rebindings: [CGWindowID: CGWindowID] = [:]
        var pending = Set<CGWindowID>()
        for (id, candidate) in preferred {
            guard app.windowsByID[id] == nil, let prior = seats[AXElementKey(e: candidate.element)],
                  rawIDs?.contains(prior) == false, let seat = app.windowsByID[prior],
                  !seat.priorTabWindowNumbers.contains(id), !destroyed.contains(prior),
                  uniquelyIdentifies(candidate, number: id, in: batch.observations) else { continue }
            guard seat.acceptsDisplayEvidence(capture.capturedAt), batch.isCurrent(for: seat, capture: capture) else {
                preferred.removeValue(forKey: id)
                protected.insert(prior)
                continue
            }
            let parked = !capture.captureFailed && !capture.allWindowIDs.contains(prior)
                && (candidate.isMinimized || app.isHidden)
            if (capture.onScreenWindowIDs.contains(id) || parked), !capture.onScreenWindowIDs.contains(prior),
               capture.ownerPIDByWindowID[id] == app.pid {
                rebindings[prior] = id
            } else {
                pending.insert(prior)
                preferred.removeValue(forKey: id)
            }
        }
        return WindowBindings(ordered: InventoryWindowSelection.inObservationOrder(candidates, preferredByID: preferred),
            byID: preferred, held: held, rawIDs: rawIDs, rebindings: rebindings, pendingSources: pending,
            protectedIDs: protected)
    }

    private static func uniquelyIdentifies(_ candidate: AXWindowSnapshot, number: CGWindowID,
                                           in observations: [AXWindowSnapshot]) -> Bool {
        observations.allSatisfy {
            CFEqual($0.element, candidate.element) == ($0.cgWindowID == number)
        }
    }

    private static func heldObservations(app: AppEntry, batch: WindowObservationBatch, capture: AppTrackerCGWindowSnapshot,
                                         seats: [AXElementKey: CGWindowID], preferred: [CGWindowID: AXWindowSnapshot],
                                         excluded: Set<CGWindowID>) -> [CGWindowID: AXWindowSnapshot] {
        var existing = batch.observedByID
        if batch.observations.contains(where: { $0.cgWindowID == nil }) {
            let numbered = Set(batch.observations.lazy.filter { $0.cgWindowID != nil }.map { AXElementKey(e: $0.element) })
            for observation in batch.observations where observation.cgWindowID == nil {
                let element = AXElementKey(e: observation.element)
                let isModalWindow = observation.isModal == true &&
                    (observation.subrole == kAXDialogSubrole as String || observation.subrole == kAXUnknownSubrole as String)
                guard !numbered.contains(element), let id = seats[element], batch.observedByID[id] == nil, !isModalWindow,
                      app.windowsByID[id]?.isMinimized == true || capture.hasVisibleRoot(id, pid: app.pid) else { continue }
                existing[id] = observation
            }
        }
        return existing.filter { id, observation in
            guard let seat = app.windowsByID[id], seat.matchesAXElement(observation.element),
                  observation.cgWindowID == nil || observation.isMinimizedRead == true,
                  observation.role == nil || observation.role == kAXWindowRole as String,
                  observation.isTopLevel != false, !excluded.contains(id),
                  !capture.belowNormalLayerWindowIDs.contains(id),
                  capture.parentWindowIDs[id].map({ $0 != 0 }) != true else { return false }
            return preferred[id].map { seat.matchesAXElement($0.element) } != true
        }
    }
}

private enum InventoryWindowSelection {
    static func preferredByID(
        _ observations: [AXWindowSnapshot], matching seats: [CGWindowID: WindowEntry]
    ) -> [CGWindowID: AXWindowSnapshot] {
        var preferred: [CGWindowID: AXWindowSnapshot] = [:]
        preferred.reserveCapacity(observations.count)
        for observation in observations {
            guard let id = observation.cgWindowID else { continue }
            if let previous = preferred[id] {
                guard let seat = seats[id],
                      !seat.matchesAXElement(previous.element),
                      seat.matchesAXElement(observation.element) else { continue }
            }
            preferred[id] = observation
        }
        return preferred
    }

    static func inObservationOrder(
        _ observations: [AXWindowSnapshot], preferredByID: [CGWindowID: AXWindowSnapshot]
    ) -> [AXWindowSnapshot] {
        var seen = Set<CGWindowID>()
        return observations.compactMap { observation in
            guard let id = observation.cgWindowID else { return observation }
            guard let preferred = preferredByID[id], seen.insert(id).inserted else { return nil }
            return preferred
        }
    }
}
