import Foundation

@MainActor
protocol PermissionEffectHandler: AnyObject {
    func startApp()
    func setActivationPolicy(_ policy: PermissionActivationPolicy)
    func showGuideWindow()
    func openApplicationsFolder()
    func terminateSelf()
}

@MainActor
final class PermissionRecoveryCoordinator {
    private weak var handler: (any PermissionEffectHandler)?
    private let installLocation: AppInstallLocation
    private let makeModel: () -> AccessibilityPermissionModel

    private var machine = PermissionRecoveryMachine()
    private var model: AccessibilityPermissionModel?

    private var pendingEvents: [PermissionEvent] = []
    private var isDispatching = false

    var phase: PermissionPhase { machine.phase }

    init(
        handler: (any PermissionEffectHandler)?,
        permissionService: PermissionService,
        installLocation: AppInstallLocation,
        makeModel: (() -> AccessibilityPermissionModel)? = nil
    ) {
        self.handler = handler
        self.installLocation = installLocation
        self.makeModel = makeModel ?? {
            AccessibilityPermissionModel(
                permissionService: permissionService,
                installLocation: installLocation
            )
        }
    }

    func launched(trusted: Bool) {
        dispatch(.launched(location: installLocation, trusted: trusted))
    }

    func applicationDidBecomeActive() {
        model?.applicationDidBecomeActive()
    }

    func quit() {
        dispatch(.quitRequested)
    }
    func terminationRequested() { dispatch(.terminationRequested) }
    func openApplications() { handler?.openApplicationsFolder() }

    private func dispatch(_ event: PermissionEvent) {
        pendingEvents.append(event)
        guard !isDispatching else { return }
        isDispatching = true
        defer { isDispatching = false }
        while !pendingEvents.isEmpty {
            let effects = machine.handle(pendingEvents.removeFirst())
            run(effects)
        }
    }

    private func run(_ effects: [PermissionEffect]) {
        for effect in effects {
            switch effect {
            case .startApp:
                handler?.startApp()
            case let .setActivationPolicy(policy):
                handler?.setActivationPolicy(policy)
            case .showGuide:
                handler?.showGuideWindow()
            case let .startPermissionEpisode(episode):
                startEpisode(episode: episode)
            case .stopPermissionEpisode:
                stopEpisode()
            case .requestSystemPrompt:
                model?.requestSystemPromptIfNeeded()
            case .terminateSelf:
                handler?.terminateSelf()
            }
        }
    }

    private func startEpisode(episode: UInt64) {
        stopEpisode()
        let model = makeModel()
        self.model = model
        model.onGranted = { [weak self] in
            self?.dispatch(.grantObserved(episode: episode))
        }
        model.startPolling()
    }

    private func stopEpisode() {
        model?.onGranted = nil
        model?.stop()
        model = nil
    }
}
