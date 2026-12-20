import ApplicationServices
import Foundation

struct WindowSeatContext {
    let capture: AppTrackerCGWindowSnapshot
    let liveIDs: Set<CGWindowID>
    let destroyedIDs: Set<CGWindowID>
    let displayTable: WindowDisplayAttribution.Table
    let observedAt: Date
    let uptime: TimeInterval
    var probesEnabled = true
    var evidence: [CGWindowID: AbsentSeatProbeEvidence] = [:]
    var handles: [CGWindowID: (element: AXUIElement, instanceID: UInt64)] = [:]
}

final class WindowSeatTokens {
    private(set) var serial: Int

    init(serial: Int = 0) { self.serial = serial }

    func allocate(for pid: pid_t) -> String {
        serial += 1
        return "tabgrp-\(pid)-s\(serial)"
    }
}

final class WindowSeatPlan {
    private static let phantomReapGrace: TimeInterval = 10
    private var app: AppEntry
    private let batch: WindowObservationBatch
    private let bindings: WindowBindings
    private let context: WindowSeatContext
    private let reboundIDs: Set<CGWindowID>
    private var pid: pid_t { app.pid }
    private var cgSnapshot: AppTrackerCGWindowSnapshot { context.capture }
    private var onScreenCGIDs: Set<CGWindowID> { cgSnapshot.onScreenWindowIDs }
    private var cgIDs: Set<CGWindowID> { context.liveIDs }
    private var rawAXCgIDs: Set<CGWindowID>? { bindings.rawIDs }
    private var displayTable: WindowDisplayAttribution.Table { context.displayTable }
    private var displayReadStartedAt: ContinuousClock.Instant? { batch.startedAt }

    private var usedEligible = Set<CGWindowID>()
    private var healedSeats: [CGWindowID] = []
    private var mergedIntoOwner: [(cgID: CGWindowID, ownerActiveCgID: CGWindowID)] = []
    private var delayedReplacements: [CGWindowID: AXWindowSnapshot] = [:]
    private var tentativeCandidates: [CGWindowID: AXWindowSnapshot] = [:]

    private(set) var order: [CGWindowID] = []
    private(set) var windows: [CGWindowID: WindowEntry] = [:]
    private(set) var subscriptions: [(id: CGWindowID, element: AXUIElement)] = []
    private(set) var actionTargetChanged = false
    private let frames: WindowSeatFrames
    private let absence: WindowSeatAbsence
    private let factory: WindowSeatFactory

    init(app: AppEntry, batch: WindowObservationBatch, bindings: WindowBindings,
         context: WindowSeatContext, tokens: WindowSeatTokens) {
        self.app = app
        self.batch = batch
        self.bindings = bindings
        self.context = context
        frames = WindowSeatFrames(app: app, bindings: bindings, capture: context.capture)
        absence = WindowSeatAbsence(pid: app.pid, context: context, rawAXCgIDs: bindings.rawIDs)
        factory = WindowSeatFactory(pid: app.pid, isHidden: app.isHidden, context: context,
                                    displayReadStartedAt: batch.startedAt, tokens: tokens)
        reboundIDs = Set(bindings.rebindings.values)
        resolveDelayedReplacements()
        reconcileExistingWindows()
        foldOrInsertNewWindows()
        rememberTentativeReplacements()
        assignHealedWindows()
    }

    private func lacksCurrentGeometryEvidence(_ seat: WindowEntry) -> Bool {
        !seat.acceptsDisplayEvidence(batch.startedAt) && !seat.acceptsDisplayEvidence(cgSnapshot.capturedAt)
    }

    private func place(_ seat: WindowEntry) {
        order.append(seat.cgWindowID)
        windows[seat.cgWindowID] = seat
    }

    private func bind(_ seat: WindowEntry, to window: AXWindowSnapshot) {
        place(seat)
        usedEligible.insert(seat.cgWindowID)
        subscriptions.append((seat.cgWindowID, window.element))
    }

    private func uniqueWindow(_ candidates: [AXWindowSnapshot]) -> AXWindowSnapshot? {
        guard let first = candidates.first, let id = first.cgWindowID,
              candidates.allSatisfy({ $0.cgWindowID == id }) else { return nil }
        return first
    }

    private func axPresentSeatsForMerge(excluding candidate: CGWindowID) -> [TabMergeDecision.AXPresentSeat] {
        app.windowOrder.compactMap { id in
            guard id != candidate, let snap = bindings.byID[id] else { return nil }
            return TabMergeDecision.AXPresentSeat(seatActiveWindowNumber: id, bounds: snap.bounds, isMinimized: snap.isMinimized)
        }
    }

    private func resolveDelayedReplacements() {
        let processWindowIDs = cgSnapshot.windowIDsByPID[pid] ?? []
        for id in app.windowOrder {
            guard let seat = app.windowsByID[id],
                  let tentative = seat.absentProbe?.tentativeTabReplacement,
                  !lacksCurrentGeometryEvidence(seat), batch.isCurrent(for: seat, capture: cgSnapshot) else { continue }
            let handle = context.handles[id]
            let target = bindings.byID[tentative.cgWindowID]
            let targetSeat = app.windowsByID[tentative.cgWindowID]
            let cgContradicts = !cgSnapshot.captureFailed && (
                !processWindowIDs.contains(id) || !processWindowIDs.contains(tentative.cgWindowID)
                || cgSnapshot.boundsByWindowID[id].map { frames.frameKey($0) != tentative.frameKey } == true
                || cgSnapshot.boundsByWindowID[tentative.cgWindowID].map { frames.frameKey($0) != tentative.frameKey } == true
            )
            guard context.uptime < tentative.expiresAt, !context.destroyedIDs.contains(id), !seat.isMinimized, !app.isHidden,
                  rawAXCgIDs?.contains(id) == false, !onScreenCGIDs.contains(id),
                  frames.seatFrameKey(seat) == tentative.frameKey,
                  let target, !target.isMinimized, frames.frameKey(target.bounds) == tentative.frameKey,
                  targetSeat?.token == tentative.seatToken,
                  CFEqual(target.element, tentative.element.e),
                  handle?.instanceID == tentative.sourceInstanceID,
                  handle.map({ CFEqual($0.element, tentative.sourceElement.e) }) == true,
                  !cgContradicts, absence.allowsTentativeReplacement(seat) else {
                app.windowsByID[id]?.absentProbe?.tentativeTabReplacement = nil
                continue
            }
            if cgSnapshot.isNormalRoot(windowID: tentative.cgWindowID, pid: pid),
               frames.frameKey(cgSnapshot.boundsByWindowID[id]) == tentative.frameKey,
               absence.hasConfirmedDormantEvidence(seat) {
                delayedReplacements[id] = target
            }
        }
    }

    private func reconcileExistingWindows() {
        let supersededSeats = Set(delayedReplacements.values.compactMap(\.cgWindowID))

        for cgID in app.windowOrder {
            guard !supersededSeats.contains(cgID) else { continue }
            guard var seat = app.windowsByID[cgID] else { continue }
            if bindings.pendingSources.contains(cgID) {
                seat.isFocused = false
                place(seat)
                continue
            }
            let id = seat.cgWindowID
            if bindings.protectedIDs.contains(id) {
                place(seat)
                continue
            }
            let seatKey = frames.seatFrameKey(seat)
            if let observation = bindings.byID[id], !usedEligible.contains(id) {
                continueWindow(seat, matching: observation, at: seatKey)
            } else if let observation = bindings.held[id] {
                retainObservedWindow(seat, observation: observation)
            } else {
                reconcileMissingWindow(seat, at: seatKey)
            }
        }
    }

    private func continueWindow(_ seat: WindowEntry, matching observation: AXWindowSnapshot, at seatKey: String?) {
        let id = seat.cgWindowID
        let sameElement = seat.matchesAXElement(observation.element)
        let isMinimized = observation.isMinimizedRead ?? (observation.isMinimized || (sameElement && seat.isMinimized))
        if !isMinimized, !reboundIDs.contains(id), batch.isCurrent(for: seat, capture: cgSnapshot),
           let seatKey, frames.hasSingleSeat(at: seatKey), frames.frameKey(observation.bounds) != seatKey,
           let replacement = frames.candidates(at: seatKey).flatMap({ candidates in
               uniqueWindow(candidates.filter { s in
                   guard let c = s.cgWindowID else { return false }
                   return c != id && !s.isMinimized && seat.priorTabWindowNumbers.contains(c)
                       && !usedEligible.contains(c) && app.windowsByID[c] == nil
               })
           }), let replacementID = replacement.cgWindowID {
            bind(factory.makeWindow(id: replacementID, observation: replacement, continuing: seat), to: replacement)
            return
        }
        if seat.actionTarget != nil, !sameElement { actionTargetChanged = true }
        let keepDisplay = sameElement && !seat.acceptsDisplayEvidence(displayReadStartedAt)
        let displayBounds = keepDisplay ? seat.confirmedCGDisplayBounds : factory.retainedCGDisplayBounds(
            for: seat, after: observation, isVisible: !isMinimized && !app.isHidden
        )
        var continuation = factory.makeWindow(id: id, observation: observation, continuing: seat,
                                      minimized: isMinimized, confirmedBounds: displayBounds, keepDisplay: keepDisplay)
        if sameElement && !reboundIDs.contains(id) {
            continuation.displayEvidenceInvalidatedAt = seat.displayEvidenceInvalidatedAt
            continuation.lastExactCGFrame = seat.lastExactCGFrame
            continuation.displayOverlap = seat.displayOverlap
            continuation.needsOverlapRecovery = seat.needsOverlapRecovery
            if keepDisplay || displayBounds != nil ||
                (continuation.displayUUID == seat.displayUUID && continuation.bounds == seat.bounds) {
                continuation.displayEvidenceAt = seat.displayEvidenceAt
            }
        }
        if sameElement, observation.isMinimizedRead == true, observation.bounds == nil {
            continuation.bounds = seat.bounds
        }
        bind(continuation, to: observation)
    }

    private func retainObservedWindow(_ original: WindowEntry, observation: AXWindowSnapshot) {
        var seat = original
        let id = seat.cgWindowID
        seat.minAbsentSince = nil
        seat.absentProbe = nil
        if observation.isMinimizedRead == true {
            seat.isMinimized = true
        } else if observation.isMinimizedRead == false, cgSnapshot.hasVisibleRoot(id, pid: pid) {
            seat.isMinimized = false
            seat.everSeenVisible = true
            let previousBounds = seat.bounds
            let keepDisplay = !seat.acceptsDisplayEvidence(displayReadStartedAt)
            let displayBounds = keepDisplay ? seat.confirmedCGDisplayBounds : factory.retainedCGDisplayBounds(
                for: seat, after: observation, isVisible: !app.isHidden
            )
            seat.confirmedCGDisplayBounds = displayBounds
            seat.bounds = observation.bounds ?? seat.bounds
            if !keepDisplay, !app.isHidden, displayBounds == nil,
               let display = WindowDisplayAttribution.displayUUID(for: observation.bounds, table: displayTable) {
                if display != seat.displayUUID || seat.bounds != previousBounds {
                    seat.displayEvidenceAt = displayReadStartedAt
                }
                seat.displayUUID = display
            }
        }
        seat.isFocused = !seat.isMinimized && observation.isFocusedWindow
        seat.title = observation.titleRead.resolvedTitle(previousTitle: seat.title)
        if !cgSnapshot.captureFailed { seat.priorTabWindowNumbers.formIntersection(cgIDs) }
        bind(seat, to: observation)
    }

    private func reconcileMissingWindow(_ original: WindowEntry, at seatKey: String?) {
        var seat = original
        let id = seat.cgWindowID
        if !context.destroyedIDs.contains(id), lacksCurrentGeometryEvidence(seat) {
            place(seat)
            return
        }
        if batch.observedByID[id]?.titleRead == .empty { seat.title = "" }
        if seat.absentProbe?.tentativeTabReplacement == nil,
           !cgSnapshot.captureFailed, !seat.isMinimized, !app.isHidden,
           rawAXCgIDs?.contains(id) == false, !onScreenCGIDs.contains(id),
           !context.destroyedIDs.contains(id), absence.allowsTentativeReplacement(seat),
           let seatKey, frames.hasSingleSeat(at: seatKey) {
            let candidates = frames.candidates(at: seatKey)?.filter {
                guard let id = $0.cgWindowID else { return false }
                return app.windowsByID[id] == nil && !$0.isMinimized && onScreenCGIDs.contains(id)
            } ?? []
            if candidates.count == 1 { tentativeCandidates[id] = candidates[0] }
        }
        let replacements = delayedReplacements[id].map { [$0] } ?? seatKey.flatMap { frames.candidates(at: $0) }?.filter { s in
               guard let c = s.cgWindowID, !usedEligible.contains(c), app.windowsByID[c] == nil else { return false }
               guard seat.priorTabWindowNumbers.contains(c) || (!context.destroyedIDs.contains(id) && absence.hasConfirmedDormantEvidence(seat)) else { return false }
               guard seat.priorTabWindowNumbers.contains(c) || (!seat.isMinimized && !app.isHidden && !s.isMinimized) else { return false }
               return !cgSnapshot.captureFailed || (!s.isMinimized && seat.priorTabWindowNumbers.contains(c))
        } ?? []
        let knownReplacements = replacements.filter {
            $0.cgWindowID.map(seat.priorTabWindowNumbers.contains) == true
        }
        if let seatKey, frames.hasSingleSeat(at: seatKey) || delayedReplacements[id] != nil,
           batch.isCurrent(for: seat, capture: cgSnapshot),
           let replacement = uniqueWindow(knownReplacements.isEmpty ? replacements : knownReplacements),
           let replacementID = replacement.cgWindowID {
            var history = seat.priorTabWindowNumbers
            if let target = delayedReplacements[id]?.cgWindowID {
                history.formUnion(app.windowsByID[target]?.priorTabWindowNumbers ?? [])
            }
            if !context.destroyedIDs.contains(id) { history.insert(id) }
            bind(factory.makeWindow(id: replacementID, observation: replacement, continuing: seat, history: history), to: replacement)
        } else if cgSnapshot.captureFailed && !context.destroyedIDs.contains(id) {
            seat.isFocused = false
            place(seat)
        } else if cgIDs.contains(id) && !context.destroyedIDs.contains(id) {
            seat.priorTabWindowNumbers.formIntersection(cgIDs)
            if seat.isMinimized || app.isHidden { reconcileParkedWindow(seat) }
            else { reconcileDormantWindow(seat) }
        }
    }

    private func reconcileParkedWindow(_ original: WindowEntry) {
        var seat = original
        let id = seat.cgWindowID
        let now = context.observedAt
        if seat.minAbsentSince == nil { seat.minAbsentSince = now }
        let absentFor = now.timeIntervalSince(seat.minAbsentSince ?? now)
        let release = PhantomSeatDecision.permitsSeatRelease(
            everSeenVisible: seat.everSeenVisible,
            axAbsentFor: absentFor,
            threshold: Self.phantomReapGrace,
            cgStillPresent: true,
            axReadSawWindows: !bindings.ordered.isEmpty,
            axPresentSiblingCount: frames.axPresentSeatCount,
            confirmedDormantWindow: !app.isHidden && absence.hasConfirmedDormantEvidence(seat),
            hasCoframedAXSibling: frames.frameKey(cgSnapshot.boundsByWindowID[id]).map { key in
                axPresentSeatsForMerge(excluding: id).contains { frames.frameKey($0.bounds) == key }
            } ?? false
        )
        if release {
            healedSeats.append(id)
        } else {
            seat.isFocused = false
            if !seat.everSeenVisible, !app.isHidden {
                absence.prepareAbsenceProbe(&seat)
            } else {
                seat.absentProbe = nil
            }
            place(seat)
        }
    }

    private func reconcileDormantWindow(_ original: WindowEntry) {
        var seat = original
        let id = seat.cgWindowID
        let mergeVerdict = TabMergeDecision.decisionFromEvidence(
            candidateIsConfirmedDormant: absence.hasConfirmedDormantEvidence(seat),
            candidateIsOnScreen: onScreenCGIDs.contains(id),
            candidateCGBounds: cgSnapshot.boundsByWindowID[id],
            candidateSeatBounds: seat.bounds,
            axPresentSeats: axPresentSeatsForMerge(excluding: id),
            frameKey: { self.frames.frameKey($0) }
        )
        if case .release(let owner) = mergeVerdict {
            if let owner { mergedIntoOwner.append((cgID: id, ownerActiveCgID: owner)) }
        } else {
            seat.isFocused = false
            if !absence.applyAbsentSeatProbe(&seat) {
                place(seat)
            }
        }
    }

    private func foldOrInsertNewWindows() {
        for merged in mergedIntoOwner {
            windows[merged.ownerActiveCgID]?.priorTabWindowNumbers.insert(merged.cgID)
        }
        var placedForFold: [TabFoldDecision.PlacedSeat] = order.compactMap { id in
            guard let e = windows[id] else { return nil }
            return TabFoldDecision.PlacedSeat(seatActiveWindowNumber: e.cgWindowID, priorTabWindowNumbers: e.priorTabWindowNumbers)
        }
        for window in bindings.ordered {
            guard let id = window.cgWindowID, !usedEligible.contains(id), windows[id] == nil else { continue }
            let verdict = TabFoldDecision.decisionFromEvidence(
                candidateCgID: id, candidateIsMinimized: window.isMinimized, placedSeats: placedForFold
            )
            switch verdict {
            case .fold(let owner, _):
                usedEligible.insert(id)
                if let owner { windows[owner]?.priorTabWindowNumbers.insert(id) }
            case .newSeat:
                let entry = factory.makeWindow(id: id, observation: window)
                bind(entry, to: window)
                placedForFold.append(.init(seatActiveWindowNumber: id, priorTabWindowNumbers: entry.priorTabWindowNumbers))
            }
        }
    }

    private func rememberTentativeReplacements() {
        for (id, candidate) in tentativeCandidates {
            guard let targetID = candidate.cgWindowID, let targetSeat = windows[targetID],
                  let sourceSeat = windows[id], sourceSeat.token != targetSeat.token,
                  sourceSeat.absentProbe != nil, let key = frames.frameKey(sourceSeat.bounds),
                  let handle = context.handles[id] else { continue }
            windows[id]?.absentProbe?.tentativeTabReplacement = AbsentSeatProbeState.TentativeTabReplacement(
                cgWindowID: targetID, seatToken: targetSeat.token, element: AXElementKey(e: candidate.element),
                sourceElement: AXElementKey(e: handle.element), sourceInstanceID: handle.instanceID,
                frameKey: key, expiresAt: context.uptime + AbsentSeatReleaseDecision.confirmMaxInterval
            )
        }
    }

    private func assignHealedWindows() {
        if !healedSeats.isEmpty {
            let axPresentPlaced = order.filter { bindings.byID[$0] != nil }
            let ownerCandidates = axPresentPlaced.compactMap { cgID -> InventoryPhantomOwner? in
                guard windows[cgID] != nil else { return nil }
                return InventoryPhantomOwner(seatActiveWindowNumber: cgID)
            }
            let owner = InventoryPhantomOwnerResolution.uniqueOwner(from: ownerCandidates)
            for cgID in healedSeats {
                if let owner {
                    windows[owner.seatActiveWindowNumber]?.priorTabWindowNumbers.insert(cgID)
                }
            }
        }
    }

}
