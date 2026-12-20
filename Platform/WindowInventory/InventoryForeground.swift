import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryForeground {
    private let focusTracker: WindowFocusTracker
    private let launches: InventoryLaunchObservations
    private let registry: InventoryProcesses
    private let source: InventorySources

    init(focusTracker: WindowFocusTracker, launches: InventoryLaunchObservations,
         registry: InventoryProcesses, source: InventorySources) {
        self.focusTracker = focusTracker
        self.launches = launches
        self.registry = registry
        self.source = source
    }

    var cachedFrontmostPID: pid_t? {
        didSet { observeFocusForeground(cachedFrontmostPID) }
    }

    func systemFocusFamily(frontmostPID: pid_t?) -> pid_t? {
        guard let frontmostPID else { return nil }
        if let binding = registry.ownerBindings[frontmostPID] { return binding.owner.identity.pid }
        return registry.ownerBindings.contains { registry.apps[$0.key] != nil && $0.value.owner.identity.pid == frontmostPID } ? frontmostPID : nil
    }

    func currentFrontmostPID() -> pid_t? {
        if source.frontmostCacheEnabled, let cached = cachedFrontmostPID { return cached }
        return sampleFocusForeground().pid
    }

    func sampleFocusForeground() -> FocusForeground {
        let pid = source.frontmostPIDProvider()
        if source.frontmostCacheEnabled { cachedFrontmostPID = pid }
        else { observeFocusForeground(pid) }
        return FocusForeground(pid: pid, revision: focusTracker.foregroundRevision)
    }

    func observeFocusForeground(_ pid: pid_t?) {
        guard pid != focusTracker.foregroundPID else { return }
        if let previous = focusTracker.foregroundPID, launches.launchObservations[previous]?.admittedFirstWindow == true {
            launches.finishLaunchObservation(pid: previous)
        }
        if let pid, focusTracker.foregroundPID != nil {
            for id in registry.apps[pid]?.windowOrder ?? [] { registry.updateSeat(pid: pid, id: id) { $0.isFocused = false } }
        }
        focusTracker.changeForeground(to: pid, at: source.uptimeProvider())
    }

    func trackedFrontmostPIDs(_ pid: pid_t) -> [pid_t] {
        var tracked = registry.apps[pid] == nil ? [] : [pid]
        for (helper, binding) in registry.ownerBindings
            where binding.owner.identity.pid == pid && registry.apps[helper] != nil && registry.applicationOwner(for: helper) != nil {
            tracked.append(helper)
        }
        return tracked
    }
}

@MainActor
final class InventoryFocusReads {
    private let focusTracker: WindowFocusTracker
    private let foregroundState: InventoryForeground
    private let gates: InventoryPeriodicGates
    private let launches: InventoryLaunchObservations
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let spaceInvalidations: PassthroughSubject<CGWindowID, Never>
    private let subscriptions: InventorySubscriptions
    private let work: AsyncWorkScope
    weak var events: InventoryEventReads?
    private let family: InventoryFamilyFocus
    weak var windowEvents: InventoryWindowEvents?

    init(focusTracker: WindowFocusTracker, foregroundState: InventoryForeground,
         gates: InventoryPeriodicGates, launches: InventoryLaunchObservations,
         processLife: InventoryProcessLifecycle, publication: InventoryPublication,
         registry: InventoryProcesses, source: InventorySources,
         spaceInvalidations: PassthroughSubject<CGWindowID, Never>,
         subscriptions: InventorySubscriptions, work: AsyncWorkScope) {
        self.focusTracker = focusTracker
        self.foregroundState = foregroundState
        self.gates = gates
        self.launches = launches
        self.processLife = processLife
        self.publication = publication
        self.registry = registry
        self.source = source
        self.spaceInvalidations = spaceInvalidations
        self.subscriptions = subscriptions
        self.work = work
        family = InventoryFamilyFocus(focusTracker: focusTracker, foregroundState: foregroundState,
                                      registry: registry, publication: publication, work: work)
        family.readLocal = { [weak self] pid, foreground in
            self?.requestFocusedWindowRead(pid: pid, refreshSystemFocus: false, foreground: foreground)
        }
    }

    func handleFocusedWindowChanged(pid: pid_t) {
        if registry.apps[pid] != nil { focusTracker.invalidate(pid, at: source.uptimeProvider()) }
        gates.markReconcileGateDirty(pid: pid)
        requestFocusedWindowRead(pid: pid)
    }

    func requestFocusedWindowRead(pid: pid_t, refreshSystemFocus: Bool = true,
                                          foreground: FocusForeground? = nil) {
        guard work.isActive, registry.apps[pid] != nil else { return }
        let wasForeground = focusTracker.foregroundPID == pid
        let foreground = foreground ?? focusForegroundForRead()
        if refreshSystemFocus {
            focusTracker.invalidateLocalWindow(for: pid)
            requestSystemFocusedWindowRead(foreground: foreground)
        }
        guard !wasForeground || foreground.pid == pid else { return }
        guard focusTracker.reserveLocalRead(pid) else { return }
        beginFocusedWindowRead(pid: pid, foreground: foreground)
    }

    private func beginFocusedWindowRead(pid: pid_t, foreground: FocusForeground) {
        guard let app = registry.apps[pid] else { return }
        let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
        guard processLife.canReadTrackedProcess(pid: pid, identity: identity) else { return }
        focusTracker.readLocal(identity: identity, foreground: foreground,
                               mutation: registry.mutationGenerations[pid, default: 0]) { [weak self] request, delivery in
            guard let self else { return }
            defer { self.launches.finishExhaustedLaunchFocus(pid: pid) }
            if case .superseded = delivery {
                self.beginFocusedWindowRead(pid: pid, foreground: self.focusForegroundForRead())
                return
            }
            guard case let .observed(result) = delivery else { return }
            guard self.registry.mutationGenerations[pid, default: 0] == request.mutationGeneration,
                  let app = self.registry.apps[pid],
                  app.processGeneration != nil,
                  app.processGeneration == self.registry.processGeneration(request.identity),
                  ScanAdmissionDecision.ProcessIdentity.matches(probed: request.identity,
                      current: self.registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)) else { return }
            let liveForeground = foreground.pid == pid && self.registry.ownerBindings[pid] != nil
                ? self.refreshFocusForeground() : nil
            let focused: CGWindowID?
            switch result.result {
            case let .window(id): focused = id
            case .none: focused = nil
            case .unread:
                return
            }
            if let focused, app.windowsByID[focused] == nil
                || result.windowElement.map({ app.windowsByID[focused]?.actionTarget?.element != $0 }) == true {
                self.events?.scheduleEventRead(pid: pid, source: .focusChanged)
            }
            let focusElement = result.windowElement ?? focused.flatMap { app.windowsByID[$0]?.actionTarget?.element }
            let previous = self.focusTracker.confirmation(for: pid)
            if let previous, previous.observedAt > result.observedAt,
               previous.windowID != focused || previous.element != focusElement { return }
            if liveForeground?.pid == pid, liveForeground?.revision == request.foregroundRevision,
               self.focusTracker.unreadRevision == request.foregroundRevision,
               self.registry.applicationOwner(for: pid) != nil {
                if let focused, let element = result.windowElement {
                    self.focusTracker.recordLocalWindow(ConfirmedFocusWindow(foregroundRevision: request.foregroundRevision,
                        identity: request.identity, windowID: focused, windowElement: element,
                        mutationGeneration: request.mutationGeneration))
                } else {
                    self.focusTracker.recordLocalWindow(nil)
                }
            }
            self.recordConfirmedFocus(pid: pid, windowID: focused, element: focusElement,
                                      observedAt: result.observedAt)
            self.publication.rebuildSnapshot(onScreenCGIDs: self.publication.lastOnScreenCGIDs, foreground: liveForeground)
            if let focused, let exact = result.windowElement, result.observedAt >= (previous?.observedAt ?? 0) {
                self.completeExactLaunchFocusIfPending(pid: pid, windowID: focused, element: exact,
                                                 observedAt: result.observedAt)
            }
        }
    }

    private func recordConfirmedFocus(pid: pid_t, windowID: CGWindowID?, element: AXElementKey?,
                                      observedAt: TimeInterval) {
        guard let app = registry.apps[pid] else { return }
        let timestamp = max(focusTracker.confirmation(for: pid)?.observedAt ?? 0, observedAt)
        focusTracker.record(ConfirmedFocus(observedAt: timestamp, windowID: windowID, element: element), for: pid)
        for id in app.windowOrder {
            registry.updateSeat(pid: pid, id: id) { seat in
                seat.isFocused = id == windowID && (element.map { seat.actionTarget?.element == $0 } ?? true)
            }
        }
    }

    func acceptRestoredWindowFocus(_ focus: WindowFocusConfirmation, target: WindowActionIdentity) {
        let pid = focus.pid
        guard work.isActive else { return }
        let foreground = source.frontmostPIDProvider()
        guard foreground == pid, focusTracker.accepts(focus) else { return }
        guard foregroundState.systemFocusFamily(frontmostPID: pid) == nil, target.pid == pid, let app = registry.apps[pid], !app.isHidden,
              let generation = target.processGeneration, app.processGeneration == generation,
              registry.processGeneration(registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)) == generation,
              let seat = app.windowsByID[focus.windowID], seat.actionTarget?.element == focus.element,
              registry.destroyedWindows[pid]?[focus.windowID] == nil,
              target.targetID == nil ? target.cgWindowID == focus.windowID : target.targetID == seat.actionTarget?.id else {
            return
        }
        if source.frontmostCacheEnabled { foregroundState.cachedFrontmostPID = pid }
        foregroundState.observeFocusForeground(pid)
        if seat.isMinimized { windowEvents?.recordWindowDeminiaturized(pid: pid, cgWindowID: focus.windowID) }
        recordConfirmedFocus(pid: pid, windowID: focus.windowID, element: focus.element, observedAt: focus.observedAt)
        publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs, foreground: .init(pid: pid, revision: focusTracker.foregroundRevision))
        if seat.isMinimized { spaceInvalidations.send(focus.windowID) }
    }

    func completeExactLaunchFocusIfPending(pid: pid_t, windowID: CGWindowID, element: AXElementKey,
                                                   observedAt: TimeInterval) {
        guard work.isActive, launches.launchObservations[pid] != nil else { return }
        let revision = focusTracker.revision(for: pid)
        let foregroundRevision = focusTracker.foregroundRevision
        guard focusForegroundForRead().pid == pid, revision == focusTracker.revision(for: pid),
              foregroundRevision == focusTracker.foregroundRevision, let confirmed = focusTracker.confirmation(for: pid),
              confirmed.observedAt == observedAt, confirmed.windowID == windowID, confirmed.element == element,
              launches.completeLaunchFocus(pid: pid, windowID: windowID, element: element) else { return }
    }

    func requestSystemFocusedWindowRead(invalidate: Bool = true, foreground: FocusForeground? = nil) {
        family.request(invalidate: invalidate, foreground: foreground)
    }

    func refreshFocusForeground() -> FocusForeground { family.refreshFocusForeground() }

    func focusForegroundForRead() -> FocusForeground {
        guard registry.ownerBindings.isEmpty else { return refreshFocusForeground() }
        let pid = foregroundState.currentFrontmostPID()
        return FocusForeground(pid: pid, revision: focusTracker.foregroundRevision)
    }

    func refreshFrontmostWindow() {
        guard work.isActive else { return }
        let foreground = refreshFocusForeground()
        guard let pid = foreground.pid else { return }
        let processes = foregroundState.trackedFrontmostPIDs(pid)
        events?.resumeDeferredInventoryEvents(processes: processes)
        requestSystemFocusedWindowRead(foreground: foreground)
        for tracked in processes {
            subscriptions.start(tracked)
            requestFocusedWindowRead(pid: tracked, refreshSystemFocus: false, foreground: foreground)
            events?.scheduleEventRead(pid: tracked, source: .frontmostRefresh)
        }
    }
}

@MainActor
private final class InventoryFamilyFocus {
    private let focusTracker: WindowFocusTracker
    private let foregroundState: InventoryForeground
    private let registry: InventoryProcesses
    private let publication: InventoryPublication
    private let work: AsyncWorkScope
    var readLocal: ((pid_t, FocusForeground) -> Void)?

    init(focusTracker: WindowFocusTracker, foregroundState: InventoryForeground,
         registry: InventoryProcesses, publication: InventoryPublication, work: AsyncWorkScope) {
        self.focusTracker = focusTracker
        self.foregroundState = foregroundState
        self.registry = registry
        self.publication = publication
        self.work = work
    }

    func request(invalidate: Bool, foreground: FocusForeground?) {
        guard work.isActive, !registry.ownerBindings.isEmpty else { return }
        let foreground = foreground ?? refreshFocusForeground()
        guard foregroundState.systemFocusFamily(frontmostPID: foreground.pid) != nil else { return }
        guard focusTracker.reserveSystemRead(invalidate: invalidate, onInvalidation: {
            publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs, foreground: foreground)
        }) else { return }
        beginSystemFocusedWindowRead(foreground: foreground)
    }

    private func beginSystemFocusedWindowRead(foreground: FocusForeground) {
        guard let frontmostPID = foreground.pid,
              let family = foregroundState.systemFocusFamily(frontmostPID: frontmostPID) else { return }
        let identities = Dictionary(uniqueKeysWithValues: registry.appOrder.compactMap { pid -> (pid_t, ScanAdmissionDecision.ProcessIdentity)? in
            guard let app = registry.apps[pid], pid == family || registry.applicationOwner(for: pid)?.pid == family else { return nil }
            let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
            guard app.processGeneration != nil, app.processGeneration == registry.processGeneration(identity) else { return nil }
            return (pid, identity)
        })
        focusTracker.readSystem(frontmostPID: frontmostPID, revision: foreground.revision, identities: identities,
                                mutations: registry.mutationGenerations) { [weak self] request, delivery in
            guard let self else { return }
            if case .superseded = delivery {
                self.beginSystemFocusedWindowRead(foreground: self.refreshFocusForeground())
                return
            }
            guard case let .observed(result) = delivery else { return }
            let foreground = self.refreshFocusForeground()
            guard foreground.pid == request.frontmostPID, foreground.revision == request.foregroundRevision else { return }
            var window: ConfirmedFocusWindow?
            if case let .window(pid, windowID) = result.result, let element = result.windowElement,
               let identity = request.identities[pid],
               self.registry.mutationGenerations[pid, default: 0] == request.mutationGenerations[pid, default: 0],
               let app = self.registry.apps[pid], app.processGeneration == self.registry.processGeneration(identity),
               ScanAdmissionDecision.ProcessIdentity.matches(probed: identity,
                   current: self.registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)) {
                window = ConfirmedFocusWindow(foregroundRevision: request.foregroundRevision,
                    identity: identity, windowID: windowID, windowElement: element,
                    mutationGeneration: request.mutationGenerations[pid, default: 0])
            }
            if case .unread = result.result {
                self.focusTracker.recordSystemWindow(nil, unread: true)
                let pid = request.frontmostPID
                if self.registry.applicationOwner(for: pid) != nil, !self.focusTracker.isReading(pid) {
                    self.readLocal?(pid, foreground)
                }
            } else {
                self.focusTracker.recordSystemWindow(window, unread: false)
            }
            self.publication.rebuildSnapshot(onScreenCGIDs: self.publication.lastOnScreenCGIDs, foreground: foreground)
        }
    }

    func refreshFocusForeground() -> FocusForeground {
        let previous = focusTracker.foregroundRevision
        let foreground = foregroundState.sampleFocusForeground()
        if foreground.revision != previous {
            publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs, foreground: foreground)
        }
        return foreground
    }

}
