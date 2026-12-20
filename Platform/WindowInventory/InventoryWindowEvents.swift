import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryWindowEvents {
    private let attribution: InventoryDisplayEvidence
    private let elementCache: AXElementCache
    private let events: InventoryEventReads
    private let finder: InventoryFinderRetries
    private let focusTracker: WindowFocusTracker
    private let gates: InventoryPeriodicGates
    private let launches: InventoryLaunchObservations
    private let overlap: InventoryOverlapRecovery
    private let probes: InventoryAbsenceProbes
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let seats: InventorySeatReconciliation
    private let source: InventorySources
    private let spaceInvalidations: PassthroughSubject<CGWindowID, Never>

    init(attribution: InventoryDisplayEvidence, elementCache: AXElementCache,
         events: InventoryEventReads, finder: InventoryFinderRetries, focusTracker: WindowFocusTracker,
         gates: InventoryPeriodicGates, launches: InventoryLaunchObservations,
         overlap: InventoryOverlapRecovery, probes: InventoryAbsenceProbes,
         publication: InventoryPublication, readScheduler: InventoryReadScheduler,
         registry: InventoryProcesses, seats: InventorySeatReconciliation, source: InventorySources,
         spaceInvalidations: PassthroughSubject<CGWindowID, Never>) {
        self.attribution = attribution
        self.elementCache = elementCache
        self.events = events
        self.finder = finder
        self.focusTracker = focusTracker
        self.gates = gates
        self.launches = launches
        self.overlap = overlap
        self.probes = probes
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.seats = seats
        self.source = source
        self.spaceInvalidations = spaceInvalidations
    }

    func handleWindowCreated(pid: pid_t, element: AXElementKey) {
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        let isFinder = FinderWindowRules.isFinder(bundleIdentifier: registry.apps[pid]?.bundleIdentifier)
        if isFinder {
            if let pending = readScheduler.pending(pid), !pending.isSuperseded,
               pending.intent.createdElements.contains(element) { return }
            if finder.contains(element, pid: pid) { return }
        }
        let isLaunchCreation = !isFinder && launches.launchObservations[pid]?.admittedFirstWindow == false
        events.scheduleEventRead(pid: pid, intent: EventReadIntent(source: .windowCreated, requestsInventory: !isLaunchCreation,
            createdElements: [element], prioritizesCreationRead: isLaunchCreation))
    }

    func handleWindowDestroyed(pid: pid_t, cgWindowID: CGWindowID, element: AXUIElement?) {
        guard registry.apps[pid] != nil else { return }
        attribution.discardPending(cgWindowID)
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        events.invalidateEventReads(pid: pid)
        if let focus = focusTracker.confirmation(for: pid), focus.windowID == cgWindowID,
           element == nil || focus.element == element.map(AXElementKey.init(e:)) {
            focusTracker.record(nil, for: pid)
            registry.updateSeat(pid: pid, id: cgWindowID) { $0.isFocused = false }
        }
        registry.recordDestruction(pid: pid, id: cgWindowID, element: element)
        seats.purgeFromSeatHistories(cgWindowID)
        elementCache.remove(pid: pid, cgWindowID: cgWindowID)
        spaceInvalidations.send(cgWindowID)
        events.scheduleEventRead(pid: pid, source: .windowDestroyed)
    }

    func handleWindowMinimized(pid: pid_t, cgWindowID: CGWindowID) {
        focusTracker.invalidate(pid, at: source.uptimeProvider())
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        events.invalidateEventReads(pid: pid)
        registry.updateSeat(pid: pid, id: cgWindowID) { $0.invalidateDisplayEvidence(at: .now) }
        attribution.discardPending(cgWindowID)
        registry.updateSeat(pid: pid, id: cgWindowID) {
            $0.isMinimized = true
            $0.isFocused = false
        }
        publication.rebuildSnapshot()
        spaceInvalidations.send(cgWindowID)
    }

    func handleWindowDeminiaturized(pid: pid_t, cgWindowID: CGWindowID) {
        recordWindowDeminiaturized(pid: pid, cgWindowID: cgWindowID)
        publication.rebuildSnapshot()
        spaceInvalidations.send(cgWindowID)
    }

    func recordWindowDeminiaturized(pid: pid_t, cgWindowID: CGWindowID) {
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        events.invalidateEventReads(pid: pid)
        registry.updateSeat(pid: pid, id: cgWindowID) {
            $0.displayEvidenceInvalidatedAt = ContinuousClock.now
            $0.isMinimized = false
        }
        overlap.scheduleOverlapCapture(pid: pid, id: cgWindowID)
    }

    func handleTitleChanged(pid: pid_t, cgWindowID: CGWindowID) {
        gates.markReconcileGateDirty(pid: pid)
        events.scheduleEventRead(pid: pid, source: .titleChanged)
    }
}
