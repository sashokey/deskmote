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

    private var eligibleByFrame: [String: [AXWindowSnapshot]] = [:]
    private var seatCountByFrame: [String: Int] = [:]
    private var usedEligible = Set<CGWindowID>()
    private var healedSeats: [CGWindowID] = []
    private var mergedIntoOwner: [(cgID: CGWindowID, ownerActiveCgID: CGWindowID)] = []
    private var delayedReplacements: [CGWindowID: AXWindowSnapshot] = [:]
    private var tentativeCandidates: [CGWindowID: AXWindowSnapshot] = [:]
    private var axPresentSeatCount = 0

    private(set) var order: [CGWindowID] = []
    private(set) var windows: [CGWindowID: WindowEntry] = [:]
    private(set) var subscriptions: [(id: CGWindowID, element: AXUIElement)] = []
    private(set) var actionTargetChanged = false
    private(set) var nextSerial: Int

    init(app: AppEntry, batch: WindowObservationBatch, bindings: WindowBindings,
         context: WindowSeatContext, nextSerial: Int) {
        self.app = app
        self.batch = batch
        self.bindings = bindings
        self.context = context
        self.nextSerial = nextSerial
        reboundIDs = Set(bindings.rebindings.values)
        indexFrames()
        resolveDelayedReplacements()
        reconcileExistingWindows()
        foldOrInsertNewWindows()
        rememberTentativeReplacements()
        assignHealedWindows()
    }

    private func indexFrames() {
        for snapshot in bindings.ordered {
            if let key = frameKey(snapshot.bounds) { eligibleByFrame[key, default: []].append(snapshot) }
        }
        for id in app.windowOrder {
            if bindings.byID[id] != nil { axPresentSeatCount += 1 }
            if let seat = app.windowsByID[id], let key = seatFrameKey(seat) { seatCountByFrame[key, default: 0] += 1 }
        }
    }

    private func frameKey(_ bounds: CGRect?) -> String? {
        guard let bounds, WindowFrameMatchPolicy.isValid(bounds) else { return nil }
        return "\(pid)|\(WindowFrameMatchPolicy.signature(for: bounds))"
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

    private func makeWindow(id: CGWindowID, observation: AXWindowSnapshot, continuing previous: WindowEntry? = nil,
                            history: Set<CGWindowID>? = nil, minimized: Bool? = nil,
                            confirmedBounds: CGRect? = nil, keepDisplay: Bool = false) -> WindowEntry {
        let isMinimized = minimized ?? observation.isMinimized
        let visible = !isMinimized && !app.isHidden
        let fresh = visible && confirmedBounds == nil && !keepDisplay
            ? WindowDisplayAttribution.displayUUID(for: observation.bounds, table: displayTable) : nil
        let former = (history ?? previous?.priorTabWindowNumbers ?? []).subtracting([id])
        let sameElement = previous?.cgWindowID == id && previous?.matchesAXElement(observation.element) == true
        let token: String
        if let previous { token = previous.token }
        else {
            nextSerial += 1
            token = "tabgrp-\(pid)-s\(nextSerial)"
        }
        let retainedTarget = sameElement ? previous?.actionTarget : nil
        return WindowEntry(cgWindowID: id, token: token,
            title: observation.titleRead.resolvedTitle(previousTitle: sameElement ? previous?.title : nil),
            bounds: observation.bounds, isMinimized: isMinimized, isFocused: observation.isFocusedWindow,
            everSeenVisible: previous?.everSeenVisible == true || !isMinimized,
            priorTabWindowNumbers: cgSnapshot.captureFailed ? former : former.intersection(cgIDs),
            displayUUID: fresh ?? previous?.displayUUID, createdAt: previous?.createdAt ?? context.observedAt,
            confirmedCGDisplayBounds: confirmedBounds,
            actionTarget: retainedTarget ?? WindowActionTarget(element: AXElementKey(e: observation.element)),
            displayEvidenceAt: displayReadStartedAt)
    }

    private func seatFrameKey(_ seat: WindowEntry) -> String? {
        let id = seat.cgWindowID
        guard rawAXCgIDs?.contains(id) == false, !onScreenCGIDs.contains(id),
              seat.acceptsDisplayEvidence(cgSnapshot.capturedAt),
              cgSnapshot.isNormalRoot(windowID: id, pid: pid),
              let recent = frameKey(seat.confirmedCGDisplayBounds), frameKey(cgSnapshot.boundsByWindowID[id]) == recent else {
            return frameKey(seat.bounds)
        }
        return recent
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

    private func allowsTentativeReplacement(_ seat: WindowEntry) -> Bool {
        guard let handle = context.handles[seat.cgWindowID] else { return false }
        guard let evidence = context.evidence[seat.cgWindowID] else { return true }
        guard evidence.request.seatToken == seat.token,
              evidence.request.cgWindowID == seat.cgWindowID,
              evidence.request.instanceID == handle.instanceID,
              CFEqual(evidence.request.element.e, handle.element),
              evidence.spaces != .includesNonCurrent else { return false }
        if case .alive(let minimized) = evidence.element {
            if minimized == true { return false }
            if minimized == false, evidence.spaces == .onlyCurrent { return false }
        }
        return true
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
                || cgSnapshot.boundsByWindowID[id].map { frameKey($0) != tentative.frameKey } == true
                || cgSnapshot.boundsByWindowID[tentative.cgWindowID].map { frameKey($0) != tentative.frameKey } == true
            )
            guard context.uptime < tentative.expiresAt, !context.destroyedIDs.contains(id), !seat.isMinimized, !app.isHidden,
                  rawAXCgIDs?.contains(id) == false, !onScreenCGIDs.contains(id),
                  seatFrameKey(seat) == tentative.frameKey,
                  let target, !target.isMinimized, frameKey(target.bounds) == tentative.frameKey,
                  targetSeat?.token == tentative.seatToken,
                  CFEqual(target.element, tentative.element.e),
                  handle?.instanceID == tentative.sourceInstanceID,
                  handle.map({ CFEqual($0.element, tentative.sourceElement.e) }) == true,
                  !cgContradicts, allowsTentativeReplacement(seat) else {
                app.windowsByID[id]?.absentProbe?.tentativeTabReplacement = nil
                continue
            }
            if cgSnapshot.isNormalRoot(windowID: tentative.cgWindowID, pid: pid),
               frameKey(cgSnapshot.boundsByWindowID[id]) == tentative.frameKey,
               hasConfirmedDormantEvidence(seat) {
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
            let seatKey = seatFrameKey(seat)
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
           let seatKey, seatCountByFrame[seatKey] == 1, frameKey(observation.bounds) != seatKey,
           let replacement = eligibleByFrame[seatKey].flatMap({ candidates in
               uniqueWindow(candidates.filter { s in
                   guard let c = s.cgWindowID else { return false }
                   return c != id && !s.isMinimized && seat.priorTabWindowNumbers.contains(c)
                       && !usedEligible.contains(c) && app.windowsByID[c] == nil
               })
           }), let replacementID = replacement.cgWindowID {
            bind(makeWindow(id: replacementID, observation: replacement, continuing: seat), to: replacement)
            return
        }
        if seat.actionTarget != nil, !sameElement { actionTargetChanged = true }
        let keepDisplay = sameElement && !seat.acceptsDisplayEvidence(displayReadStartedAt)
        let displayBounds = keepDisplay ? seat.confirmedCGDisplayBounds : retainedCGDisplayBounds(
            for: seat, after: observation, isVisible: !isMinimized && !app.isHidden
        )
        var continuation = makeWindow(id: id, observation: observation, continuing: seat,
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
            let displayBounds = keepDisplay ? seat.confirmedCGDisplayBounds : retainedCGDisplayBounds(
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
           !context.destroyedIDs.contains(id), allowsTentativeReplacement(seat),
           let seatKey, seatCountByFrame[seatKey] == 1 {
            let candidates = eligibleByFrame[seatKey]?.filter {
                guard let id = $0.cgWindowID else { return false }
                return app.windowsByID[id] == nil && !$0.isMinimized && onScreenCGIDs.contains(id)
            } ?? []
            if candidates.count == 1 { tentativeCandidates[id] = candidates[0] }
        }
        let replacements = delayedReplacements[id].map { [$0] } ?? seatKey.flatMap { eligibleByFrame[$0] }?.filter { s in
               guard let c = s.cgWindowID, !usedEligible.contains(c), app.windowsByID[c] == nil else { return false }
               guard seat.priorTabWindowNumbers.contains(c) || (!context.destroyedIDs.contains(id) && hasConfirmedDormantEvidence(seat)) else { return false }
               guard seat.priorTabWindowNumbers.contains(c) || (!seat.isMinimized && !app.isHidden && !s.isMinimized) else { return false }
               return !cgSnapshot.captureFailed || (!s.isMinimized && seat.priorTabWindowNumbers.contains(c))
        } ?? []
        let knownReplacements = replacements.filter {
            $0.cgWindowID.map(seat.priorTabWindowNumbers.contains) == true
        }
        if let seatKey, seatCountByFrame[seatKey] == 1 || delayedReplacements[id] != nil,
           batch.isCurrent(for: seat, capture: cgSnapshot),
           let replacement = uniqueWindow(knownReplacements.isEmpty ? replacements : knownReplacements),
           let replacementID = replacement.cgWindowID {
            var history = seat.priorTabWindowNumbers
            if let target = delayedReplacements[id]?.cgWindowID {
                history.formUnion(app.windowsByID[target]?.priorTabWindowNumbers ?? [])
            }
            if !context.destroyedIDs.contains(id) { history.insert(id) }
            bind(makeWindow(id: replacementID, observation: replacement, continuing: seat, history: history), to: replacement)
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
        let evaluation = PhantomSeatDecision.evaluate(
            everSeenVisible: seat.everSeenVisible,
            axAbsentFor: absentFor,
            threshold: Self.phantomReapGrace,
            cgStillPresent: true,
            axReadSawWindows: !bindings.ordered.isEmpty,
            axPresentSiblingCount: axPresentSeatCount,
            confirmedDormantWindow: !app.isHidden && hasConfirmedDormantEvidence(seat),
            hasCoframedAXSibling: frameKey(cgSnapshot.boundsByWindowID[id]).map { key in
                axPresentSeatsForMerge(excluding: id).contains { frameKey($0.bounds) == key }
            } ?? false
        )
        if evaluation.permitsSeatRelease {
            healedSeats.append(id)
        } else {
            seat.isFocused = false
            if !seat.everSeenVisible, !app.isHidden {
                prepareAbsenceProbe(&seat)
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
            candidateIsConfirmedDormant: hasConfirmedDormantEvidence(seat),
            candidateIsOnScreen: onScreenCGIDs.contains(id),
            candidateCGBounds: cgSnapshot.boundsByWindowID[id],
            candidateSeatBounds: seat.bounds,
            axPresentSeats: axPresentSeatsForMerge(excluding: id),
            frameKey: frameKey
        )
        if case .release(let owner) = mergeVerdict {
            if let owner { mergedIntoOwner.append((cgID: id, ownerActiveCgID: owner)) }
        } else {
            seat.isFocused = false
            if !applyAbsentSeatProbe(&seat) {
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
                let entry = makeWindow(id: id, observation: window)
                bind(entry, to: window)
                placedForFold.append(.init(seatActiveWindowNumber: id, priorTabWindowNumbers: entry.priorTabWindowNumbers))
            }
        }
    }

    private func rememberTentativeReplacements() {
        for (id, candidate) in tentativeCandidates {
            guard let targetID = candidate.cgWindowID, let targetSeat = windows[targetID],
                  let sourceSeat = windows[id], sourceSeat.token != targetSeat.token,
                  sourceSeat.absentProbe != nil, let key = frameKey(sourceSeat.bounds),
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

    private func hasConfirmedDormantEvidence(_ seat: WindowEntry) -> Bool {
        guard cgSnapshot.isNormalRoot(windowID: seat.cgWindowID, pid: pid),
              !cgSnapshot.onScreenWindowIDs.contains(seat.cgWindowID),
              rawAXCgIDs?.contains(seat.cgWindowID) == false,
              let evidence = context.evidence[seat.cgWindowID], let handle = context.handles[seat.cgWindowID],
              evidence.request.seatToken == seat.token,
              evidence.request.cgWindowID == seat.cgWindowID,
              evidence.request.instanceID == handle.instanceID,
              CFEqual(evidence.request.element.e, handle.element) else { return false }
        switch (evidence.element, evidence.spaces) {
        case (.dead, .none), (.dead, .onlyCurrent):
            return true
        case (.alive(let minimized), .none):
            return minimized == false
        default:
            return false
        }
    }

    private func prepareAbsenceProbe(_ seat: inout WindowEntry) {
        guard context.probesEnabled, let rawAXCgIDs,
              !onScreenCGIDs.contains(seat.cgWindowID), !rawAXCgIDs.contains(seat.cgWindowID),
              context.handles[seat.cgWindowID] != nil else {
            seat.absentProbe = nil
            return
        }
        if seat.absentProbe == nil {
            seat.absentProbe = AbsentSeatProbeState(nextProbeUptime: context.uptime)
        }
    }

    private func applyAbsentSeatProbe(_ seat: inout WindowEntry) -> Bool {
        guard context.probesEnabled, let rawAXCgIDs else { return false }
        let cgID = seat.cgWindowID
        guard !onScreenCGIDs.contains(seat.cgWindowID), !rawAXCgIDs.contains(cgID),
              let handle = context.handles[cgID] else {
            seat.absentProbe = nil
            return false
        }
        let now = context.uptime
        var probe = seat.absentProbe ?? AbsentSeatProbeState(nextProbeUptime: now)
        defer { seat.absentProbe = seat.isMinimized ? nil : probe }
        guard let evidence = context.evidence[cgID] else { return false }

        let verdict = AbsentSeatReleaseDecision.decisionFromEvidence(AbsentSeatReleaseDecision.Input(
            evidenceMatchesSeat: evidence.request.seatToken == seat.token
                && evidence.request.cgWindowID == cgID
                && evidence.request.instanceID == handle.instanceID
                && CFEqual(evidence.request.element.e, handle.element),
            element: evidence.element,
            spaces: evidence.spaces,
            firstHidden: probe.firstHidden,
            cgWindowID: cgID,
            instanceID: evidence.request.instanceID,
            now: now
        ))
        switch verdict {
        case .release:
            break
        case .markFirst:
            probe.firstHidden = AbsentSeatProbeState.FirstHiddenMark(
                uptime: now, cgWindowID: cgID, instanceID: evidence.request.instanceID
            )
            probe.nextProbeUptime = now + AbsentSeatReleaseDecision.confirmMinInterval
        case .holdMark:
            if let first = probe.firstHidden {
                probe.nextProbeUptime = first.uptime + AbsentSeatReleaseDecision.confirmMinInterval
            }
        case .notHidden(.elementAlive):
            probe.firstHidden = nil
            if evidence.element == .alive(minimized: true) { seat.isMinimized = true }
        case .notHidden:
            probe.firstHidden = nil
        }
        return verdict == .release
    }

    private func retainedCGDisplayBounds(
        for seat: WindowEntry,
        after window: AXWindowSnapshot,
        isVisible: Bool
    ) -> CGRect? {
        guard let confirmedBounds = seat.confirmedCGDisplayBounds else { return nil }
        if seat.actionTarget != nil, !seat.matchesAXElement(window.element) { return nil }
        guard isVisible, let axBounds = window.bounds,
              let axDisplay = WindowDisplayAttribution.displayUUID(for: axBounds, table: displayTable) else {
            return confirmedBounds
        }
        if WindowFrameMatchPolicy.areClose(axBounds, confirmedBounds),
           WindowDisplayAttribution.displayUUID(for: confirmedBounds, table: displayTable) == axDisplay {
            return nil
        }
        if !cgSnapshot.captureFailed, seat.acceptsDisplayEvidence(cgSnapshot.capturedAt),
           cgSnapshot.ownerPIDByWindowID[seat.cgWindowID] == window.pid,
           let cgBounds = cgSnapshot.boundsByWindowID[seat.cgWindowID], WindowFrameMatchPolicy.isValid(cgBounds) {
            let agrees = WindowFrameMatchPolicy.areClose(axBounds, cgBounds)
                && WindowDisplayAttribution.displayUUID(for: cgBounds, table: displayTable) == axDisplay
            return agrees ? nil : confirmedBounds
        }
        let axBoundsChanged = seat.bounds.map { !WindowFrameMatchPolicy.areClose(axBounds, $0) } ?? true
        return axBoundsChanged && axDisplay != seat.displayUUID ? nil : confirmedBounds
    }
}
