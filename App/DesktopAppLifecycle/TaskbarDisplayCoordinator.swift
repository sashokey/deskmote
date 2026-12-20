import AppKit
import Combine
import Foundation

@MainActor
final class TaskbarScreenOrchestrator {
    private enum Lifecycle { case idle, running, stopped }
    private var lifecycle = Lifecycle.idle
    private let spaceStore: TaskbarSpaceStore
    private let panels: TaskbarPanelSet
    private let heights: TaskbarHeightContext
    private let polling: TaskbarWindowPolling
    private let spaces: PanelSpaceObservation
    private let topology: TaskbarTopologyObservation

    var units: [TaskbarPanelSet.Unit] { panels.units }
    var leadingSlotFactory: TaskbarLeadingSlotFactory? {
        get { panels.leadingSlotFactory }
        set { panels.leadingSlotFactory = newValue }
    }
    var onRequestTaskbarMenu: ((NSEvent, NSView) -> Void)? {
        get { panels.onRequestTaskbarMenu }
        set { panels.onRequestTaskbarMenu = newValue }
    }
    var windowAdjustmentAllowed: () -> Bool {
        get { heights.windowAdjustmentAllowed }
        set { heights.windowAdjustmentAllowed = newValue }
    }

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
        presentationChanges: AnyPublisher<SystemPresentation, Never>? = nil,
        windowPoller: OnScreenWindowPoller? = nil,
        makeHeightFallback: ((@escaping @Sendable () -> WindowHeightFallbackContext?) -> WindowHeightFallback)? = nil
    ) {
        self.spaceStore = spaceStore
        panels = TaskbarPanelSet(runtime: runtime, stripOrderStore: stripOrderStore,
                                 displayTopologyStore: displayTopologyStore, spaceStore: spaceStore,
                                 startCoordinator: startCoordinator)
        heights = TaskbarHeightContext(runtime: runtime, panels: panels, displayTopologyStore: displayTopologyStore,
                                       spaceStore: spaceStore, displays: windowAdjustmentDisplays)
        let poller = windowPoller ?? (windowAdjustmentEnabled ? OnScreenWindowPoller() : nil)
        let fallback = windowAdjustmentEnabled
            ? heights.makeFallback(accessibility: windowAdjustmentAccessibility, makeHeightFallback: makeHeightFallback)
            : nil
        polling = TaskbarWindowPolling(runtime: runtime, panels: panels, spaceStore: spaceStore,
                                       poller: poller, fallback: fallback)
        spaces = PanelSpaceObservation(runtime: runtime, stripOrderStore: stripOrderStore,
                                        displayTopologyStore: displayTopologyStore, spaceStore: spaceStore,
                                        panels: panels, polling: polling, presentationChanges: presentationChanges)
        topology = TaskbarTopologyObservation(snapshot: topologySnapshotProvider, retry: topologyRetryScheduler,
            apply: { [weak polling, weak spaceStore, weak displayTopologyStore, weak runtime] snapshot in
                polling?.invalidateHeights()
                spaceStore?.updateTopology(snapshot)
                displayTopologyStore?.apply(snapshot)
                runtime?.updateDisplayTopology(snapshot)
            }, reconfigure: { [weak spaces] snapshot in spaces?.screenParametersChanged(snapshot) })
        panels.presentationChanged = { [weak polling] in polling?.panelPresentationChanged() }
    }

    isolated deinit { stop() }

    func bindTaskbarTransparency(to settings: SettingsCoordinator) {
        guard lifecycle != .stopped else { return }
        panels.bindTaskbarTransparency(to: settings)
    }

    func start() {
        guard lifecycle == .idle else { return }
        lifecycle = .running
        heights.isRunning = true
        polling.start()
        let snapshot = topology.prepare()
        spaces.start()
        spaces.rebuildPanels(snapshot)
        topology.observe()
    }

    func stop() {
        guard lifecycle != .stopped else { return }
        lifecycle = .stopped
        heights.isRunning = false
        panels.stopObservingSettings()
        polling.stop()
        spaces.stop()
        panels.tearDown()
        topology.stop()
    }
}
