import AppKit
import CoreGraphics

@MainActor
struct ApplicationEnvironment {
    var bundleURL = Bundle.main.bundleURL
    var permissionService = PermissionService()
    var makeModules: (@MainActor () -> [DeskMoteModuleToggle])?
    var verifyInstallation: (@MainActor ([DeskMoteModuleToggle]) -> Void)?
    var moduleSessionIsActive: @MainActor () -> Bool = {
        let session = CGSessionCopyCurrentDictionary() as NSDictionary?
        return session?["kCGSSessionOnConsoleKey"] as? Bool ?? true
    }
    var moduleSessionNotifications = NSWorkspace.shared.notificationCenter
    var retirePreviousInstances: @MainActor @Sendable () -> (@MainActor @Sendable () async -> Bool)? = {
        PreviousInstances.retire()
    }
    var resetAppearance: @MainActor @Sendable () -> Void = { NSApp.appearance = nil }
    var setActivationPolicy: @MainActor @Sendable (NSApplication.ActivationPolicy) -> Void = { _ = NSApp.setActivationPolicy($0) }
    var activateApplication: @MainActor @Sendable () -> Void = { NSApp.activate(ignoringOtherApps: true) }
    var terminate: @MainActor @Sendable () -> Void = { NSApp.terminate(nil) }
    var makeStatusItem: @MainActor @Sendable () -> any StatusItemPresenting = { NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength) }
    var makePermissionWindow: @MainActor @Sendable (NSRect, NSWindow.StyleMask) -> NSWindow = {
        NSWindow(contentRect: $0, styleMask: $1, backing: .buffered, defer: false)
    }
    var makePanels: @MainActor @Sendable (AppRuntime, StripOrderStore, DisplayTopologyStore) -> TaskbarScreenOrchestrator = {
        TaskbarScreenOrchestrator(runtime: $0, stripOrderStore: $1, displayTopologyStore: $2)
    }

}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let environment: ApplicationEnvironment
    private let startup = ApplicationStartup()
    private let desktop: DesktopSession
    private lazy var modules = ApplicationModules(environment: environment, desktop: desktop)
    private lazy var guide = PermissionGuideWindow(environment: environment)
    private lazy var launchAtLoginService = LaunchAtLoginService()
    private lazy var settingsCoordinator = SettingsCoordinator(
        launchAtLoginService: launchAtLoginService
    )
    private var permissionService: PermissionService { environment.permissionService }
    private var permissionCoordinator: PermissionRecoveryCoordinator?
    private lazy var statusMenuController = StatusMenuController(
        settingsCoordinator: settingsCoordinator,
        statusItem: environment.makeStatusItem(), modules: modules.toggles, quit: { [weak self] in
            self?.requestTermination()
        }
    )

    override convenience init() {
        var environment = ApplicationEnvironment()
        if CommandLine.arguments.dropFirst().contains("--verify-installation") {
            environment.verifyInstallation = InstallationCheck.report
        }
        self.init(environment: environment)
    }

    init(environment: ApplicationEnvironment, runtime: AppRuntime? = nil,
         displayTopologyStore: DisplayTopologyStore? = nil,
         stripOrderStore: StripOrderStore? = nil) {
        self.environment = environment
        desktop = DesktopSession(environment: environment, runtime: runtime, displayTopologyStore: displayTopologyStore,
                                 stripOrderStore: stripOrderStore)
        super.init()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if environment.verifyInstallation != nil { environment.setActivationPolicy(.prohibited) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let verifyInstallation = environment.verifyInstallation {
            verifyInstallation(modules.toggles)
            return
        }
        startup.begin(in: environment, proceed: { [weak self] location in
            self?.finishLaunching(at: location)
        }, terminate: { [weak self] in self?.requestTermination() })
    }

    private func finishLaunching(at location: AppInstallLocation) {
        let trusted = permissionService.hasRequiredPermissions()

        if !location.isTransient {
            modules.observe()
            _ = statusMenuController
        }

        let coordinator = PermissionRecoveryCoordinator(
            handler: self,
            permissionService: permissionService,
            installLocation: location
        )
        permissionCoordinator = coordinator
        coordinator.launched(trusted: trusted)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard permissionCoordinator != nil else { return false }
        guard !startup.installLocation.isTransient else { return true }
        statusMenuController.showStatusBarIcon()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard let permissionCoordinator else { return }
        permissionCoordinator.applicationDidBecomeActive()
        if !startup.installLocation.isTransient {
            modules.resumeIfActive()
            Task { @MainActor [weak self] in
                _ = await self?.settingsCoordinator.refreshLaunchAtLoginState()
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        stopApplication()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopApplication()
    }

    private func stopApplication() {
        startup.cancel()
        permissionCoordinator?.terminationRequested()
        if !startup.installLocation.isTransient { modules.stop() }
        desktop.stop()
    }
}

extension AppDelegate: PermissionEffectHandler {
    func startApp() {
        desktop.start(onReady: { modules.resumeIfActive() }, settings: settingsCoordinator,
                      canAdjust: { [weak self] in self?.permissionCoordinator?.phase == .running },
                      showMenu: { [weak self] event, view in
                          self?.statusMenuController.popUpFromTaskbar(with: event, in: view)
                      })
    }

    func setActivationPolicy(_ policy: PermissionActivationPolicy) {
        switch policy {
        case .accessory:
            environment.setActivationPolicy(.accessory)
        case .regular:
            environment.setActivationPolicy(.regular)
        }
    }

    func showGuideWindow() {
        if let permissionCoordinator { guide.show(for: permissionCoordinator) }
    }

    func openApplicationsFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications", isDirectory: true))
    }

    func terminateSelf() {
        requestTermination()
    }

    private func requestTermination() {
        environment.terminate()
    }
}
