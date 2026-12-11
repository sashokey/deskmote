import AppKit
import Combine
import Foundation

@MainActor
final class TaskbarScreenOrchestrator: NSObject {
    enum HeightIdentitySource {
        case appliedTopology
        case native
    }

    struct Unit {
        let key: String?
        let coordinator: PanelCoordinator
    }

    private struct BorderlessWindow: Equatable {
        let target: WindowActionIdentity
        let frame: CGRect
        let display: String
    }

    private enum PollingMode: Equatable {
        case visible
        case borderless(BorderlessWindow)
    }

    private struct PanelDisplayState: Equatable {
        let primary: String?
        let borderlessWindow: BorderlessWindow?

        init(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table) {
            primary = table.primaryUUID
            let game = snapshot.windows.values.first {
                $0.status == .active && $0.bundleIdentifier == BorderlessFullscreenGame.bundleIdentifier
                    && $0.borderlessFullscreenFrame != nil
            }
            if let game, let frame = game.borderlessFullscreenFrame,
               let display = BorderlessFullscreenGame.display(for: frame, in: table) {
                borderlessWindow = BorderlessWindow(target: game.actionIdentity, frame: frame, display: display)
            } else {
                borderlessWindow = nil
            }
        }
    }

    private(set) var units: [Unit] = []

    private let runtime: AppRuntime
    private let stripOrderStore: StripOrderStore
    private let displayTopologyStore: DisplayTopologyStore
    private let spaceStore: TaskbarSpaceStore
    private let topologySnapshotProvider: @MainActor () -> ScreenTopologySnapshot
    private let startCoordinator: (PanelCoordinator) -> Bool
    private let topologyRetryScheduler: DisplayTopologyRefreshController.ScheduleAfter

    var leadingSlotFactory: TaskbarLeadingSlotFactory?

    var onRequestTaskbarMenu: ((NSEvent, NSView) -> Void)? {
        didSet { units.forEach { $0.coordinator.onRequestTaskbarMenu = onRequestTaskbarMenu } }
    }

    private var started = false
    private var isSuspended = false
    private var topologyRefreshController: DisplayTopologyRefreshController?
    var windowAdjustmentAllowed: () -> Bool = { true }
    private let windowPoller: OnScreenWindowPoller?
    private var windowHeightFallback: WindowHeightFallback?
    private var windowPolling: (mode: PollingMode, startedAt: ContinuousClock.Instant)?
    private var borderlessWatch: BorderlessWindow?
    private var windowHeightPollingStopped = false
    private var heightPollingReconciliationScheduled = false
    private let windowAdjustmentDisplays: (() -> [WindowAdjustmentDisplay])?
    private var spaceSubscriptions = Set<AnyCancellable>()
    private weak var transparencySettings: SettingsCoordinator?
    private var transparencySubscription: AnyCancellable?
    private var isTaskbarTransparent = true

    var onSpaceCompatibilityFailure: ((String, String) -> Void)? {
        didSet { spaceStore.onCompatibilityFailure = onSpaceCompatibilityFailure }
    }

    init(
        runtime: AppRuntime,
        stripOrderStore: StripOrderStore,
        displayTopologyStore: DisplayTopologyStore,
        spaceStore: TaskbarSpaceStore = TaskbarSpaceStore(),
        topologySnapshotProvider: @escaping @MainActor () -> ScreenTopologySnapshot = {
            DisplayIdentity.topologySnapshot()
        },
        startCoordinator: @escaping (PanelCoordinator) -> Bool = { $0.start() },
        topologyRetryScheduler: @escaping DisplayTopologyRefreshController.ScheduleAfter = { delay, action in
            let item = DispatchWorkItem(block: action)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
            return item
        },
        windowAdjustmentAccessibility: any AccessibilityOperations = NativeAccessibilityOperations(),
        windowAdjustmentDisplays: (() -> [WindowAdjustmentDisplay])? = nil,
        windowAdjustmentEnabled: Bool = true,
        windowPoller: OnScreenWindowPoller? = nil,
        makeHeightFallback: ((@escaping @Sendable () -> WindowHeightFallbackContext?) -> WindowHeightFallback)? = nil
    ) {
        self.runtime = runtime
        self.stripOrderStore = stripOrderStore
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        self.topologySnapshotProvider = topologySnapshotProvider
        self.topologyRetryScheduler = topologyRetryScheduler
        self.startCoordinator = startCoordinator
        self.windowAdjustmentDisplays = windowAdjustmentDisplays
        self.windowPoller = windowPoller ?? (windowAdjustmentEnabled ? OnScreenWindowPoller() : nil)
        super.init()
        if windowAdjustmentEnabled {
            let context: @Sendable () -> WindowHeightFallbackContext? = { [weak self] in
                DispatchQueue.main.sync { self?.heightFallbackContext(identity: .appliedTopology) }
            }
            if let makeHeightFallback {
                windowHeightFallback = makeHeightFallback(context)
            } else {
                let system = NativeWindowSystem()
                let reader = AXWindowReader(accessibility: windowAdjustmentAccessibility)
                let resolver = NativeHeightFallbackResolver(accessibility: windowAdjustmentAccessibility, system: system,
                    inventory: { [weak self] key in
                        DispatchQueue.main.sync { self?.runtime.heightFallbackInventory(for: key) ?? .unknown }
                    }, confirmedDesktop: { [weak self] key, element, display, desktop in
                        DispatchQueue.main.sync {
                            self?.heightFallbackDesktop(key, element: element, display: display, desktop: desktop)
                                ?? HeightFallbackMembership(confirmed: false)
                        }
                    })
                windowHeightFallback = WindowHeightFallback(
                    readFrame: { reader.heightAdjustmentFrame(of: $0.e) },
                    write: { action, element in
                        switch action {
                        case .size(let size): reader.writeWindowSize(size, to: element.e)
                        case .position(let point): reader.writeWindowPosition(point, to: element.e)
                        }
                    },
                    context: context,
                    finalContext: { [weak self] in
                        DispatchQueue.main.sync { self?.heightFallbackContext(identity: .native) }
                    },
                    resolve: resolver.resolve, isCurrent: resolver.isCurrent,
                    isCurrentPosition: resolver.isCurrentPosition, membership: resolver.membership,
                    readNativeDesktop: resolver.readNativeDesktop)
            }
        }
    }

    isolated deinit {
        stopWindowHeightPolling()
        stopSpaceObservation()
        spaceStore.stop()
        topologyRefreshController?.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    func bindTaskbarTransparency(to settings: SettingsCoordinator) {
        guard !isSuspended, transparencySettings !== settings else { return }
        transparencySubscription?.cancel()
        transparencySettings = settings
        transparencySubscription = settings.$isTaskbarTransparent.sink { [weak self] value in
            guard let self, self.isTaskbarTransparent != value else { return }
            self.isTaskbarTransparent = value
            self.units.forEach { $0.coordinator.setTaskbarTransparent(value) }
        }
    }

    func start() {
        guard !started, !isSuspended else { return }
        started = true
        let seedController = makeTopologyRefreshController()
        topologyRefreshController = seedController
        let snapshot = seedController.prepareForTopologyChange()
        let spaceUpdates = spaceStore.$snapshot.merge(with: spaceStore.activeSpaceChanges.compactMap { [weak spaceStore] in
            spaceStore?.snapshot
        })
        stripOrderStore.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                       spaceSnapshots: spaceUpdates.eraseToAnyPublisher())
            .store(in: &spaceSubscriptions)
        startSpaceObservation()
        spaceStore.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(), utilityOnActiveSpace: { [weak runtime] id in
            runtime?.utilityWindowOnActiveSpace(id)
        }, windowInvalidations: runtime.windowSpaceInvalidations)
        rebuildUnits(reason: "start", snapshot: snapshot)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func suspendAndRelease() {
        guard !isSuspended else { return }
        isSuspended = true
        transparencySubscription?.cancel()
        transparencySubscription = nil
        transparencySettings = nil
        stopWindowHeightPolling()
        stopSpaceObservation()
        spaceStore.stop()
        for unit in units {
            unit.coordinator.tearDown(source: "runtime-suspended")
        }
        units = []
        topologyRefreshController?.cancel()
        topologyRefreshController = nil
        NotificationCenter.default.removeObserver(self)
    }

    private func rebuildUnits(reason: String, snapshot: ScreenTopologySnapshot) {
        guard started, !isSuspended else { return }
        let desired = TaskbarDisplaySet.desiredUnitKeys(
            connectedKeys: snapshot.identifiedDisplayUUIDs, physicalDisplayCount: snapshot.physicalDisplayCount,
            hasIdentifiedPrimary: snapshot.attributionTable.primaryUUID != nil
        )
        let current = units.map(\.key)
        guard desired != current else { return }
        let desiredSet = Set(desired.map { $0 ?? "" })
        var survivors: [String?: Unit] = [:]
        for unit in units {
            if desiredSet.contains(unit.key ?? "") {
                survivors[unit.key] = unit
            } else {
                unit.coordinator.tearDown(source: "topology-\(reason)")
            }
        }
        units = desired.compactMap { key in
            if let survivor = survivors[key] { return survivor }
            guard let unit = makeUnit(key: key) else { return nil }
            return unit
        }
        applySpaceLayouts(spaceStore.activeLayouts,
                          displays: PanelDisplayState(snapshot: runtime.snapshot, table: snapshot.attributionTable))
        scheduleWindowHeightPollingReconciliation()
    }

    private func makeUnit(key: String?) -> Unit? {
        let placement: TaskbarUnitPlacement = key.map { .fixed(displayUUID: $0) } ?? .primary
        let coordinator = PanelCoordinator(
            placement: placement,
            runtime: runtime,
            stripOrderStore: stripOrderStore,
            displayTopologyStore: displayTopologyStore,
            spaceStore: spaceStore
        )
        coordinator.leadingSlotFactory = leadingSlotFactory
        coordinator.setTaskbarTransparent(isTaskbarTransparent)
        coordinator.onRequestTaskbarMenu = onRequestTaskbarMenu
        coordinator.onAccessoryInteraction = { [weak self] unit, kind in
            self?.admitAccessory(for: unit, kind: kind) ?? false
        }
        coordinator.onPanelPresentationChanged = { [weak self] in self?.panelPresentationChanged() }
        guard startCoordinator(coordinator) else { return nil }
        return Unit(key: key, coordinator: coordinator)
    }

    @objc private func screenParametersChanged() {
        let snapshot: ScreenTopologySnapshot
        if let seedController = topologyRefreshController {
            snapshot = seedController.prepareForTopologyChange()
        } else {
            snapshot = topologySnapshotProvider()
            applyTopologySnapshot(snapshot)
        }
        rebuildUnits(reason: "screens", snapshot: snapshot)
        units.forEach { $0.coordinator.screenParametersChanged() }
    }

    private func makeTopologyRefreshController() -> DisplayTopologyRefreshController {
        DisplayTopologyRefreshController(
            snapshotProvider: topologySnapshotProvider,
            applySnapshot: { [weak self] snapshot in
                self?.applyTopologySnapshot(snapshot)
            },
            onRetrySnapshot: { [weak self] snapshot in
                self?.rebuildUnits(
                    reason: "topology-retry",
                    snapshot: snapshot
                )
                self?.units.forEach { $0.coordinator.screenParametersChanged() }
            },
            scheduleAfter: topologyRetryScheduler
        )
    }

    private func applyTopologySnapshot(_ snapshot: ScreenTopologySnapshot) {
        windowHeightFallback?.invalidatePendingWork()
        spaceStore.updateTopology(snapshot)
        displayTopologyStore.apply(snapshot)
        runtime.updateDisplayTopology(snapshot)
    }

    private func admitAccessory(for unit: PanelCoordinator, kind: PanelCoordinator.AccessoryKind) -> Bool {
        let others = units.filter { $0.coordinator !== unit }
        if kind == .backgroundClick {
            for other in others { other.coordinator.taskbarView?.taskbarContent.dismissLeadingSlot() }
            return true
        }
        if kind == .implicit, others.contains(where: { $0.coordinator.taskbarView?.taskbarContent.hasExplicitPopup == true }) {
            return false
        }
        for other in others {
            other.coordinator.dismissTaskbarPopups()
        }
        return true
    }

    private func heightFallbackContext(identity: HeightIdentitySource) -> WindowHeightFallbackContext? {
        guard started, !isSuspended, !windowHeightPollingStopped, windowAdjustmentAllowed(),
              let revision = spaceStore.heightFallbackLayoutEpoch else { return nil }
        let displays = currentAdjustmentDisplays(identity: identity)
        var desktops: [String: Int] = [:]
        for display in displays {
            guard let uuid = display.displayUUID, display.panelFrame != nil,
                  let desktop = spaceStore.heightFallbackDesktop(on: uuid) else { continue }
            desktops[uuid] = desktop
        }
        guard !desktops.isEmpty else { return nil }
        return WindowHeightFallbackContext(epoch: revision, displays: displays, desktopIDs: desktops)
    }

    private func heightFallbackDesktop(_ key: HeightWriteKey, element: AXElementKey, display: String,
                                       desktop: Int) -> HeightFallbackMembership {
        guard spaceStore.heightFallbackDesktop(on: display) == desktop else {
            return HeightFallbackMembership(confirmed: false)
        }
        switch runtime.heightFallbackInventory(for: key) {
        case .unknown:
            return HeightFallbackMembership(confirmed: nil)
        case .excluded, .unavailable:
            return HeightFallbackMembership(confirmed: false)
        case let .ordinary(identity, currentElement):
            guard currentElement == element else { return HeightFallbackMembership(confirmed: false) }
            return spaceStore.heightMembership(for: identity, on: display)
        }
    }

    private func currentAdjustmentDisplays(identity: HeightIdentitySource) -> [WindowAdjustmentDisplay] {
        if let windowAdjustmentDisplays { return windowAdjustmentDisplays() }
        let panelFrames = units.compactMap { $0.coordinator.visibleTaskbarFrame }
        return Self.adjustmentDisplays(
            screens: NSScreen.screens.lazy.map(DisplayIdentity.screenReading(for:)), panelFrames: panelFrames,
            topology: displayTopologyStore, identity: identity, resolveNativeUUID: DisplayIdentity.uuidString(forDisplayID:)
        )
    }

    static func adjustmentDisplays<S: Collection>(
        screens: S,
        panelFrames: [CGRect],
        topology: DisplayTopologyStore,
        identity: HeightIdentitySource,
        resolveNativeUUID: (CGDirectDisplayID) -> String?
    ) -> [WindowAdjustmentDisplay] where S.Element == DisplayIdentity.ScreenReading {
        var readings = screens.makeIterator()
        guard let primary = readings.next() else { return [] }
        let primaryHeight = primary.frame.maxY
        func adjustmentDisplay(for screen: DisplayIdentity.ScreenReading) -> WindowAdjustmentDisplay {
            let panel = panelFrames.first { screen.frame.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            let uuid = screen.id.flatMap { id in
                switch identity {
                case .appliedTopology: topology.uuid(forDisplayID: id, resolve: resolveNativeUUID)
                case .native: resolveNativeUUID(id)
                }
            }
            return WindowAdjustmentDisplay(
                frame: DisplayIdentity.windowServerFrame(fromAppKit: screen.frame, primaryDisplayHeight: primaryHeight),
                visibleFrame: DisplayIdentity.windowServerFrame(fromAppKit: screen.visibleFrame, primaryDisplayHeight: primaryHeight),
                panelFrame: panel.map { DisplayIdentity.windowServerFrame(fromAppKit: $0, primaryDisplayHeight: primaryHeight) },
                displayUUID: uuid
            )
        }
        var displays = [adjustmentDisplay(for: primary)]
        while let screen = readings.next() {
            displays.append(adjustmentDisplay(for: screen))
        }
        return displays
    }

    func stopWindowHeightPolling() {
        guard !windowHeightPollingStopped else { return }
        windowHeightPollingStopped = true
        stopWindowPolling()
    }

    private func panelPresentationChanged() {
        guard !windowHeightPollingStopped else { return }
        if !units.contains(where: { $0.coordinator.panelsAreVisible }) {
            windowHeightFallback?.invalidatePendingWork()
        }
        scheduleWindowHeightPollingReconciliation()
    }

    private func scheduleWindowHeightPollingReconciliation() {
        guard !windowHeightPollingStopped, !heightPollingReconciliationScheduled,
              windowPoller != nil else { return }
        heightPollingReconciliationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightPollingReconciliationScheduled = false
            self.reconcileWindowHeightPolling()
        }
    }

    private func reconcileWindowHeightPolling() {
        guard started, !isSuspended, !windowHeightPollingStopped, let windowPoller else { return }
        if units.contains(where: { $0.coordinator.panelsAreVisible }) {
            guard windowPolling?.mode != .visible else { return }
            stopWindowPolling()
            windowHeightFallback?.start()
            windowPolling = (.visible, .now)
            windowPoller.start { [weak self, windowHeightFallback] sample in
                let accepted = DispatchQueue.main.sync { self?.acceptWindowSample(sample) == true }
                if accepted { windowHeightFallback?.accept(sample) }
            }
            return
        }
        guard !units.contains(where: { $0.coordinator.hasPendingPanelShow }) else { return }
        guard let watch = borderlessWatch, let id = watch.target.cgWindowID, !spaceStore.isAwaitingPanelLayout else {
            stopWindowPolling()
            return
        }
        guard windowPolling?.mode != .borderless(watch) else { return }
        stopWindowPolling()
        windowPolling = (.borderless(watch), .now)
        windowPoller.watchWindow(id, pid: watch.target.pid, frame: watch.frame) { [weak self] frame, capturedAt in
            DispatchQueue.main.sync {
                guard let self, let polling = self.windowPolling, polling.mode == .borderless(watch),
                      self.borderlessWatch == watch, capturedAt >= polling.startedAt else { return }
                self.runtime.acceptBorderlessFrame(frame, for: watch.target, capturedAt: capturedAt)
            }
        }
    }

    private func acceptWindowSample(_ sample: OnScreenWindowPoller.Sample) -> Bool {
        guard let windowPolling, windowPolling.mode == .visible, sample.capturedAt >= windowPolling.startedAt,
              units.contains(where: { $0.coordinator.panelsAreVisible }) else { return false }
        runtime.acceptOnScreenInventory(sample.inventory, capturedAt: sample.capturedAt)
        return true
    }

    private func stopWindowPolling() {
        guard let mode = windowPolling?.mode else { return }
        windowPolling = nil
        windowPoller?.stop()
        guard mode == .visible else { return }
        windowHeightFallback?.stop()
        runtime.resetOnScreenInventory()
    }

    private func startSpaceObservation() {
        let displays = runtime.$snapshot.combineLatest(displayTopologyStore.$table)
            .map { PanelDisplayState(snapshot: $0, table: $1) }
            .removeDuplicates()
        spaceStore.$activeLayouts.combineLatest(displays).sink { [weak self] layouts, displays in
            self?.applySpaceLayouts(layouts, displays: displays)
        }.store(in: &spaceSubscriptions)
        spaceStore.panelLayoutConfirmations.sink { [weak self] layouts in
            guard let self else { return }
            self.applySpaceLayouts(layouts, displays: PanelDisplayState(
                snapshot: self.runtime.snapshot, table: self.displayTopologyStore.table))
        }.store(in: &spaceSubscriptions)
        spaceStore.activeSpaceChanges.sink { [weak self] _ in
            guard let self else { return }
            self.windowHeightFallback?.invalidatePendingWork()
            self.borderlessWatch = nil
            self.scheduleWindowHeightPollingReconciliation()
            self.units.forEach { $0.coordinator.spaceWillChange() }
        }.store(in: &spaceSubscriptions)
        spaceStore.desktopReturns.sink { [weak self] _ in
            self?.runtime.refreshFrontmostWindow()
        }.store(in: &spaceSubscriptions)
    }

    private func applySpaceLayouts(_ layouts: TaskbarSpaceStore.Layouts, displays: PanelDisplayState) {
        guard started, !isSuspended else { return }
        var watch: BorderlessWindow?
        for unit in units {
            let key = unit.key ?? displays.primary
            let local = key.flatMap { layouts[$0] }
            let shared = layouts.count == 1 ? layouts["Main"] : nil
            let primaryFallback = key == nil && units.count == 1 && layouts.count == 1 ? layouts.values.first : nil
            guard let layout = local ?? shared ?? primaryFallback else {
                unit.coordinator.applySpaceUnavailable(source: "space-layout")
                continue
            }
            let fullscreen = layout.fullscreenSpaceIDs.contains(layout.currentSpaceID)
            let borderless = key.map { $0 == displays.borderlessWindow?.display } ?? false
            if borderless, !fullscreen, unit.coordinator.dockPanel != nil { watch = displays.borderlessWindow }
            unit.coordinator.applySpaceFullscreen(fullscreen || borderless,
                                                   source: borderless && !fullscreen ? "borderless-fullscreen" : "space-layout")
        }
        if borderlessWatch != watch {
            borderlessWatch = watch
            scheduleWindowHeightPollingReconciliation()
        }
    }

    private func stopSpaceObservation() {
        spaceSubscriptions.removeAll()
    }
}
