import AppKit
import Combine

@MainActor
final class PanelCoordinator: NSObject {
    var panelHeight: CGFloat { TaskbarMetrics.height }
    let runtime: AppRuntime
    let stripOrderStore: StripOrderStore
    let spaceStore: TaskbarSpaceStore
    var onRequestTaskbarMenu: ((NSEvent, NSView) -> Void)?
    var dockPanel: NSPanel?
    var dockContentHost: ManualPanelHost?
    var taskbarView: TaskbarView?
    private(set) var isTaskbarTransparent = true
    var taskbarPresenter: TaskbarPresenter?
    var isSuspendedForPermissionLoss = false
    var displayTopologySubscription: AnyCancellable?
    var lastHideWasForFullscreen = false
    var visibilityState = PanelVisibilityState.unknown
    var panelsAreVisible = false
    var pendingPanelShowToken: UUID?
    var hasPendingPanelShow: Bool { pendingPanelShowToken != nil }
    var onPanelPresentationChanged: (() -> Void)?
    var leadingSlotFactory: TaskbarLeadingSlotFactory?
    var onAccessoryInteraction: ((PanelCoordinator, AccessoryKind) -> Bool)?

    enum AccessoryKind { case explicit, implicit, backgroundClick }


    let unitPlacement: TaskbarUnitPlacement
    let displayTopologyStore: DisplayTopologyStore
    let screenProvider: @MainActor () -> [NSScreen]
    let mainScreenProvider: @MainActor () -> NSScreen?
    var fixedUnitDisplayUUID: String? {
        if case .fixed(let uuid) = unitPlacement { return uuid }
        return nil
    }

    init(placement: TaskbarUnitPlacement,
         runtime: AppRuntime,
         stripOrderStore: StripOrderStore,
         displayTopologyStore: DisplayTopologyStore,
         spaceStore: TaskbarSpaceStore = TaskbarSpaceStore(),
         screenProvider: @escaping @MainActor () -> [NSScreen] = { NSScreen.screens },
         mainScreenProvider: @escaping @MainActor () -> NSScreen? = { NSScreen.main }) {
        self.unitPlacement = placement
        self.runtime = runtime
        self.stripOrderStore = stripOrderStore
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        self.screenProvider = screenProvider
        self.mainScreenProvider = mainScreenProvider
        super.init()
    }

    func setTaskbarTransparent(_ value: Bool) {
        guard value != isTaskbarTransparent else { return }
        isTaskbarTransparent = value
        taskbarView?.setTaskbarTransparent(value)
    }

    func start() -> Bool {
        guard !isSuspendedForPermissionLoss, dockPanel == nil else { return false }
        guard setupDockPanel() else { return false }
        presentInitialPanels()
        subscribeSettings()
        return true
    }

    isolated deinit {
        taskbarView?.taskbarContent.prepareForHiding()
    }

    func tearDown(source: String = "teardown") {
        guard !isSuspendedForPermissionLoss else { return }
        isSuspendedForPermissionLoss = true
        visibilityState = .unknown
        displayTopologySubscription?.cancel()
        displayTopologySubscription = nil
        hidePanel(source: source)
        taskbarPresenter = nil
        dockContentHost = nil
        taskbarView = nil
        dockPanel?.contentView = NSView()
        dockPanel?.close()
        dockPanel = nil
    }

    func dismissTaskbarPopups() {
        taskbarView?.taskbarContent.dismissPopups()
    }

    var currentScreen: NSScreen? { dockPanel.flatMap { panelCurrentScreen(panel: $0) } }
    var visibleTaskbarFrame: CGRect? {
        guard panelsAreVisible, visibilityState.isVisible, let panel = dockPanel,
              panel.isVisible, panel.isOnActiveSpace, panel.occlusionState.contains(.visible) else { return nil }
        return panel.frame
    }

    func panelCurrentScreen(panel: NSPanel) -> NSScreen? {
        let visualCenter = CGPoint(x: panel.frame.midX, y: panel.frame.minY + panelHeight / 2)
        let screens = screenProvider()
        return screens.first(where: { $0.frame.contains(visualCenter) })
            ?? screens.first(where: { $0.frame.intersects(panel.frame) })
            ?? mainScreenProvider() ?? screens.first
    }

}
