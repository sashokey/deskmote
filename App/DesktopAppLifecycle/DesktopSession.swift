import AppKit

@MainActor
final class DesktopSession {
    private let makePanels: @MainActor @Sendable (AppRuntime, StripOrderStore, DisplayTopologyStore) -> TaskbarScreenOrchestrator
    private let notice = SpaceCompatibilityNotice()
    private(set) var hasStarted = false
    private let displayTopologyStore: DisplayTopologyStore
    private lazy var runtime = AppRuntime(
        displayTableProvider: { [displayTopologyStore] in displayTopologyStore.table }
    )
    private lazy var stripOrderStore = StripOrderStore()
    private var panelCoordinator: TaskbarScreenOrchestrator?

    init(environment: ApplicationEnvironment, runtime: AppRuntime?, displayTopologyStore: DisplayTopologyStore?,
         stripOrderStore: StripOrderStore?) {
        makePanels = environment.makePanels
        self.displayTopologyStore = displayTopologyStore ?? DisplayTopologyStore(initialSnapshot: DisplayIdentity.topologySnapshot())
        if let runtime { self.runtime = runtime }
        if let stripOrderStore { self.stripOrderStore = stripOrderStore }
    }

    func start(onReady: () -> Void, settings: SettingsCoordinator,
               canAdjust: @escaping () -> Bool, showMenu: @escaping (NSEvent, NSView) -> Void) {
        guard !hasStarted else { return }
        hasStarted = true
        onReady()
        runtime.start()
        let coordinator = makePanels(runtime, stripOrderStore, displayTopologyStore)
        coordinator.leadingSlotFactory = DeskMoteModuleRegistry.makeLeadingSlotFactory()
        panelCoordinator = coordinator
        coordinator.windowAdjustmentAllowed = canAdjust
        coordinator.onSpaceCompatibilityFailure = { [weak notice] code, details in
            notice?.show(code: code, details: details)
        }
        coordinator.onRequestTaskbarMenu = showMenu
        coordinator.bindTaskbarTransparency(to: settings)
        coordinator.start()
    }

    func stop() {
        panelCoordinator?.stop()
        panelCoordinator = nil
        if hasStarted { runtime.stop() }
    }
}
