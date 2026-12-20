import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventorySubscriptions {
    private let launches: InventoryLaunchObservations
    private let registry: InventoryProcesses
    private let work: AsyncWorkScope
    weak var events: InventoryEventReads?
    weak var focusReads: InventoryFocusReads?
    weak var windowEvents: InventoryWindowEvents?

    init(launches: InventoryLaunchObservations, registry: InventoryProcesses, work: AsyncWorkScope) {
        self.launches = launches
        self.registry = registry
        self.work = work
    }

    private var observers: [pid_t: AppWindowObserver] = [:]

    private var retryCandidates: [WindowSubscriptionRetryCandidate<AXElementKey>] = []
    private var retryFlushScheduled = false

    #if DESKMOTE_TEST
    var observerActiveOverridesForTesting: [pid_t: Bool] = [:]
    #endif

    #if DESKMOTE_TEST
    var subscribedElementOverridesForTesting: [pid_t: [CGWindowID: (element: AXUIElement, instanceID: UInt64)]] = [:]
    #endif

    func subscribedElement(pid: pid_t, cgWindowID: CGWindowID) -> (element: AXUIElement, instanceID: UInt64)? {
        #if DESKMOTE_TEST
        if let overrides = subscribedElementOverridesForTesting[pid] { return overrides[cgWindowID] }
        #endif
        return observers[pid]?.windows.subscribedElement(cgWindowID: cgWindowID)
    }

    func start(_ pid: pid_t) { observers[pid]?.start() }

    func startAll() {
        for observer in observers.values { observer.start() }
    }

    func retire(_ pid: pid_t) {
        observers.removeValue(forKey: pid)?.stop()
    }

    func retain(_ pid: pid_t, keep ids: Set<CGWindowID>) {
        observers[pid]?.windows.retainSubscriptions(keep: ids)
    }

    func observeWindows(_ observer: AppWindowObserver) {
        let pid = observer.pid
        guard registry.apps[pid] != nil, observers[pid] == nil else { return }
        if launches.launchObservations[pid] != nil {
            observer.onWindowCreationReady = { [weak self] pid in
                guard let self, self.launches.launchObservations[pid]?.admittedFirstWindow == false else { return }
                self.events?.scheduleEventRead(pid: pid, source: .initialEnumeration)
            }
        }
        observer.onWindowCreated = { [weak self] pid, element in self?.windowEvents?.handleWindowCreated(pid: pid, element: element) }
        observer.onWindowDestroyed = { [weak self] pid, cgID, element in
            self?.windowEvents?.handleWindowDestroyed(pid: pid, cgWindowID: cgID, element: element)
        }
        observer.onWindowMinimized = { [weak self] pid, cgID in self?.windowEvents?.handleWindowMinimized(pid: pid, cgWindowID: cgID) }
        observer.onWindowDeminiaturized = { [weak self] pid, cgID in self?.windowEvents?.handleWindowDeminiaturized(pid: pid, cgWindowID: cgID) }
        observer.onFocusedWindowChanged = { [weak self] pid in self?.focusReads?.handleFocusedWindowChanged(pid: pid) }
        observer.onTitleChanged = { [weak self] pid, cgID in self?.windowEvents?.handleTitleChanged(pid: pid, cgWindowID: cgID) }
        observers[pid] = observer
        observer.start()
    }

    func subscribeWindow(
        pid: pid_t,
        element: AXUIElement,
        cgWindowID: CGWindowID
    ) {
        guard let observer = observers[pid] else { return }
        switch observer.windows.registerWindow(element, cgWindowID: cgWindowID) {
        case .none:
            return
        case .scheduled:
            return
        case .retryDue(let candidate):
            retryCandidates.append(candidate)
            guard !retryFlushScheduled else { return }
            retryFlushScheduled = true
            let generation = work.generation
            DispatchQueue.main.async { [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.flushRetryCandidates()
            }
        }
    }

    private func flushRetryCandidates() {
        retryFlushScheduled = false
        let candidates = retryCandidates
        retryCandidates.removeAll()
        guard !candidates.isEmpty else { return }
        let observers = self.observers
        let choice = WindowSubscriptionRetryScheduler.pick(candidates) { candidate in
            observers[candidate.pid]?.windows.isRetryValid(candidate) ?? false
        }
        guard let picked = choice.picked, let observer = observers[picked.pid] else { return }
        observer.windows.performRetry(picked)
    }

    func allSeatsSubscribed(pid: pid_t, app: AppEntry) -> Bool {
        guard let observer = observers[pid], observer.isActive else { return true }
        return app.windowOrder.allSatisfy { observer.windows.isCovered(cgWindowID: $0) }
    }

    func observerActive(pid: pid_t) -> Bool {
        #if DESKMOTE_TEST
        if let override = observerActiveOverridesForTesting[pid] { return override }
        #endif
        return observers[pid]?.isActive ?? false
    }

    func stop() {
        retryCandidates.removeAll()
        retryFlushScheduled = false
        for obs in observers.values { obs.stop() }
        observers.removeAll()
    }
}

@MainActor
final class InventoryWorkspaceObservation {
    private let events: InventoryEventReads
    private let foregroundState: InventoryForeground
    private let launching: InventoryApplicationEvents
    private let overlap: InventoryOverlapRecovery
    private let periodic: InventoryPeriodicReads
    private let processLife: InventoryProcessLifecycle
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(events: InventoryEventReads, foregroundState: InventoryForeground,
         launching: InventoryApplicationEvents, overlap: InventoryOverlapRecovery,
         periodic: InventoryPeriodicReads, processLife: InventoryProcessLifecycle,
         source: InventorySources, work: AsyncWorkScope) {
        self.events = events
        self.foregroundState = foregroundState
        self.launching = launching
        self.overlap = overlap
        self.periodic = periodic
        self.processLife = processLife
        self.source = source
        self.work = work
    }

    private var workspaceObservers: [any NSObjectProtocol] = []

    var isObserving: Bool { !workspaceObservers.isEmpty }

    func subscribeWorkspaceNotifications() {
        guard workspaceObservers.isEmpty else { return }
        let generation = work.generation
        let nc = source.workspaceNotifications

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.work.isCurrent(generation) else { return }
                self.overlap.activeSpaceChanged()
            }
        })

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.launching.handleAppLaunched(app)
            }
        })

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.processLife.handleAppTerminated(pid: pid)
            }
        })

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didHideApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.launching.handleAppHidden(pid: pid)
            }
        })

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didUnhideApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.launching.handleAppUnhidden(pid: pid)
            }
        })

        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.foregroundState.cachedFrontmostPID = pid
                self.events.resumeDeferredInventoryEvents(processes: self.foregroundState.trackedFrontmostPIDs(pid))
                self.launching.handleAppActivated(app)
            }
        })
        workspaceObservers.append(nc.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.periodic.reconcile()
            }
        })
    }

    func stop() {
        for obs in workspaceObservers {
            source.workspaceNotifications.removeObserver(obs)
        }
        workspaceObservers.removeAll()
    }
}
