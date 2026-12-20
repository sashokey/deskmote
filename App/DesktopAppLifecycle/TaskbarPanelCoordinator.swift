import AppKit
import Combine

@MainActor
final class PanelCoordinator: NSObject, PanelSurface {
    let runtime: AppRuntime
    let stripOrderStore: StripOrderStore
    let spaceStore: TaskbarSpaceStore
    var onRequestTaskbarMenu: ((NSEvent, NSView) -> Void)?
    var dockPanel: NSPanel?
    var dockContentHost: ManualPanelHost?
    var taskbarView: TaskbarView?
    private(set) var isTaskbarTransparent = true
    var taskbarPresenter: TaskbarPresenter?
    var displayTopologySubscription: AnyCancellable?
    var leadingSlotFactory: TaskbarLeadingSlotFactory?
    var onAccessoryInteraction: ((PanelCoordinator, AccessoryKind) -> Bool)?

    enum AccessoryKind { case explicit, implicit, backgroundClick }

    let placement: PanelPlacement
    let presentation: PanelPresentation
    let displayTopologyStore: DisplayTopologyStore
    var fixedUnitDisplayUUID: String? { placement.fixedUnitDisplayUUID }
    var panelsAreVisible: Bool { presentation.panelsAreVisible }

    init(placement: TaskbarUnitPlacement,
         runtime: AppRuntime,
         stripOrderStore: StripOrderStore,
         displayTopologyStore: DisplayTopologyStore,
         spaceStore: TaskbarSpaceStore = TaskbarSpaceStore(),
         screenProvider: @escaping @MainActor () -> [NSScreen] = { NSScreen.screens },
         mainScreenProvider: @escaping @MainActor () -> NSScreen? = { NSScreen.main }) {
        self.runtime = runtime
        self.stripOrderStore = stripOrderStore
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        self.placement = PanelPlacement(unitPlacement: placement, screenProvider: screenProvider,
                                        mainScreenProvider: mainScreenProvider)
        presentation = PanelPresentation(placement: self.placement, spaceStore: spaceStore)
        super.init()
        presentation.surface = self
    }

    func setTaskbarTransparent(_ value: Bool) {
        guard value != isTaskbarTransparent else { return }
        isTaskbarTransparent = value
        taskbarView?.setTaskbarTransparent(value)
    }

    func start() -> Bool {
        guard !presentation.isSuspendedForPermissionLoss, dockPanel == nil else { return false }
        guard setupDockPanel() else { return false }
        presentInitialPanels()
        subscribeSettings()
        return true
    }

    isolated deinit {
        taskbarView?.taskbarContent.prepareForHiding()
    }

    func tearDown() {
        guard presentation.suspend() else { return }
        displayTopologySubscription?.cancel()
        displayTopologySubscription = nil
        presentation.hidePanel()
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

    var currentScreen: NSScreen? { dockPanel.flatMap { placement.panelCurrentScreen(panel: $0) } }
    var visibleTaskbarFrame: CGRect? {
        guard panelsAreVisible, presentation.visibilityState.isVisible, let panel = dockPanel,
              panel.isVisible, panel.isOnActiveSpace, panel.occlusionState.contains(.visible) else { return nil }
        return panel.frame
    }

}
