import AppKit
import Combine

@MainActor
final class TaskbarSpaceStore: ObservableObject, SpacePublication {
    typealias Layouts = [String: SpaceLayoutSnapshot]
    typealias LayoutRead = @Sendable () -> Result<Layouts, SpaceReadFailure>
    typealias MembershipRead = @Sendable ([WindowSpaceRequest], Layouts, OperationCancellation)
        -> Result<SpaceMembershipRead, SpaceReadFailure>

    @Published private(set) var activeLayouts: Layouts = [:]
    @Published private(set) var snapshot = WindowSpaceSnapshot()
    @Published private(set) var confirmedSpaceRevision: UInt64 = 0
    var isAwaitingPanelLayout: Bool { layout.isAwaitingPanelLayout }
    private let activeSpaceChange = PassthroughSubject<Void, Never>()
    private let panelLayoutConfirmation = PassthroughSubject<Layouts, Never>()
    private let desktopReturn = PassthroughSubject<Set<String>, Never>()
    var desktopReturns: AnyPublisher<Set<String>, Never> { desktopReturn.eraseToAnyPublisher() }
    var activeSpaceChanges: AnyPublisher<Void, Never> { activeSpaceChange.eraseToAnyPublisher() }
    var panelLayoutConfirmations: AnyPublisher<Layouts, Never> { panelLayoutConfirmation.eraseToAnyPublisher() }
    var onCompatibilityFailure: ((String, String) -> Void)? {
        get { failures.onCompatibilityFailure }
        set { failures.onCompatibilityFailure = newValue }
    }

    private let notifications: NotificationCenter
    private let work = AsyncWorkScope()
    private var subscriptions = Set<AnyCancellable>()
    private var spaceObserver: (any NSObjectProtocol)?
    private(set) var isRunning = false
    private let windows = SpaceWindowEvidence()
    private let failures: SpaceReadFailures
    private let layout: SpaceLayoutReads
    private let transfers: SpaceTransferReads
    private let memberships: SpaceMembershipReads
    private let changes: SpaceInventoryChanges

    init(read: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)? = nil,
         notifications: NotificationCenter = NSWorkspace.shared.notificationCenter,
         readLayouts: LayoutRead? = nil, readMemberships: MembershipRead? = nil) {
        self.notifications = notifications
        let sources = SpaceReadSources(read: read, readLayouts: readLayouts, readMemberships: readMemberships)
        let failures = SpaceReadFailures()
        self.failures = failures
        layout = SpaceLayoutReads(work: work, sourceReads: sources, windows: windows, failures: failures)
        transfers = SpaceTransferReads(work: work, sourceReads: sources, windows: windows,
                                       failures: failures, layout: layout)
        memberships = SpaceMembershipReads(work: work, sourceReads: sources, windows: windows,
                                           failures: failures, layout: layout, transfers: transfers)
        changes = SpaceInventoryChanges(work: work, windows: windows, layout: layout,
                                        transfers: transfers, memberships: memberships)
        failures.revision = { [weak layout] in layout?.revisions.spaceRevision ?? 0 }
        layout.transfers = transfers
        layout.memberships = memberships
        layout.output = self
        transfers.output = self
        memberships.output = self
        changes.output = self
    }

    func start(snapshots: AnyPublisher<DockSnapshot, Never>,
               windowInvalidations: AnyPublisher<CGWindowID, Never> = Empty().eraseToAnyPublisher()) {
        guard !isRunning else { return }
        isRunning = true
        work.restart()
        var initial = snapshot.clearingConfirmedTransfers()
        initial.revokeOverlapMemberships()
        publish(initial)
        let generation = work.generation
        spaceObserver = notifications.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.work.isCurrent(generation) else { return }
                self.layout.activeSpaceChanged()
            }
        }
        notifications.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                guard let self, self.work.isCurrent(generation),
                      self.confirmedSpaceRevision != self.layout.revisions.spaceRevision || self.activeLayouts.isEmpty else { return }
                self.layout.requestLayout(source: .applicationActivated)
            }.store(in: &subscriptions)
        snapshots.receive(on: DispatchQueue.main).sink { [weak self] value in
            guard let self, self.work.isCurrent(generation) else { return }
            self.changes.updateWindows(from: value)
        }.store(in: &subscriptions)
        windowInvalidations.receive(on: DispatchQueue.main).sink { [weak self] id in
            guard let self, self.work.isCurrent(generation) else { return }
            self.changes.windowChanged(id)
        }.store(in: &subscriptions)
        layout.requestLayout(source: .start)
    }

    func stop() {
        if isRunning { layout.revisions.retireSession() }
        isRunning = false
        layout.stop()
        work.stop()
        if let spaceObserver { notifications.removeObserver(spaceObserver) }
        spaceObserver = nil
        subscriptions.removeAll()
        transfers.cancelTransfers()
        windows.reset()
        revokeHeightMemberships()
        memberships.stop()
        if !activeLayouts.isEmpty { activeLayouts = [:] }
    }

    #if DESKMOTE_TEST
    func refresh() {
        guard isRunning else { return }
        layout.revisions.invalidateMemberships()
        layout.requestLayout(source: .explicitRefresh)
        if layout.usesSeparateReader { memberships.requestMembership(Set(windows.requests.map(\.identity))) }
    }
    #endif

    func updateTopology(_ snapshot: ScreenTopologySnapshot) { layout.updateTopology(snapshot) }

    private var projection: SpaceProjection {
        SpaceProjection(layout: layout, windows: windows, activeLayouts: activeLayouts, snapshot: snapshot,
                        confirmedSpaceRevision: confirmedSpaceRevision, isRunning: isRunning)
    }

    func heightMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> HeightFallbackMembership {
        projection.heightMembership(for: identity, on: displayUUID)
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String) -> Bool? {
        projection.confirmedDesktopMembership(for: identity, on: displayUUID)
    }

    func confirmedDesktopMembership(for identity: WindowSpaceIdentity, on displayUUID: String,
                                    sample: WindowSpaceSnapshot, confirmedRevision: UInt64) -> Bool? {
        projection.confirmedDesktopMembership(for: identity, on: displayUUID, sample: sample,
                                              confirmedRevision: confirmedRevision)
    }

    func canUseProjection(on displayUUID: String?, renderedSpaceRevision: UInt64,
                          includePendingTransfers: Bool = false) -> Bool {
        projection.canUseProjection(on: displayUUID, renderedSpaceRevision: renderedSpaceRevision,
                                    includePendingTransfers: includePendingTransfers)
    }

    var heightFallbackLayoutEpoch: UInt64? { projection.heightFallbackLayoutEpoch }

    func heightFallbackDesktop(on display: String) -> Int? { projection.heightFallbackDesktop(on: display) }

    private var pendingPresenterRefreshes: [@MainActor () -> Void] = []

    func schedulePresenterRefresh(_ refresh: @escaping @MainActor () -> Void) {
        pendingPresenterRefreshes.append(refresh)
        guard pendingPresenterRefreshes.count == 1 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let refreshes = self.pendingPresenterRefreshes
            self.pendingPresenterRefreshes.removeAll()
            refreshes.forEach { $0() }
        }
    }

    func publishLayouts(_ layouts: Layouts) { activeLayouts = layouts }
    func confirmSpace(_ revision: UInt64) { confirmedSpaceRevision = revision }
    func announceSpaceChange() { activeSpaceChange.send() }
    func confirmPanels() { panelLayoutConfirmation.send(activeLayouts) }
    func announceReturns(_ displays: Set<String>) { desktopReturn.send(displays) }

    func revokeHeightMemberships() {
        var next = snapshot
        next.heightMembershipStamps.removeAll()
        publish(next)
    }

    func publish(_ next: WindowSpaceSnapshot) {
        guard snapshot != next else { return }
        snapshot = next
    }

    #if DESKMOTE_TEST
    var pendingWorkForTesting: [Task<Void, Never>] { work.pendingForTesting }
    #endif

    isolated deinit { stop() }
}
