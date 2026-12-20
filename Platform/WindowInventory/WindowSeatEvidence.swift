import ApplicationServices
import Foundation

struct WindowSeatFrames {
    private let pid: pid_t
    private let cgSnapshot: AppTrackerCGWindowSnapshot
    private let rawAXCgIDs: Set<CGWindowID>?
    private var onScreenCGIDs: Set<CGWindowID> { cgSnapshot.onScreenWindowIDs }
    private var eligibleByFrame: [String: [AXWindowSnapshot]] = [:]
    private var seatCountByFrame: [String: Int] = [:]
    private(set) var axPresentSeatCount = 0

    init(app: AppEntry, bindings: WindowBindings, capture: AppTrackerCGWindowSnapshot) {
        pid = app.pid
        cgSnapshot = capture
        rawAXCgIDs = bindings.rawIDs
        for snapshot in bindings.ordered {
            if let key = frameKey(snapshot.bounds) { eligibleByFrame[key, default: []].append(snapshot) }
        }
        for id in app.windowOrder {
            if bindings.byID[id] != nil { axPresentSeatCount += 1 }
            if let seat = app.windowsByID[id], let key = seatFrameKey(seat) { seatCountByFrame[key, default: 0] += 1 }
        }
    }

    func candidates(at key: String) -> [AXWindowSnapshot]? { eligibleByFrame[key] }
    func hasSingleSeat(at key: String) -> Bool { seatCountByFrame[key] == 1 }

    func frameKey(_ bounds: CGRect?) -> String? {
        guard let bounds, WindowFrameMatchPolicy.isValid(bounds) else { return nil }
        return "\(pid)|\(WindowFrameMatchPolicy.signature(for: bounds))"
    }

    func seatFrameKey(_ seat: WindowEntry) -> String? {
        let id = seat.cgWindowID
        guard rawAXCgIDs?.contains(id) == false, !onScreenCGIDs.contains(id),
              seat.acceptsDisplayEvidence(cgSnapshot.capturedAt),
              cgSnapshot.isNormalRoot(windowID: id, pid: pid),
              let recent = frameKey(seat.confirmedCGDisplayBounds), frameKey(cgSnapshot.boundsByWindowID[id]) == recent else {
            return frameKey(seat.bounds)
        }
        return recent
    }

}

struct WindowSeatAbsence {
    let pid: pid_t
    let context: WindowSeatContext
    let rawAXCgIDs: Set<CGWindowID>?
    private var cgSnapshot: AppTrackerCGWindowSnapshot { context.capture }
    private var onScreenCGIDs: Set<CGWindowID> { cgSnapshot.onScreenWindowIDs }

    func allowsTentativeReplacement(_ seat: WindowEntry) -> Bool {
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

    func hasConfirmedDormantEvidence(_ seat: WindowEntry) -> Bool {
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

    func prepareAbsenceProbe(_ seat: inout WindowEntry) {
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

    func applyAbsentSeatProbe(_ seat: inout WindowEntry) -> Bool {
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

}

struct WindowSeatFactory {
    let pid: pid_t
    let isHidden: Bool
    let context: WindowSeatContext
    let displayReadStartedAt: ContinuousClock.Instant?
    let tokens: WindowSeatTokens
    private var cgSnapshot: AppTrackerCGWindowSnapshot { context.capture }
    private var cgIDs: Set<CGWindowID> { context.liveIDs }
    private var displayTable: WindowDisplayAttribution.Table { context.displayTable }

    func makeWindow(id: CGWindowID, observation: AXWindowSnapshot, continuing previous: WindowEntry? = nil,
                            history: Set<CGWindowID>? = nil, minimized: Bool? = nil,
                            confirmedBounds: CGRect? = nil, keepDisplay: Bool = false) -> WindowEntry {
        let isMinimized = minimized ?? observation.isMinimized
        let visible = !isMinimized && !isHidden
        let fresh = visible && confirmedBounds == nil && !keepDisplay
            ? WindowDisplayAttribution.displayUUID(for: observation.bounds, table: displayTable) : nil
        let former = (history ?? previous?.priorTabWindowNumbers ?? []).subtracting([id])
        let sameElement = previous?.cgWindowID == id && previous?.matchesAXElement(observation.element) == true
        let token = previous?.token ?? tokens.allocate(for: pid)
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

    func retainedCGDisplayBounds(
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
