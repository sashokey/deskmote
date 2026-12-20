import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryProcessLifecycle {
    private let attribution: InventoryDisplayEvidence
    private let captures: InventoryCaptureCache
    private let elementCache: AXElementCache
    private let eligibility: InventoryEligibility
    private let focusTracker: WindowFocusTracker
    private let gates: InventoryPeriodicGates
    private let launches: InventoryLaunchObservations
    private let probes: InventoryAbsenceProbes
    private let publication: InventoryPublication
    private let readScheduler: InventoryReadScheduler
    private let registry: InventoryProcesses
    private let scanState: InventoryDiscoveryCache
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions
    weak var events: InventoryEventReads?
    weak var finder: InventoryFinderRetries?
    weak var focusReads: InventoryFocusReads?

    init(attribution: InventoryDisplayEvidence, captures: InventoryCaptureCache,
         elementCache: AXElementCache, eligibility: InventoryEligibility,
         focusTracker: WindowFocusTracker, gates: InventoryPeriodicGates,
         launches: InventoryLaunchObservations, probes: InventoryAbsenceProbes,
         publication: InventoryPublication, readScheduler: InventoryReadScheduler,
         registry: InventoryProcesses, scanState: InventoryDiscoveryCache, source: InventorySources,
         subscriptions: InventorySubscriptions) {
        self.attribution = attribution
        self.captures = captures
        self.elementCache = elementCache
        self.eligibility = eligibility
        self.focusTracker = focusTracker
        self.gates = gates
        self.launches = launches
        self.probes = probes
        self.publication = publication
        self.readScheduler = readScheduler
        self.registry = registry
        self.scanState = scanState
        self.source = source
        self.subscriptions = subscriptions
    }

    func handleAppTerminated(pid: pid_t) {
        let helpers = registry.ownerBindings.filter { $0.value.owner.identity.pid == pid }.map(\.key)
        for helper in helpers { removeTrackedProcess(pid: helper) }
        removeTrackedProcess(pid: pid)
        publication.rebuildSnapshot()
    }

    func retireInvalidProcesses() -> Bool {
        var changed = false
        var deadPIDs: Set<pid_t> = []
        for pid in registry.appOrder {
            if !source.processProvider.isAlive(pid: pid) {
                deadPIDs.insert(pid)
            }
        }
        var hostStates: [pid_t: (alive: Bool, generation: ProcessGeneration?)] = [:]
        for (helper, binding) in registry.ownerBindings where registry.apps[helper] != nil && !deadPIDs.contains(helper) {
            let host = binding.owner.identity
            let state: (alive: Bool, generation: ProcessGeneration?)
            if let cached = hostStates[host.pid] {
                state = cached
            } else {
                let alive = !deadPIDs.contains(host.pid) && source.processProvider.isAlive(pid: host.pid)
                let current = alive ? registry.processGeneration(registry.processIdentity(pid: host.pid, bundleID: host.bundleID)) : nil
                state = (alive, current)
                hostStates[host.pid] = state
            }
            if !state.alive {
                deadPIDs.insert(helper)
            } else if let expected = registry.processGeneration(host), let current = state.generation {
                if expected != current {
                    deadPIDs.insert(helper)
                } else if publication.unprojectedHelperPIDs.contains(helper), registry.applicationOwner(for: helper) != nil {
                    changed = true
                }
            }
        }
        for pid in registry.appOrder where deadPIDs.contains(pid) {
            removeTrackedProcess(pid: pid)
            changed = true
        }
        return changed
    }

    func removeTrackedProcess(pid: pid_t) {
        captures.invalidate()
        attribution.clearPendingCGDisplayKeys(pid: pid)
        subscriptions.retire(pid)
        launches.finishLaunchObservation(pid: pid)
        registry.retire(pid)
        readScheduler.retire(pid)
        finder?.cancelFinderCreationRetry(pid: pid)
        focusTracker.retire(pid)
        registry.retireReads(pid)
        gates.retire(pid)
        probes.cancelAbsenceProbeTimer(pid: pid)
        scanState.forget(pid)
        elementCache.removeAll(pid: pid)
        #if DESKMOTE_TEST
        subscriptions.observerActiveOverridesForTesting.removeValue(forKey: pid)
        subscriptions.subscribedElementOverridesForTesting.removeValue(forKey: pid)
        #endif
    }

    @discardableResult
    func addApp(
        _ app: NSRunningApplication,
        enumerateImmediately: Bool,
        expectedIdentity: ScanAdmissionDecision.ProcessIdentity? = nil,
        observeFirstWindow: Bool = false
    ) -> Bool {
        let pid = app.processIdentifier
        guard registry.apps[pid] == nil, eligibility.isWindowApplication(app) else { return false }
        let application = eligibility.eligibilityApplication(for: app)
        let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
        guard let generation = registry.processGeneration(identity), expectedIdentity.map({ $0 == identity }) ?? true else { return false }
        captures.invalidate()

        registry.register(AppEntry(
            pid: pid,
            bundleIdentifier: application.bundleIdentifier,
            appName: application.appName,
            activationPolicy: application.activationPolicy,
            executablePath: application.executablePath,
            windowsByID: [:],
            windowOrder: [],
            isHidden: app.isHidden,
            applicationOrigin: ApplicationOrigin(bundleURL: app.bundleURL),
            processGeneration: generation
        ))
        if observeFirstWindow { launches.awaitFirstWindow(identity) }
        registry.invalidateReads(pid)
        scanState.forget(pid)
        focusReads?.requestSystemFocusedWindowRead()

        subscriptions.observeWindows(source.makeWindowObserver(pid))

        if enumerateImmediately {
            events?.scheduleEventRead(pid: pid, source: .initialEnumeration)
        }
        return true
    }

    func canReadTrackedProcess(pid: pid_t, identity: ScanAdmissionDecision.ProcessIdentity) -> Bool {
        guard let expected = registry.apps[pid]?.processGeneration, let current = registry.processGeneration(identity) else { return false }
        guard expected == current else {
            removeTrackedProcess(pid: pid)
            publication.rebuildSnapshot(onScreenCGIDs: publication.lastOnScreenCGIDs)
            return false
        }
        return true
    }
}

@MainActor
final class InventoryAdmission {
    private let eligibility: InventoryEligibility
    private let events: InventoryEventReads
    private let history: InventoryCaptureHistory
    private let processLife: InventoryProcessLifecycle
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let seats: InventorySeatReconciliation
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(eligibility: InventoryEligibility, events: InventoryEventReads,
         history: InventoryCaptureHistory, processLife: InventoryProcessLifecycle,
         publication: InventoryPublication, registry: InventoryProcesses,
         seats: InventorySeatReconciliation, source: InventorySources, work: AsyncWorkScope) {
        self.eligibility = eligibility
        self.events = events
        self.history = history
        self.processLife = processLife
        self.publication = publication
        self.registry = registry
        self.seats = seats
        self.source = source
        self.work = work
    }

    func seedRunningApps() {
        guard work.isActive else { return }
        let messagingTimeout: TimeInterval = 0.1
        let candidates = eligibility.runningApplications.filter(eligibility.isWindowCandidate).map {
            (identity: registry.processIdentity(pid: $0.processIdentifier, bundleID: $0.bundleIdentifier),
             requiresOwner: !eligibility.eligibilityApplication(for: $0).canOwnTaskbarWindows)
        }
        let reader = self.source.reader
        let processProvider = self.source.processProvider
        let embeddedPIDs = Set(candidates.filter(\.requiresOwner).map { $0.identity.pid })
        work.launch { [weak self] generation in
            let ownerCancellation = OperationCancellation()
            guard let owners = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: ownerCancellation, operation: {
                processProvider.applicationOwners(for: embeddedPIDs, cancellation: ownerCancellation)
            }) else { return }
            var results: [ApplicationProbe] = []
            for candidate in candidates {
                guard !Task.isCancelled else { return }
                let cancellation = OperationCancellation()
                guard let result = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                    InventoryEligibility.probeApplication(candidate.identity, requiresOwner: candidate.requiresOwner,
                        owner: owners[candidate.identity.pid], reader: reader, timeout: messagingTimeout, cancellation: cancellation)
                }) else { return }
                results.append(result)
            }
            let probed = results
            await MainActor.run {
                guard let self, self.work.isCurrent(generation) else { return }
                self.completeSeed(probed, messagingTimeout: messagingTimeout)
            }
        }
    }

    private func completeSeed(
        _ probed: [ApplicationProbe],
        messagingTimeout: TimeInterval
    ) {
        let cgSnapshot = history.current(source.cgSnapshotProvider())
        for entry in probed {
            let pid = entry.identity.pid
            defer { registry.discardUntrackedOwner(pid) }
            registry.rememberOwner(entry)
            guard registry.apps[pid] == nil, let app = eligibility.applicationForAdmission(pid: pid),
                  eligibility.isWindowApplication(app), !eligibility.isTerminatedForAdmission(app),
                  ScanAdmissionDecision.ProcessIdentity.matches(probed: entry.identity,
                    current: registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)) else { continue }
            let bid = app.bundleIdentifier
            let eligibilityApplication = eligibility.eligibilityApplication(for: app)
            let result = entry.result
            let probedEligible: [AXWindowSnapshot]
            let inventoryReadOutcome: InventoryAXReadOutcome
            switch result {
            case .success(let snaps):
                probedEligible = snaps.filter {
                    eligibility.isEligible($0, application: eligibilityApplication, cgSnapshot: cgSnapshot)
                }
                inventoryReadOutcome = .success
            case .unread:
                probedEligible = []
                inventoryReadOutcome = .unread
            }

            guard FinderWindowRules.isFinder(bundleIdentifier: bid) || !probedEligible.isEmpty,
                  processLife.addApp(app, enumerateImmediately: false, expectedIdentity: entry.identity) else { continue }
            seats.reconcileSeats(
                pid: pid,
                cgSnapshot: cgSnapshot,
                now: Date(),
                preloadedEligible: probedEligible,
                preloadedReadOutcome: inventoryReadOutcome,
                rawAXWindows: result.isSuccess ? result.windowsOrEmpty : nil
            )
        }

        publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.onScreenWindowIDs)
    }

    func scheduleRetryAdmission(app: NSRunningApplication, delays: [TimeInterval]) {
        let pid = app.processIdentifier
        let identity = registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)
        guard registry.processGeneration(identity) != nil else { return }
        let reader = self.source.reader
        let processProvider = self.source.processProvider
        let requiresOwner = !eligibility.eligibilityApplication(for: app).canOwnTaskbarWindows
        for delay in delays {
            work.launch(after: delay) { [weak self] generation in
                let needsAdmission = await MainActor.run {
                    guard let self, self.work.isCurrent(generation), self.source.processProvider.isAlive(pid: pid),
                          let current = self.eligibility.applicationForAdmission(pid: pid),
                          !self.eligibility.isTerminatedForAdmission(current),
                          ScanAdmissionDecision.ProcessIdentity.matches(probed: identity,
                              current: self.registry.processIdentity(pid: pid, bundleID: current.bundleIdentifier)) else { return false }
                    if self.registry.apps[pid] != nil {
                        self.events.scheduleEventRead(pid: pid, source: .initialEnumeration)
                        return false
                    }
                    return true
                }
                guard needsAdmission, !Task.isCancelled else { return }
                let cancellation = OperationCancellation()
                guard let result = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                    InventoryEligibility.probeApplication(identity, requiresOwner: requiresOwner,
                        owner: requiresOwner ? processProvider.applicationOwner(pid: pid) : nil, reader: reader,
                        timeout: 0.1, cancellation: cancellation)
                }) else { return }
                await MainActor.run {
                    guard let self, self.work.isCurrent(generation) else { return }
                    guard self.registry.apps[pid] == nil,
                          let current = self.eligibility.applicationForAdmission(pid: pid),
                          !self.eligibility.isTerminatedForAdmission(current),
                          ScanAdmissionDecision.ProcessIdentity.matches(probed: identity,
                            current: self.registry.processIdentity(pid: pid, bundleID: current.bundleIdentifier)) else { return }
                    defer { self.registry.discardUntrackedOwner(pid) }
                    self.registry.rememberOwner(result)
                    guard self.eligibility.isWindowApplication(current) else { return }
                    let result = result.result
                    let rawWindows = result.windowsOrEmpty
                    guard !rawWindows.isEmpty else {
                        return
                    }
                    let cgSnapshot = self.history.current(self.source.cgSnapshotProvider())
                    let application = self.eligibility.eligibilityApplication(for: current)
                    let prepared = ScanAdmissionDecision.prepare(rawWindows: rawWindows) {
                        self.eligibility.isEligible($0, application: application, cgSnapshot: cgSnapshot)
                    }
                    if !prepared.eligible.isEmpty, self.admit(app: current, identity: identity, prepared: prepared,
                        readOutcome: .success, cgSnapshot: cgSnapshot, rawAXWindows: rawWindows) {
                        self.publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.onScreenWindowIDs)
                    }
                }
            }
        }
    }

    func admit(
        app: NSRunningApplication,
        identity: ScanAdmissionDecision.ProcessIdentity,
        prepared: ScanAdmissionDecision.Prepared<AXWindowSnapshot>,
        readOutcome: InventoryAXReadOutcome,
        cgSnapshot: AppTrackerCGWindowSnapshot,
        rawAXWindows: [AXWindowSnapshot]
    ) -> Bool {
        let pid = app.processIdentifier
        guard processLife.addApp(app, enumerateImmediately: false, expectedIdentity: identity) else { return false }
        seats.reconcileSeats(
            pid: pid,
            cgSnapshot: cgSnapshot,
            now: Date(),
            preloadedEligible: prepared.eligible,
            preloadedReadOutcome: readOutcome,
            rawAXWindows: rawAXWindows
        )
        return true
    }
}
