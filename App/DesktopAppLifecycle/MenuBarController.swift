import AppKit
import Combine

@MainActor
protocol StatusItemPresenting: AnyObject {
    var isVisible: Bool { get set }
    var menu: NSMenu? { get set }
    func configureAutosaveName(_ name: NSStatusItem.AutosaveName)
    func configureButtonImage(_ image: NSImage?)
}

extension NSStatusItem: StatusItemPresenting {
    func configureAutosaveName(_ name: NSStatusItem.AutosaveName) { autosaveName = name }
    func configureButtonImage(_ image: NSImage?) { button?.image = image }
}

@MainActor
final class StatusMenuController: NSObject, NSMenuDelegate {
    private let statusItem: any StatusItemPresenting
    private let quit: @MainActor () -> Void
    private let modules: [DeskMoteModule]
    private let settingsCoordinator: SettingsCoordinator
    private lazy var menu = makeMenu()
    private(set) lazy var taskbarBackgroundMenu = makeMenu(transparentTaskbar: transparencyItem)
    private let transparencyItem = NSMenuItem(title: String(localized: "Transparent Taskbar"),
        action: #selector(toggleTaskbarTransparency), keyEquivalent: "")
    private var launchAtLoginItems: [NSMenuItem] = []
    private var hideStatusBarIconItems: [NSMenuItem] = []
    private var subscriptions = Set<AnyCancellable>()
    private var refreshTask: Task<Void, Never>?
    private var launchActionTask: Task<Void, Never>?

    init(
        settingsCoordinator: SettingsCoordinator,
        statusItem: any StatusItemPresenting = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength),
        modules: [DeskMoteModule] = [],
        quit: @escaping @MainActor () -> Void = { NSApp.terminate(nil) }
    ) {
        self.settingsCoordinator = settingsCoordinator
        self.statusItem = statusItem
        self.modules = modules
        self.quit = quit
        super.init()

        statusItem.configureAutosaveName("DeskMote.StatusBarIcon")
        let image = NSImage(systemSymbolName: "rectangle.split.3x1", accessibilityDescription: "DeskMote")
        image?.isTemplate = true
        statusItem.configureButtonImage(image)
        statusItem.menu = menu
        transparencyItem.target = self
        _ = taskbarBackgroundMenu
        updateStatusBarIconState()

        settingsCoordinator.$isTaskbarTransparent
            .sink { [weak transparencyItem] value in transparencyItem?.state = value ? .on : .off }
            .store(in: &subscriptions)
        settingsCoordinator.$launchAtLoginState
            .sink { [weak self] state in self?.updateLaunchAtLogin(state) }
            .store(in: &subscriptions)
        refreshSystemState()
    }

    private func makeMenu(transparentTaskbar: NSMenuItem? = nil) -> NSMenu {
        let launch = NSMenuItem(title: String(localized: "Open at Login"),
            action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        let hide = NSMenuItem(title: String(localized: "Hide Status Bar Icon"),
            action: #selector(toggleStatusBarIcon), keyEquivalent: "")
        launch.target = self
        hide.target = self
        launchAtLoginItems.append(launch)
        hideStatusBarIconItems.append(hide)

        let input: [NSMenuItem] = modules.compactMap { module in
            guard case let .toggle(toggle) = module else { return nil }
            let item = TaskbarNativeMenuFactory.actionItem(title: toggle.title, action: toggle.choose)
            toggle.$isRunning
                .sink { [weak item] running in item?.state = running ? .on : .off }
                .store(in: &subscriptions)
            return item
        }
        let utilities: [NSMenuItem] = modules.compactMap { module in
            guard case let .utility(title, show) = module else { return nil }
            return TaskbarNativeMenuFactory.actionItem(title: title, action: show)
        }
        let menu = TaskbarNativeMenuFactory.statusMenu(launchAtLogin: launch, hideStatusBarIcon: hide,
            transparentTaskbar: transparentTaskbar, input: input, utilities: utilities, quit: quit)
        menu.delegate = self
        return menu
    }

    func popUpFromTaskbar(with event: NSEvent, in view: NSView) {
        NSMenu.popUpContextMenu(taskbarBackgroundMenu, with: event, for: view)
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateStatusBarIconState()
        refreshSystemState()
    }

    func menuDidClose(_ menu: NSMenu) {
        refreshSystemState()
    }

    func showStatusBarIcon() {
        statusItem.isVisible = true
        updateStatusBarIconState()
    }

    @objc private func toggleStatusBarIcon() {
        statusItem.isVisible.toggle()
        updateStatusBarIconState()
    }

    @objc private func toggleTaskbarTransparency() {
        settingsCoordinator.setTaskbarTransparent(!settingsCoordinator.isTaskbarTransparent)
    }

    private func updateStatusBarIconState() {
        let state: NSControl.StateValue = statusItem.isVisible ? .off : .on
        hideStatusBarIconItems.forEach { $0.state = state }
    }

    private func updateLaunchAtLogin(_ state: LaunchAtLoginState?) {
        let presentation = state.map(LaunchAtLoginMenuPresentation.init(state:))
        for item in launchAtLoginItems {
            if let presentation { item.title = presentation.title }
            item.toolTip = presentation?.help
            item.isEnabled = presentation?.isEnabled ?? false
            item.state = presentation?.isChecked == true ? .on : .off
        }
    }

    private func refreshSystemState() {
        guard launchActionTask == nil else { return }
        refreshTask?.cancel()
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await settingsCoordinator.refreshLaunchAtLoginState()
        }
    }

    @objc private func toggleLaunchAtLogin() {
        guard launchActionTask == nil else { return }
        refreshTask?.cancel()
        launchActionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { launchActionTask = nil }
            let result = await settingsCoordinator.selectLaunchAtLogin()
            if case let .failure(error) = result {
                reportLaunchAtLoginFailure(error)
            }
        }
    }

    private func reportLaunchAtLoginFailure(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = String(localized: "Couldn’t Change Open at Login")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
