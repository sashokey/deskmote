import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryCreatedWindows {
    private let attribution: InventoryDisplayEvidence
    private let elementCache: AXElementCache
    private let eligibility: InventoryEligibility
    private let focusTracker: WindowFocusTracker
    private let registry: InventoryProcesses
    private let subscriptions: InventorySubscriptions

    private let tokens: WindowSeatTokens

    init(tokens: WindowSeatTokens, attribution: InventoryDisplayEvidence, elementCache: AXElementCache,
         eligibility: InventoryEligibility, focusTracker: WindowFocusTracker,
         registry: InventoryProcesses, subscriptions: InventorySubscriptions) {
        self.tokens = tokens
        self.attribution = attribution
        self.elementCache = elementCache
        self.eligibility = eligibility
        self.focusTracker = focusTracker
        self.registry = registry
        self.subscriptions = subscriptions
    }

    func admitCreatedWindows(_ windows: [AXWindowSnapshot], for app: AppEntry,
                                     cgSnapshot: AppTrackerCGWindowSnapshot) -> Bool {
        let pid = app.pid
        let application = eligibility.eligibilityApplication(for: app)
        let now = Date()
        let focus = focusTracker.confirmation(for: pid)
        var current = app
        for var window in windows {
            let element = AXElementKey(e: window.element)
            guard window.pid == pid, let id = window.cgWindowID, id != 0,
                  canAdmitCreatedWindow(element, id: id, in: current, cgSnapshot: cgSnapshot) else { continue }
            window.isFocusedWindow = focus?.windowID == id && focus?.element == element
            guard eligibility.isEligible(window, application: application, cgSnapshot: cgSnapshot) else { continue }
            let visible = !window.isMinimized && !app.isHidden
            current.windowsByID[id] = WindowEntry(cgWindowID: id, token: tokens.allocate(for: pid),
                title: window.titleRead.resolvedTitle(previousTitle: nil), bounds: window.bounds,
                isMinimized: window.isMinimized, isFocused: window.isFocusedWindow, everSeenVisible: !window.isMinimized,
                displayUUID: visible ? WindowDisplayAttribution.displayUUID(for: window.bounds, table: attribution.displayTable) : nil,
                createdAt: now, actionTarget: WindowActionTarget(element: element),
                displayEvidenceAt: cgSnapshot.capturedAt)
            current.windowOrder.append(id)
            current.shadowTabCgIDs.remove(id)
            elementCache.store(pid: pid, cgWindowID: id, element: window.element)
            subscriptions.subscribeWindow(pid: pid, element: window.element, cgWindowID: id)
        }
        guard current.windowOrder != app.windowOrder else { return false }
        registry.commitSeats(current)
        return true
    }

    func canAdmitCreatedWindow(_ element: AXElementKey, id: CGWindowID?, in app: AppEntry,
                                       cgSnapshot: AppTrackerCGWindowSnapshot) -> Bool {
        if let id {
            guard app.windowsByID[id] == nil, registry.destroyedWindows[app.pid]?[id] == nil,
                  InventoryCreatedWindows.permitsCreatedWindowID(id, pid: app.pid, cgSnapshot: cgSnapshot),
                  !registry.appOrder.contains(where: { $0 != app.pid && registry.apps[$0]?.windowsByID[id] != nil }) else { return false }
        }
        return !app.windowsByID.values.contains { seat in
            seat.matchesAXElement(element.e) || id.map { seat.priorTabWindowNumbers.contains($0) } == true
        }
    }

    nonisolated static func permitsCreatedWindowID(_ id: CGWindowID, pid: pid_t,
                                                          cgSnapshot: AppTrackerCGWindowSnapshot) -> Bool {
        cgSnapshot.parentWindowIDs[id].map({ $0 != 0 }) != true
            && cgSnapshot.ownerPIDByWindowID[id].map({ $0 != pid }) != true
            && !cgSnapshot.belowNormalLayerWindowIDs.contains(id)
    }
}

@MainActor
final class InventoryReadResults {
    private let creation: InventoryCreatedWindows
    private let eligibility: InventoryEligibility
    private let focusReads: InventoryFocusReads
    private let focusTracker: WindowFocusTracker
    private let launches: InventoryLaunchObservations
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let scanState: InventoryDiscoveryCache
    private let seats: InventorySeatReconciliation

    init(creation: InventoryCreatedWindows, eligibility: InventoryEligibility,
         focusReads: InventoryFocusReads, focusTracker: WindowFocusTracker,
         launches: InventoryLaunchObservations, readScheduler: InventoryReadScheduler,
         registry: InventoryProcesses, scanState: InventoryDiscoveryCache, seats: InventorySeatReconciliation) {
        self.creation = creation
        self.eligibility = eligibility
        self.focusReads = focusReads
        self.focusTracker = focusTracker
        self.launches = launches
        self.readScheduler = readScheduler
        self.registry = registry
        self.scanState = scanState
        self.seats = seats
    }

    func landEventRead(
        pid: pid_t,
        request: PendingEventRead,
        result: EventAXRead,
        cgSnapshot: AppTrackerCGWindowSnapshot,
        absenceEvidence: [AbsentSeatProbeEvidence] = []
    ) -> EventReadLanding {
        guard let pending = readScheduler.finish(pid: pid, token: request.token) else { return .staleToken }

        guard let app = registry.trackedApp(matching: request.identity) else { return .skipped }
        if let inventory = result.inventory { readScheduler.recordInventoryResult(inventory, identity: request.identity) }
        guard !pending.isSuperseded,
              registry.mutationGenerations[pid, default: 0] == request.mutationGeneration else { return .skipped }
        if case .created(let windows, _) = result {
            let reconciled = !request.intent.prioritizesCreationRead && seats.reconcileSeats(
                pid: pid, cgSnapshot: cgSnapshot, now: Date(),
                preloadedEligible: [], preloadedReadOutcome: .unread, displayReadStartedAt: request.displayReadStartedAt)
            let admitted = creation.admitCreatedWindows(windows, for: registry.apps[pid] ?? app, cgSnapshot: cgSnapshot)
            if admitted {
                launches.recordLaunchWindowAdmission(pid: pid)
                launches.finishExhaustedLaunchFocus(pid: pid)
            }
            return .reconciled(seatsChanged: reconciled || admitted)
        }
        guard let inventory = result.inventory else { return .skipped }
        if case .success(let windows) = inventory {
            scanState.retryOmittedWindows(pid: pid, observed: windows, tracked: app)
        }
        if request.skipsCGWithoutWindows, result.windows.isEmpty {
            guard case .inventory(.success, let finderRetries) = result, !finderRetries.isEmpty else { return .skipped }
            return .reconciled(seatsChanged: false)
        }

        let readOutcome: InventoryAXReadOutcome
        let eligible: [AXWindowSnapshot]
        let rawAXWindows: [AXWindowSnapshot]?
        var exactLaunchFocus: ConfirmedFocus?
        switch inventory {
        case .success(let windows):
            readOutcome = .success
            let application = eligibility.eligibilityApplication(for: app)
            let observed: [AXWindowSnapshot]
            let observedAt = windows.first?.focusReadUptime
            if let focus = focusTracker.confirmation(for: pid), observedAt.map({ $0 < focus.observedAt }) ?? true {
                observed = windows.map { snapshot in
                    var snapshot = snapshot
                    snapshot.isFocusedWindow = snapshot.cgWindowID == focus.windowID &&
                        focus.element == AXElementKey(e: snapshot.element)
                    return snapshot
                }
            } else {
                observed = windows
                if let observedAt {
                    let focused = windows.first(where: \.isFocusedWindow)
                    let focus = ConfirmedFocus(observedAt: observedAt, windowID: focused?.cgWindowID,
                                               element: focused.map { AXElementKey(e: $0.element) })
                    focusTracker.record(focus, for: pid)
                    if let revisions = request.launchFocusRevisions,
                       revisions.focus == focusTracker.revision(for: pid),
                       revisions.foreground == focusTracker.foregroundRevision {
                        exactLaunchFocus = focus
                    }
                }
            }
            rawAXWindows = observed
            eligible = observed.filter { eligibility.isEligible($0, application: application, cgSnapshot: cgSnapshot) }
        case .unread:
            readOutcome = .unread
            eligible = []
            rawAXWindows = nil
        }
        var evidenceByCgID: [CGWindowID: AbsentSeatProbeEvidence] = [:]
        for item in absenceEvidence { evidenceByCgID[item.request.cgWindowID] = item }
        let seatsChanged = seats.reconcileSeats(
            pid: pid,
            cgSnapshot: cgSnapshot,
            now: Date(),
            preloadedEligible: eligible,
            preloadedReadOutcome: readOutcome,
            rawAXWindows: rawAXWindows,
            absenceEvidence: evidenceByCgID,
            displayReadStartedAt: request.displayReadStartedAt
        )
        launches.recordLaunchWindowAdmission(pid: pid)
        if let exactLaunchFocus, let windowID = exactLaunchFocus.windowID, let element = exactLaunchFocus.element {
            focusReads.completeExactLaunchFocusIfPending(pid: pid, windowID: windowID, element: element, observedAt: exactLaunchFocus.observedAt)
        }
        launches.finishExhaustedLaunchFocus(pid: pid)
        return .reconciled(seatsChanged: seatsChanged)
    }
}
