import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

struct AppEntry {
    let pid: pid_t
    let bundleIdentifier: String?
    let appName: String
    let activationPolicy: NSApplication.ActivationPolicy
    let executablePath: String?
    var windowsByID: [CGWindowID: WindowEntry]
    var windowOrder: [CGWindowID]
    var isHidden: Bool
    var shadowTabCgIDs: Set<CGWindowID> = []
    var applicationOrigin: ApplicationOrigin? = nil
    var processGeneration: ProcessGeneration? = nil

    mutating func updateSeat(_ id: CGWindowID, _ update: (inout WindowEntry) -> Void) {
        guard let index = windowsByID.index(forKey: id) else { return }
        update(&windowsByID.values[index])
    }
}

enum InventoryReconcileSource: String, Codable {
    case initialEnumeration
    case windowCreated
    case windowDestroyed
    case focusChanged
    case titleChanged
    case frontmostRefresh
    case periodicReconcile
    case absenceProbe
}

enum InventoryAXReadOutcome {
    case success, unread
}

struct InventoryPhantomOwner: Equatable {
    let seatActiveWindowNumber: CGWindowID
}

enum InventoryPhantomOwnerResolution {
    static func uniqueOwner(from candidates: [InventoryPhantomOwner]) -> InventoryPhantomOwner? {
        candidates.count == 1 ? candidates[0] : nil
    }
}

struct ExactWindowFrame {
    let bounds: CGRect
    let capturedAt: ContinuousClock.Instant
    let topologyRevision: UInt64
    let display: String?
}

struct WindowEntry {
    var cgWindowID: CGWindowID
    let token: String
    var title: String
    var bounds: CGRect?
    var isMinimized: Bool
    var isFocused: Bool
    var minAbsentSince: Date? = nil
    var everSeenVisible: Bool = false
    var priorTabWindowNumbers: Set<CGWindowID> = []
    var displayUUID: String? = nil
    var absentProbe: AbsentSeatProbeState? = nil
    var createdAt = Date()
    var confirmedCGDisplayBounds: CGRect? = nil
    var borderlessFullscreenFrame: CGRect? = nil
    var borderlessFullscreenSampleAt: ContinuousClock.Instant? = nil
    var actionTarget: WindowActionTarget? = nil
    var displayEvidenceAt: ContinuousClock.Instant? = nil
    var displayEvidenceInvalidatedAt: ContinuousClock.Instant? = nil
    var lastExactCGFrame: ExactWindowFrame? = nil
    var displayOverlap: WindowDisplayOverlap? = nil
    var needsOverlapRecovery = false

    var isRecheckingDisplayOverlap: Bool { needsOverlapRecovery && displayOverlap == nil }

    mutating func invalidateDisplayEvidence(at time: ContinuousClock.Instant) {
        displayEvidenceInvalidatedAt = time
        displayOverlap = nil
        borderlessFullscreenFrame = nil
        borderlessFullscreenSampleAt = time
    }

    func matchesAXElement(_ element: AXUIElement) -> Bool {
        actionTarget?.element == AXElementKey(e: element)
    }
}

typealias ApplicationOwnerRead = (identity: ScanAdmissionDecision.ProcessIdentity, application: AppTrackerWindowEligibility.Application)

protocol AppTrackerProcessProviding: Sendable {
    func isAlive(pid: pid_t) -> Bool
    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity
    func applicationOwner(pid: pid_t) -> ApplicationOwnerRead?
    func applicationOwners(for pids: Set<pid_t>, cancellation: OperationCancellation) -> [pid_t: ApplicationOwnerRead]
}

extension AppTrackerProcessProviding {
    func applicationOwner(pid: pid_t) -> ApplicationOwnerRead? { nil }
    func applicationOwners(for pids: Set<pid_t>, cancellation: OperationCancellation) -> [pid_t: ApplicationOwnerRead] {
        var result: [pid_t: ApplicationOwnerRead] = [:]
        for pid in pids {
            guard !cancellation.isCancelled else { break }
            result[pid] = applicationOwner(pid: pid)
        }
        return result
    }
}

struct LiveAppTrackerProcessProvider: AppTrackerProcessProviding {
    func applicationOwner(pid: pid_t) -> ApplicationOwnerRead? { ApplicationOwnership().owner(for: pid) }
    func applicationOwners(for pids: Set<pid_t>, cancellation: OperationCancellation) -> [pid_t: ApplicationOwnerRead] {
        ApplicationOwnership().owners(for: pids, cancellation: cancellation)
    }

    func isAlive(pid: pid_t) -> Bool {
        ProcessLiveness.isAlive(pid: pid)
    }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        let start = ProcessLiveness.startTime(pid: pid)
        return ScanAdmissionDecision.ProcessIdentity(
            pid: pid,
            startTimeSec: start.map { Int64($0.tv_sec) },
            startTimeUsec: start.map { $0.tv_usec },
            bundleID: bundleID
        )
    }
}

@MainActor
protocol InventorySnapshotOutput: AnyObject {
    var snapshot: DockSnapshot { get }
    func publish(_ next: DockSnapshot)
}

@MainActor
final class AppTracker: ObservableObject, WindowInventoryTracking, DisplayTopologyUpdating, InventorySnapshotOutput {
    var snapshots: AnyPublisher<DockSnapshot, Never> { $snapshot.eraseToAnyPublisher() }
    var windowSpaceInvalidations: AnyPublisher<CGWindowID, Never> { spaceInvalidations.eraseToAnyPublisher() }
    @Published private(set) var snapshot: DockSnapshot = .empty
    private let spaceInvalidations = PassthroughSubject<CGWindowID, Never>()
    private let session: InventorySession

    init(
        reader: any AppTrackerWindowReading = AXWindowReader(),
        processProvider: any AppTrackerProcessProviding = LiveAppTrackerProcessProvider(),
        cgSnapshotProvider: (@Sendable () -> AppTrackerCGWindowSnapshot)? = nil,
        captureOverlapSnapshot: (@Sendable (CGWindowID) -> AppTrackerCGWindowSnapshot)? = nil,
        onScreenWindowIDsProvider: @escaping @Sendable () -> Set<CGWindowID>? = {
            CGWindowCapture.captureOnScreenWindowIDs()
        },
        periodicAXTimeoutMS: Int = 100,
        reconcileSkipEnabled: Bool = true,
        scanGateEnabled: Bool = true,
        frontmostCacheEnabled: Bool = true,
        cgSnapshotReuseEnabled: Bool = true,
        absentSeatReleaseEnabled: Bool = true,
        absentSeatProber: any AbsentSeatProbing = LiveAbsentSeatProber(),
        uptimeProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        frontmostPIDProvider: @escaping @MainActor () -> pid_t? = {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        displayTableProvider: @escaping @MainActor () -> WindowDisplayAttribution.Table = { .empty },
        workspaceNotifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
        makeWindowObserver: (@MainActor (pid_t) -> AppWindowObserver)? = nil,
        launchRetryDelays: [TimeInterval] = [0.2, 0.5, 1.0, 2.0],
        waitForLaunchRetry: @escaping @Sendable (TimeInterval) async throws -> Void = {
            try await Task.sleep(for: .seconds($0))
        }
    ) {
        let capture: (@Sendable (CGWindowID) -> AppTrackerCGWindowSnapshot)?
        if let captureOverlapSnapshot {
            capture = { id in CGWindowCapture.timedCapture { captureOverlapSnapshot(id) } }
        } else if cgSnapshotProvider == nil {
            capture = { id in
                CGWindowCapture.timedCapture { CGWindowCapture.captureRootCandidate(windowID: id) }
            }
        } else {
            capture = nil
        }
        let source = InventorySources(
            reader: reader, processProvider: processProvider, workspaceNotifications: workspaceNotifications,
            makeWindowObserver: makeWindowObserver ?? { AppWindowObserver(pid: $0) },
            launchRetryDelays: launchRetryDelays, waitForLaunchRetry: waitForLaunchRetry,
            cgSnapshotProvider: {
                CGWindowCapture.timedCapture(cgSnapshotProvider ?? CGWindowCapture.capture)
            },
            captureOverlapSnapshot: capture, onScreenWindowIDsProvider: onScreenWindowIDsProvider,
            periodicReconcileTimeout: TimeInterval(max(1, periodicAXTimeoutMS)) / 1000.0,
            reconcileSkipEnabled: reconcileSkipEnabled, uptimeProvider: uptimeProvider,
            displayTableProvider: displayTableProvider, frontmostCacheEnabled: frontmostCacheEnabled,
            frontmostPIDProvider: frontmostPIDProvider, cgSnapshotReuseEnabled: cgSnapshotReuseEnabled,
            absentSeatReleaseEnabled: absentSeatReleaseEnabled, absentSeatProber: absentSeatProber,
            scanGateEnabled: scanGateEnabled
        )
        session = InventorySession(source: source, spaceInvalidations: spaceInvalidations)
        session.publication.output = self
    }

    isolated deinit { stop() }

    func start() { session.start() }

    func stop() {
        session.stop()
        snapshot = .empty
    }

    func publish(_ next: DockSnapshot) { snapshot = next }

    func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant) {
        session.polling.acceptOnScreenInventory(snapshot, capturedAt: capturedAt)
    }

    func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant) {
        session.polling.acceptBorderlessFrame(frame, for: target, capturedAt: capturedAt)
    }

    func resetOnScreenInventory() { session.polling.resetOnScreenInventory() }

    func updateDisplayTopology(_ snapshot: ScreenTopologySnapshot) { session.topology.updateDisplayTopology(snapshot) }
    func updateDisplayTopology(_ table: WindowDisplayAttribution.Table) { session.topology.updateDisplayTopology(table) }

    func acceptRestoredWindowFocus(_ focus: WindowFocusConfirmation, target: WindowActionIdentity) {
        session.focusReads.acceptRestoredWindowFocus(focus, target: target)
    }

    func refreshFrontmostWindow() { session.focusReads.refreshFrontmostWindow() }

    #if DESKMOTE_TEST
    func subscribeWorkspaceNotifications() { session.workspace.subscribeWorkspaceNotifications() }
    func observeWindows(_ observer: AppWindowObserver) { session.subscriptions.observeWindows(observer) }
    func handleAppTerminated(pid: pid_t) { session.processLife.handleAppTerminated(pid: pid) }
    func handleFocusedWindowChanged(pid: pid_t) { session.focusReads.handleFocusedWindowChanged(pid: pid) }

    var mutationGenerationCountForTesting: Int { session.registry.mutationGenerations.count }

    func inventoryEntriesForTesting() -> [AppEntry] {
        session.registry.appOrder.compactMap { session.registry.apps[$0] }
    }

    func runAdmissionForTesting(source: String, app: NSRunningApplication = .current, retryDelays: [TimeInterval] = [0],
                                application: AppTrackerWindowEligibility.Application = .init(
                                    bundleIdentifier: "test.diagnostics", appName: "Diagnostics",
                                    activationPolicy: .regular, executablePath: nil)) {
        session.eligibility.admissionAppsForTesting = [app]
        session.eligibility.admissionApplicationForTesting = application
        if !session.work.isActive { session.work.restart() }
        switch source {
        case "seed": session.admission.seedRunningApps()
        case "scan": session.discovery.scanNonAdmittedApps()
        case "launchRetry": session.admission.scheduleRetryAdmission(app: app, delays: retryDelays)
        default: preconditionFailure("Unknown admission fixture source")
        }
    }

    var pendingInventoryWorkForTesting: [Task<Void, Never>] { session.work.pendingForTesting }

    func installFixtureForTesting(_ app: AppEntry) {
        session.registry.install(app)
    }

    func fixtureAppForTesting(pid: pid_t) -> AppEntry? {
        session.registry.apps[pid]
    }

    @discardableResult
    func reconcileFixtureForTesting(
        pid: pid_t,
        cgSnapshot: AppTrackerCGWindowSnapshot,
        now: Date,
        eligible: [AXWindowSnapshot],
        readOutcome: InventoryAXReadOutcome,
        rawAXCgIDs: Set<CGWindowID>? = nil,
        absenceEvidence: [CGWindowID: AbsentSeatProbeEvidence] = [:]
    ) -> Bool {
        session.seats.reconcileSeats(
            pid: pid,
            cgSnapshot: cgSnapshot,
            now: now,
            preloadedEligible: eligible,
            preloadedReadOutcome: readOutcome,
            rawAXCgIDs: rawAXCgIDs,
            absenceEvidence: absenceEvidence
        )
    }

    func setSubscribedElementForTesting(pid: pid_t, cgWindowID: CGWindowID, element: AXUIElement?, instanceID: UInt64) {
        var overrides = session.subscriptions.subscribedElementOverridesForTesting[pid] ?? [:]
        overrides[cgWindowID] = element.map { ($0, instanceID) }
        session.subscriptions.subscribedElementOverridesForTesting[pid] = overrides
    }

    func takeDueAbsenceProbesForTesting(pid: pid_t) -> [AbsentSeatProbeRequest] {
        session.probes.takeDueAbsenceProbes(pid: pid)
    }

    var absenceProbeTimerPIDsForTesting: Set<pid_t> { Set(session.probes.absenceProbeTimers.keys) }

    func scheduleEventReadForTesting(pid: pid_t, source: InventoryReconcileSource) {
        session.events.scheduleEventRead(pid: pid, source: source)
    }

    func minimizeForTesting(pid: pid_t, cgWindowID: CGWindowID) {
        session.windowEvents.handleWindowMinimized(pid: pid, cgWindowID: cgWindowID)
    }

    func destroyForTesting(pid: pid_t, cgWindowID: CGWindowID) {
        session.windowEvents.handleWindowDestroyed(pid: pid, cgWindowID: cgWindowID,
            element: session.subscriptions.subscribedElement(pid: pid, cgWindowID: cgWindowID)?.element
                ?? session.elementCache.element(pid: pid, cgWindowID: cgWindowID))
    }

    func rebuildSnapshotForTesting(onScreenCGIDs: Set<CGWindowID> = []) {
        session.publication.rebuildSnapshot(onScreenCGIDs: onScreenCGIDs)
    }

    @discardableResult
    func refreshDisplayAttributionFromCGForTesting(cgSnapshot: AppTrackerCGWindowSnapshot) -> Bool {
        session.attribution.refreshDisplayAttributionFromCG(cgSnapshot)
    }

    func screenParametersChangedForTesting() {
        session.topology.handleScreenParametersChanged()
    }

    func hasPendingEventReadForTesting(pid: pid_t) -> Bool {
        session.events.hasActiveInventoryRead(pid: pid) || session.readScheduler.hasPeriodicRead(pid) || session.readScheduler.trailing(pid) != nil
            || session.finder.hasQueuedRead(pid)
    }

    func setFrontmostPIDForTesting(_ pid: pid_t?) {
        session.foregroundState.cachedFrontmostPID = pid
    }

    func cgSnapshotCacheForTesting() -> (probeIDs: Set<CGWindowID>, atUptime: TimeInterval)? {
        guard session.captures.cachedCGSnapshot != nil, let probe = session.captures.cachedCGProbeIDs else { return nil }
        return (probe, session.captures.cachedCGAtUptime)
    }

    func bumpCGEventGenerationForTesting() {
        session.captures.invalidate()
    }

    func setObserverActiveForTesting(pid: pid_t, active: Bool) {
        session.subscriptions.observerActiveOverridesForTesting[pid] = active
    }

    func runPeriodicReconcileForTesting() {
        session.periodic.reconcile()
    }

    func runPeriodicBatchForTesting(
        cgSnapshot: AppTrackerCGWindowSnapshot,
        timeoutOverride: TimeInterval? = nil
    ) {
        session.periodic.batch.schedulePeriodicBatchRead(
            cgSnapshot: session.history.current(CGWindowCapture.timedCapture { cgSnapshot }),
            timeout: timeoutOverride ?? session.source.periodicReconcileTimeout
        )
    }
    #endif
}

@MainActor
private final class InventorySession {
    let work = AsyncWorkScope()
    let elementCache = AXElementCache.shared
    let history = InventoryCaptureHistory()
    let readScheduler: InventoryReadScheduler
    let focusTracker: WindowFocusTracker
    let source: InventorySources
    let registry: InventoryProcesses
    let eligibility: InventoryEligibility
    let launches: InventoryLaunchObservations
    let foregroundState: InventoryForeground
    let publication: InventoryPublication
    let attribution: InventoryDisplayEvidence
    let overlap: InventoryOverlapRecovery
    let topology: InventoryTopology
    let subscriptions: InventorySubscriptions
    let captures: InventoryCaptureCache
    let probes: InventoryAbsenceProbes
    let gates: InventoryPeriodicGates
    let scanState: InventoryDiscoveryCache
    let processLife: InventoryProcessLifecycle
    let focusReads: InventoryFocusReads
    let seats: InventorySeatReconciliation
    let finder: InventoryFinderRetries
    let events: InventoryEventReads
    let windowEvents: InventoryWindowEvents
    let admission: InventoryAdmission
    let discovery: InventoryDiscovery
    let polling: InventoryPolling
    let periodic: InventoryPeriodicReads
    let workspace: InventoryWorkspaceObservation

    init(source: InventorySources, spaceInvalidations: PassthroughSubject<CGWindowID, Never>) {
        self.source = source
        focusTracker = WindowFocusTracker(reader: source.reader, work: work)
        readScheduler = InventoryReadScheduler(uptimeProvider: source.uptimeProvider)
        registry = InventoryProcesses(source: source)
        eligibility = InventoryEligibility(registry: registry, source: source)
        launches = InventoryLaunchObservations(focusTracker: focusTracker, registry: registry,
                                               source: source)
        foregroundState = InventoryForeground(focusTracker: focusTracker, launches: launches,
                                              registry: registry, source: source)
        publication = InventoryPublication(focusTracker: focusTracker, foregroundState: foregroundState,
                                           registry: registry, work: work)
        attribution = InventoryDisplayEvidence(registry: registry, source: source,
                                               spaceInvalidations: spaceInvalidations)
        overlap = InventoryOverlapRecovery(attribution: attribution, publication: publication,
                                           registry: registry, source: source, work: work)
        topology = InventoryTopology(attribution: attribution, overlap: overlap,
                                     publication: publication, registry: registry, source: source,
                                     work: work)
        subscriptions = InventorySubscriptions(launches: launches, registry: registry, work: work)
        captures = InventoryCaptureCache(registry: registry, source: source,
                                         subscriptions: subscriptions)
        probes = InventoryAbsenceProbes(registry: registry, source: source,
                                        subscriptions: subscriptions, work: work)
        gates = InventoryPeriodicGates(captures: captures, source: source, subscriptions: subscriptions)
        scanState = InventoryDiscoveryCache(source: source)
        processLife = InventoryProcessLifecycle(attribution: attribution, captures: captures,
                                                elementCache: elementCache, eligibility: eligibility,
                                                focusTracker: focusTracker, gates: gates,
                                                launches: launches, probes: probes,
                                                publication: publication, readScheduler: readScheduler,
                                                registry: registry, scanState: scanState,
                                                source: source, subscriptions: subscriptions)
        focusReads = InventoryFocusReads(focusTracker: focusTracker, foregroundState: foregroundState,
                                         gates: gates, launches: launches, processLife: processLife,
                                         publication: publication, registry: registry, source: source,
                                         spaceInvalidations: spaceInvalidations,
                                         subscriptions: subscriptions, work: work)
        let tokens = WindowSeatTokens()
        seats = InventorySeatReconciliation(tokens: tokens, attribution: attribution, elementCache: elementCache,
                                            focusReads: focusReads, focusTracker: focusTracker,
                                            gates: gates, publication: publication,
                                            readScheduler: readScheduler, registry: registry,
                                            source: source, subscriptions: subscriptions)
        let creation = InventoryCreatedWindows(tokens: tokens, attribution: attribution, elementCache: elementCache,
                                           eligibility: eligibility, focusTracker: focusTracker,
                                           registry: registry, subscriptions: subscriptions)
        finder = InventoryFinderRetries(creation: creation, history: history, launches: launches,
                                        probes: probes, processLife: processLife,
                                        publication: publication, readScheduler: readScheduler,
                                        registry: registry, source: source, work: work)
        let landing = InventoryReadResults(creation: creation, eligibility: eligibility,
                                       focusReads: focusReads, focusTracker: focusTracker,
                                       launches: launches, readScheduler: readScheduler,
                                       registry: registry, scanState: scanState, seats: seats)
        events = InventoryEventReads(captures: captures, finder: finder, focusTracker: focusTracker,
                                     history: history, landing: landing, launches: launches,
                                     probes: probes, processLife: processLife, publication: publication,
                                     readScheduler: readScheduler, registry: registry, source: source,
                                     work: work)
        windowEvents = InventoryWindowEvents(attribution: attribution, elementCache: elementCache,
                                             events: events, finder: finder, focusTracker: focusTracker,
                                             gates: gates, launches: launches, overlap: overlap,
                                             probes: probes, publication: publication,
                                             readScheduler: readScheduler, registry: registry,
                                             seats: seats, source: source,
                                             spaceInvalidations: spaceInvalidations)
        admission = InventoryAdmission(eligibility: eligibility, events: events, history: history,
                                       processLife: processLife, publication: publication,
                                       registry: registry, seats: seats, source: source, work: work)
        discovery = InventoryDiscovery(admission: admission, eligibility: eligibility, history: history,
                                       publication: publication, registry: registry,
                                       scanState: scanState, source: source, work: work)
        polling = InventoryPolling(attribution: attribution, discovery: discovery,
                                   eligibility: eligibility, events: events, processLife: processLife,
                                   publication: publication, readScheduler: readScheduler,
                                   registry: registry, scanState: scanState, source: source, work: work)
        let batch = PeriodicWindowBatch(events: events, gates: gates, history: history, landing: landing,
                                        probes: probes, processLife: processLife, publication: publication,
                                        readScheduler: readScheduler, registry: registry, source: source,
                                        subscriptions: subscriptions, work: work)
        periodic = InventoryPeriodicReads(attribution: attribution, discovery: discovery, focusReads: focusReads,
                                          focusTracker: focusTracker, foregroundState: foregroundState,
                                          history: history, processLife: processLife, publication: publication,
                                          source: source, batch: batch)
        let launching = InventoryApplicationEvents(admission: admission, attribution: attribution,
                                               eligibility: eligibility, events: events,
                                               focusReads: focusReads, gates: gates, launches: launches,
                                               overlap: overlap, probes: probes,
                                               processLife: processLife, publication: publication,
                                               registry: registry, scanState: scanState, source: source,
                                               subscriptions: subscriptions, work: work)
        workspace = InventoryWorkspaceObservation(events: events, foregroundState: foregroundState,
                                                  launching: launching, overlap: overlap,
                                                  periodic: periodic, processLife: processLife,
                                                  source: source, work: work)

        launches.events = events
        subscriptions.events = events
        subscriptions.focusReads = focusReads
        subscriptions.windowEvents = windowEvents
        probes.events = events
        processLife.events = events
        processLife.finder = finder
        processLife.focusReads = focusReads
        focusReads.events = events
        focusReads.windowEvents = windowEvents
        seats.events = events
        finder.events = events
    }

    func start() {
        guard !workspace.isObserving else { return }
        work.restart()
        workspace.subscribeWorkspaceNotifications()
        topology.start()
        admission.seedRunningApps()
    }

    func stop() {
        work.stop()
        scanState.reset()
        probes.stop()
        captures.reset()
        history.reset()
        polling.resetOnScreenInventory()
        for pid in registry.appOrder { elementCache.removeAll(pid: pid) }
        topology.stop()
        workspace.stop()
        subscriptions.stop()
        launches.reset()
        registry.reset()
        readScheduler.reset()
        finder.reset()
        overlap.reset()
        publication.reset()
        focusTracker.reset()
        gates.reset()
        foregroundState.cachedFrontmostPID = nil
    }
}
