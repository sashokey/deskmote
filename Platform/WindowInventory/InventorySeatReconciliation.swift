import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventorySeatReconciliation {
    private let attribution: InventoryDisplayEvidence
    private let elementCache: AXElementCache
    private let focusReads: InventoryFocusReads
    private let focusTracker: WindowFocusTracker
    private let gates: InventoryPeriodicGates
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions
    weak var events: InventoryEventReads?

    private let tokens: WindowSeatTokens

    init(tokens: WindowSeatTokens, attribution: InventoryDisplayEvidence, elementCache: AXElementCache,
         focusReads: InventoryFocusReads, focusTracker: WindowFocusTracker,
         gates: InventoryPeriodicGates, publication: InventoryPublication,
         readScheduler: InventoryReadScheduler, registry: InventoryProcesses, source: InventorySources,
         subscriptions: InventorySubscriptions) {
        self.tokens = tokens
        self.attribution = attribution
        self.elementCache = elementCache
        self.focusReads = focusReads
        self.focusTracker = focusTracker
        self.gates = gates
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.source = source
        self.subscriptions = subscriptions
    }

    func purgeFromSeatHistories(_ cgID: CGWindowID) {
        for pid in registry.appOrder {
            guard var app = registry.apps[pid] else { continue }
            var touched = false
            if app.shadowTabCgIDs.remove(cgID) != nil { touched = true }
            for wid in app.windowOrder where app.windowsByID[wid]?.priorTabWindowNumbers.contains(cgID) == true {
                app.windowsByID[wid]?.priorTabWindowNumbers.remove(cgID)
                touched = true
            }
            if touched { registry.commitSeats(app) }
        }
    }

    @discardableResult
    private func retireCGIDs(_ ids: Set<CGWindowID>, from app: inout AppEntry,
                             keepingSubscriptionsIn cgIDs: Set<CGWindowID>) -> Bool {
        guard !ids.isEmpty else { return false }
        var removedSeat = false
        for id in ids {
            if app.windowsByID.removeValue(forKey: id) != nil {
                removedSeat = true
                attribution.discardPending(id)
            }
            elementCache.remove(pid: app.pid, cgWindowID: id)
        }
        app.windowOrder.removeAll { ids.contains($0) }
        app.shadowTabCgIDs.subtract(ids)
        for id in app.windowOrder { app.windowsByID[id]?.priorTabWindowNumbers.subtract(ids) }
        subscriptions.retain(app.pid, keep: cgIDs.union(app.windowOrder).subtracting(ids))
        return removedSeat
    }

    private func retireConflictingOwners(
        claimedIDs: Set<CGWindowID>, ownerPID: pid_t, cgIDs: Set<CGWindowID>, capturedAt: ContinuousClock.Instant?
    ) -> Bool {
        guard !claimedIDs.isEmpty else { return false }
        var changed = false
        for pid in registry.appOrder where pid != ownerPID {
            guard var app = registry.apps[pid] else { continue }
            let conflicts = claimedIDs.filter { id in
                if let seat = app.windowsByID[id] { return seat.acceptsDisplayEvidence(capturedAt) }
                return app.shadowTabCgIDs.contains(id)
                    || app.windowsByID.values.contains { $0.priorTabWindowNumbers.contains(id) }
                    || subscriptions.subscribedElement(pid: pid, cgWindowID: id) != nil
            }
            guard !conflicts.isEmpty else { continue }
            if retireCGIDs(conflicts, from: &app, keepingSubscriptionsIn: cgIDs) { changed = true }
            registry.commitSeats(app)
            registry.clearDestructions(pid: pid, ids: conflicts)
            events?.invalidateEventReads(pid: pid)
            readScheduler.cancelPeriodicRead(pid)
        }
        return changed
    }

    @discardableResult
    func reconcileSeats(
        pid: pid_t,
        cgSnapshot: AppTrackerCGWindowSnapshot,
        now: Date,
        preloadedEligible: [AXWindowSnapshot],
        preloadedReadOutcome: InventoryAXReadOutcome? = nil,
        rawAXCgIDs: Set<CGWindowID>? = nil,
        rawAXWindows: [AXWindowSnapshot]? = nil,
        absenceEvidence: [CGWindowID: AbsentSeatProbeEvidence] = [:],
        displayReadStartedAt: ContinuousClock.Instant? = nil
    ) -> Bool {
        guard var app = registry.apps[pid] else { return false }
        let before = seatSignature(app)
        let batch = WindowObservationBatch(app: app, eligible: preloadedEligible, rawWindows: rawAXWindows,
                                           rawIDs: rawAXCgIDs, startedAt: displayReadStartedAt)
        let ownership = WindowOwnership(app: app, batch: batch, capture: cgSnapshot,
            destroyed: (registry.destroyedWindows[pid] ?? [:]).mapValues(\.element)) { id in
            registry.appOrder.contains { $0 != pid && registry.apps[$0]?.windowsByID[id] != nil }
        }
        let movedOwnership = applyOwnership(ownership, to: &app, capture: cgSnapshot)
        if preloadedReadOutcome == .unread {
            gates.markUnread(pid)
            let visibleDestroyedSeat = ownership.destroyed.contains {
                publication.snapshot.windows[WindowID(rawValue: "cgw-\($0)")]?.pid == pid
            }
            return visibleDestroyedSeat || movedOwnership || seatSignature(app) != before
        }
        let shadowPool = app.shadowTabCgIDs
        let bindings = WindowBindingResolver.resolve(app: app, batch: batch, capture: cgSnapshot,
            excluded: ownership.excluded, contested: ownership.contested, destroyed: ownership.destroyed)
        applyBindings(bindings, to: &app, ownership: ownership, capture: cgSnapshot)
        var context = WindowSeatContext(capture: cgSnapshot, liveIDs: ownership.liveIDs, destroyedIDs: ownership.destroyed,
            displayTable: attribution.displayTable, observedAt: now, uptime: source.uptimeProvider(),
            probesEnabled: source.absentSeatReleaseEnabled, evidence: absenceEvidence)
        for id in app.windowOrder where bindings.byID[id] == nil {
            context.handles[id] = subscriptions.subscribedElement(pid: pid, cgWindowID: id)
        }
        let plan = WindowSeatPlan(app: app, batch: batch, bindings: bindings,
                                  context: context, tokens: tokens)
        applyPlan(plan, to: &app, batch: batch, bindings: bindings, ownership: ownership, capture: cgSnapshot)
        let changed = plan.actionTargetChanged || movedOwnership || seatSignature(app) != before
        gates.record(.init(
            lastCGIDs: ownership.processIDs,
            lastFullReadUptime: source.uptimeProvider(),
            dirty: false,
            lastReadWasUnread: false,
            lastRoundChanged: changed || app.shadowTabCgIDs != shadowPool,
            lastSeatOnScreenIDs: Set(plan.order).intersection(cgSnapshot.onScreenWindowIDs)
        ), for: pid)
        return changed
    }

    private func applyOwnership(_ ownership: WindowOwnership, to app: inout AppEntry,
                                capture: AppTrackerCGWindowSnapshot) -> Bool {
        let pid = app.pid
        retireCGIDs(ownership.retired, from: &app, keepingSubscriptionsIn: ownership.subscriptionIDs)
        registry.commitSeats(app)
        if let destroyed = registry.destroyedWindows[pid], destroyed.count != ownership.destroyed.count {
            registry.retainDestructions(pid: pid) { ownership.destroyed.contains($0) }
        }
        return retireConflictingOwners(claimedIDs: ownership.claims, ownerPID: pid,
                                      cgIDs: capture.allWindowIDs, capturedAt: capture.capturedAt)
    }

    private func applyBindings(_ bindings: WindowBindings, to app: inout AppEntry,
                               ownership: WindowOwnership, capture: AppTrackerCGWindowSnapshot) {
        let pid = app.pid
        let reboundWindowIDs = bindings.rebindings
        if !reboundWindowIDs.isEmpty {
            for (oldID, newID) in reboundWindowIDs {
                guard var seat = app.windowsByID.removeValue(forKey: oldID) else { continue }
                seat.cgWindowID = newID
                app.windowsByID[newID] = seat
                elementCache.remove(pid: pid, cgWindowID: oldID)
                attribution.discardPending(oldID)
            }
            app.windowOrder = app.windowOrder.map { reboundWindowIDs[$0] ?? $0 }
            for id in app.windowOrder { app.windowsByID[id]?.priorTabWindowNumbers.subtract(reboundWindowIDs.keys) }
        }

        for (id, window) in bindings.byID { elementCache.store(pid: pid, cgWindowID: id, element: window.element) }
        for (id, window) in bindings.held { elementCache.store(pid: pid, cgWindowID: id, element: window.element) }
        if !capture.captureFailed {
            let retained = ownership.liveIDs.union(bindings.byID.keys).union(bindings.held.keys).union(bindings.protectedIDs)
            elementCache.retain(pid: pid, liveCGWindowIDs: retained)
        }
    }

    private func applyPlan(_ plan: WindowSeatPlan, to app: inout AppEntry, batch: WindowObservationBatch,
                           bindings: WindowBindings, ownership: WindowOwnership, capture cgSnapshot: AppTrackerCGWindowSnapshot) {
        let pid = app.pid
        let newOrder = plan.order
        var newByID = plan.windows
        for id in newOrder {
            guard var seat = newByID[id] else { continue }
            if let previous = app.windowsByID[id], previous.token == seat.token,
               previous.actionTarget?.id == seat.actionTarget?.id {
                seat.borderlessFullscreenFrame = previous.borderlessFullscreenFrame
                seat.borderlessFullscreenSampleAt = previous.borderlessFullscreenSampleAt
            }
            if seat.isMinimized || app.isHidden {
                seat.displayOverlap = nil
                seat.borderlessFullscreenFrame = nil
            } else if !cgSnapshot.captureFailed {
                let visible = cgSnapshot.hasVisibleRoot(id, pid: pid) && !cgSnapshot.belowNormalLayerWindowIDs.contains(id)
                let bounds = visible ? cgSnapshot.boundsByWindowID[id] : nil
                _ = attribution.updateBorderlessFullscreen(in: &seat, frame: bounds, at: cgSnapshot.capturedAt)
                if let bounds, let time = cgSnapshot.capturedAt, attribution.isInCurrentOverlapEpoch(time),
                   seat.acceptsDisplayEvidence(time), attribution.matchesExactSource(bounds, seat: seat) {
                    attribution.recordExactFrame(bounds, at: time, on: &seat)
                }
            }
            newByID[id] = seat
        }
        for subscription in plan.subscriptions {
            subscriptions.subscribeWindow(pid: pid, element: subscription.element, cgWindowID: subscription.id)
        }

        if !cgSnapshot.captureFailed {
            let observedIDs = bindings.rawIDs ?? Set(bindings.byID.keys)
            if !observedIDs.isEmpty || ownership.processIDs.isEmpty {
                app.shadowTabCgIDs.formIntersection(ownership.processIDs)
                for (id, window) in batch.observedByID where !window.isMinimized { app.shadowTabCgIDs.remove(id) }
                app.shadowTabCgIDs.formUnion(ownership.processIDs.subtracting(observedIDs).subtracting(newOrder))
                app.shadowTabCgIDs.subtract(ownership.roots)
                app.shadowTabCgIDs.subtract(ownership.excluded)
                app.shadowTabCgIDs.subtract(bindings.rebindings.keys)
            }
            subscriptions.retain(pid, keep: ownership.liveIDs.union(newOrder).union(bindings.byID.keys)
                .subtracting(ownership.excluded).subtracting(bindings.rebindings.keys))
            registry.retainDestructions(pid: pid) { ownership.liveIDs.contains($0) || batch.observedByID[$0] != nil }
        }
        let previousWindows = app.windowsByID
        for id in app.windowOrder where attribution.hasPendingEvidence(for: id, pid: pid) {
            if newByID[id]?.isMinimized != false || newByID[id]?.actionTarget?.id != previousWindows[id]?.actionTarget?.id {
                attribution.discardPending(id)
            }
        }
        app.windowOrder = newOrder
        app.windowsByID = newByID
        registry.commitSeats(app)
        if focusTracker.requiresSystemRefresh(pid: pid, previous: previousWindows, current: newByID) {
            focusReads.requestSystemFocusedWindowRead(invalidate: false)
        }
    }

    private struct PublishedSeat: Equatable {
        let windowID: CGWindowID
        let token: String?
        let title: String?
        let isMinimized: Bool
        let isFocused: Bool
        let displayUUID: String?
        let borderlessFullscreenFrame: CGRect?
        let displayOverlap: WindowDisplayOverlap?
        let isRecheckingDisplayOverlap: Bool
    }

    private func seatSignature(_ app: AppEntry) -> [PublishedSeat] {
        app.windowOrder.map { id in
            let seat = app.windowsByID[id]
            return PublishedSeat(windowID: id, token: seat?.token, title: seat?.title,
                isMinimized: seat?.isMinimized == true, isFocused: seat?.isFocused == true, displayUUID: seat?.displayUUID,
                borderlessFullscreenFrame: seat?.borderlessFullscreenFrame, displayOverlap: seat?.displayOverlap,
                isRecheckingDisplayOverlap: seat?.isRecheckingDisplayOverlap == true)
        }
    }
}
