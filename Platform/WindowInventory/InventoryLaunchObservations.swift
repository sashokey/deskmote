import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryLaunchObservations {
    private let focusTracker: WindowFocusTracker
    private let registry: InventoryProcesses
    private let source: InventorySources
    weak var events: InventoryEventReads?

    init(focusTracker: WindowFocusTracker, registry: InventoryProcesses, source: InventorySources) {
        self.focusTracker = focusTracker
        self.registry = registry
        self.source = source
    }

    struct LaunchObservation {
        let identity: ScanAdmissionDecision.ProcessIdentity
        var receivedLaunch = false
        var admittedFirstWindow = false
        var retries: [UUID: Task<Void, Never>] = [:]
    }
    private(set) var launchObservations: [pid_t: LaunchObservation] = [:]

    func awaitFirstWindow(_ identity: ScanAdmissionDecision.ProcessIdentity) {
        launchObservations[identity.pid] = LaunchObservation(identity: identity)
    }

    func receiveLaunch(_ identity: ScanAdmissionDecision.ProcessIdentity) -> Bool {
        guard let observation = launchObservations[identity.pid], observation.identity == identity,
              !observation.receivedLaunch else { return false }
        launchObservations[identity.pid]?.receivedLaunch = true
        return true
    }

    func trackRetry(_ task: Task<Void, Never>?, id: UUID, pid: pid_t) {
        launchObservations[pid]?.retries[id] = task
    }

    func finishRetry(id: UUID, pid: pid_t) {
        launchObservations[pid]?.retries.removeValue(forKey: id)
    }

    func reset() { launchObservations.removeAll() }

    func finishLaunchObservation(pid: pid_t) {
        guard let launch = launchObservations.removeValue(forKey: pid) else { return }
        for retry in launch.retries.values { retry.cancel() }
    }

    func recordLaunchWindowAdmission(pid: pid_t) {
        guard let launch = launchObservations[pid], !launch.admittedFirstWindow,
              registry.apps[pid]?.windowOrder.isEmpty == false else { return }
        guard source.frontmostPIDProvider() == pid else {
            finishLaunchObservation(pid: pid)
            return
        }
        launchObservations[pid]?.admittedFirstWindow = true
    }

    func completeLaunchFocus(pid: pid_t, windowID: CGWindowID, element: AXElementKey) -> Bool {
        guard let launch = launchObservations[pid], launch.receivedLaunch, launch.admittedFirstWindow,
              source.frontmostPIDProvider() == pid,
              let app = registry.apps[pid], app.processGeneration == registry.processGeneration(launch.identity), !app.isHidden,
              let seat = app.windowsByID[windowID], seat.isFocused, !seat.isMinimized,
              seat.actionTarget?.element == element, registry.destroyedWindows[pid]?[windowID] == nil else { return false }
        finishLaunchObservation(pid: pid)
        return true
    }

    func finishExhaustedLaunchFocus(pid: pid_t) {
        guard let launch = launchObservations[pid], launch.receivedLaunch, launch.admittedFirstWindow, launch.retries.isEmpty,
              !focusTracker.isReading(pid), events?.hasActiveInventoryRead(pid: pid) == false else { return }
        finishLaunchObservation(pid: pid)
    }
}

@MainActor
final class InventoryApplicationEvents {
    private let admission: InventoryAdmission
    private let attribution: InventoryDisplayEvidence
    private let eligibility: InventoryEligibility
    private let events: InventoryEventReads
    private let focusReads: InventoryFocusReads
    private let gates: InventoryPeriodicGates
    private let launches: InventoryLaunchObservations
    private let overlap: InventoryOverlapRecovery
    private let probes: InventoryAbsenceProbes
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let scanState: InventoryDiscoveryCache
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions
    private let work: AsyncWorkScope

    init(admission: InventoryAdmission, attribution: InventoryDisplayEvidence,
         eligibility: InventoryEligibility, events: InventoryEventReads,
         focusReads: InventoryFocusReads, gates: InventoryPeriodicGates,
         launches: InventoryLaunchObservations, overlap: InventoryOverlapRecovery,
         probes: InventoryAbsenceProbes, processLife: InventoryProcessLifecycle,
         publication: InventoryPublication, registry: InventoryProcesses,
         scanState: InventoryDiscoveryCache, source: InventorySources,
         subscriptions: InventorySubscriptions, work: AsyncWorkScope) {
        self.admission = admission
        self.attribution = attribution
        self.eligibility = eligibility
        self.events = events
        self.focusReads = focusReads
        self.gates = gates
        self.launches = launches
        self.overlap = overlap
        self.probes = probes
        self.processLife = processLife
        self.publication = publication
        self.registry = registry
        self.scanState = scanState
        self.source = source
        self.subscriptions = subscriptions
        self.work = work
    }

    func handleAppLaunched(_ app: NSRunningApplication) {
        guard eligibility.isWindowCandidate(app) else { return }
        let pid = app.processIdentifier
        scanState.invalidate(pid)
        if FinderWindowRules.isFinder(bundleIdentifier: app.bundleIdentifier) {
            if let stalePID = registry.appOrder.first(where: {
                FinderWindowRules.isFinder(bundleIdentifier: registry.apps[$0]?.bundleIdentifier)
            }), stalePID != app.processIdentifier {
                processLife.removeTrackedProcess(pid: stalePID)
            }
            processLife.addApp(app, enumerateImmediately: true)
            publication.rebuildSnapshot()
            return
        }
        let application = eligibility.eligibilityApplication(for: app)
        guard application.activationPolicy == .regular, application.canOwnTaskbarWindows else {
            admission.scheduleRetryAdmission(app: app, delays: source.launchRetryDelays)
            return
        }
        guard !eligibility.isTerminatedForAdmission(app), source.processProvider.isAlive(pid: pid) else { return }
        let identity = registry.processIdentity(pid: pid, bundleID: application.bundleIdentifier)
        guard let generation = registry.processGeneration(identity) else { return }
        if let tracked = registry.apps[pid], tracked.processGeneration != generation || tracked.bundleIdentifier != identity.bundleID {
            processLife.removeTrackedProcess(pid: pid)
            publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs)
        }
        processLife.addApp(app, enumerateImmediately: false, expectedIdentity: identity, observeFirstWindow: true)
        guard launches.receiveLaunch(identity) else { return }
        let wait = source.waitForLaunchRetry
        for delay in source.launchRetryDelays {
            let id = UUID()
            let task = work.launch { [weak self] generation in
                do { try await wait(delay) }
                catch { return }
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.work.isCurrent(generation),
                          self.launches.launchObservations[pid]?.identity == identity else { return }
                    let live = self.registry.processIdentity(pid: pid, bundleID: identity.bundleID)
                    guard self.processLife.canReadTrackedProcess(pid: pid, identity: live), live == identity else { return }
                    self.launches.finishRetry(id: id, pid: pid)
                    self.subscriptions.start(pid)
                    self.scheduleLaunchProbe(pid: pid)
                }
            }
            launches.trackRetry(task, id: id, pid: pid)
        }
        scheduleLaunchProbe(pid: pid)
    }

    private func scheduleLaunchProbe(pid: pid_t) {
        guard let launch = launches.launchObservations[pid] else { return }
        if launch.admittedFirstWindow {
            let foreground = focusReads.refreshFocusForeground()
            guard foreground.pid == pid else {
                launches.finishLaunchObservation(pid: pid)
                return
            }
            focusReads.requestFocusedWindowRead(pid: pid, refreshSystemFocus: false, foreground: foreground)
            launches.finishExhaustedLaunchFocus(pid: pid)
            return
        }
        events.scheduleEventRead(pid: pid, intent: EventReadIntent(source: .initialEnumeration, launchProbe: true,
                                                            requestsInventory: false))
    }

    func handleAppActivated(_ app: NSRunningApplication) {
        let foreground = focusReads.focusForegroundForRead()
        defer { publication.rebuildSnapshot(foreground: foreground) }
        focusReads.requestSystemFocusedWindowRead(foreground: foreground)
        guard eligibility.isWindowCandidate(app) else { return }
        let pid = app.processIdentifier
        subscriptions.start(pid)
        if registry.apps[pid] != nil, registry.applicationOwner(for: pid) != nil {
            gates.markReconcileGateDirty(pid: pid)
            focusReads.requestFocusedWindowRead(pid: pid, refreshSystemFocus: false, foreground: foreground)
            return
        }
        for (pid, binding) in registry.ownerBindings where binding.owner.identity.pid == app.processIdentifier {
            if registry.applicationOwner(for: pid) != nil {
                focusReads.requestFocusedWindowRead(pid: pid, refreshSystemFocus: false, foreground: foreground)
            }
        }
        if !eligibility.isWindowApplication(app) {
            admission.scheduleRetryAdmission(app: app, delays: [0])
            return
        }
        guard registry.apps[app.processIdentifier] == nil else {
            gates.markReconcileGateDirty(pid: app.processIdentifier)
            focusReads.requestFocusedWindowRead(pid: app.processIdentifier, refreshSystemFocus: false, foreground: foreground)
            return
        }
        let observesFirstWindow = eligibility.eligibilityApplication(for: app).activationPolicy == .regular
            && !FinderWindowRules.isFinder(bundleIdentifier: app.bundleIdentifier)
        processLife.addApp(app, enumerateImmediately: true, observeFirstWindow: observesFirstWindow)
    }

    func handleAppHidden(pid: pid_t) {
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        attribution.clearPendingCGDisplayKeys(pid: pid)
        let changedAt = ContinuousClock.now
        for id in registry.apps[pid]?.windowOrder ?? [] {
            registry.updateSeat(pid: pid, id: id) { $0.invalidateDisplayEvidence(at: changedAt) }
        }
        registry.setHidden(true, pid: pid)
        publication.rebuildSnapshot()
    }

    func handleAppUnhidden(pid: pid_t) {
        gates.markReconcileGateDirty(pid: pid)
        probes.clearFirstHiddenMarks(pid: pid)
        registry.setHidden(false, pid: pid)
        publication.rebuildSnapshot()
        for id in registry.apps[pid]?.windowOrder ?? [] { overlap.scheduleOverlapCapture(pid: pid, id: id) }
    }
}
