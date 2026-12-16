import Combine
import Foundation

@MainActor
final class SettingsCoordinator: ObservableObject {
    @Published private(set) var launchAtLoginState: LaunchAtLoginState?
    @Published private(set) var isTaskbarTransparent: Bool

    private static let taskbarTransparencyKey = "deskmote.taskbar.transparent"
    private let defaults: UserDefaults
    private let launchAtLoginService: any LaunchAtLoginServicing
    private var launchRefreshGeneration: UInt64 = 0


    init(launchAtLoginService: any LaunchAtLoginServicing, defaults: UserDefaults = .standard) {
        self.launchAtLoginService = launchAtLoginService
        self.defaults = defaults
        isTaskbarTransparent = defaults.object(forKey: Self.taskbarTransparencyKey) as? Bool ?? true
    }

    func setTaskbarTransparent(_ value: Bool) {
        guard value != isTaskbarTransparent else { return }
        defaults.set(value, forKey: Self.taskbarTransparencyKey)
        isTaskbarTransparent = value
    }

    @discardableResult
    func refreshLaunchAtLoginState() async -> Bool {
        launchRefreshGeneration &+= 1
        let generation = launchRefreshGeneration
        let next = await launchAtLoginService.currentState()
        guard !Task.isCancelled, generation == launchRefreshGeneration else { return false }
        if launchAtLoginState != next { launchAtLoginState = next }
        return true
    }

    func setLaunchAtLogin(_ enabled: Bool) -> Result<Void, any Error> {
        launchRefreshGeneration &+= 1
        do {
            try launchAtLoginService.setEnabled(enabled)
            launchAtLoginState = nil
            refreshLaunchAtLoginStateSoon()
            return .success(())
        } catch {
            refreshLaunchAtLoginStateSoon()
            return .failure(error)
        }
    }

    func openLoginItemsSettings() {
        launchAtLoginService.openSystemSettings()
    }

    func selectLaunchAtLogin() async -> Result<Void, any Error> {
        let current = await launchAtLoginService.currentState()
        guard !Task.isCancelled else { return .success(()) }
        if current == .requiresApproval {
            launchRefreshGeneration &+= 1
            if launchAtLoginState != current { launchAtLoginState = current }
            openLoginItemsSettings()
            return .success(())
        }
        return setLaunchAtLogin(LaunchAtLoginMenuModel.requestedEnabledValue(afterSelecting: current))
    }

    private func refreshLaunchAtLoginStateSoon() {
        Task { @MainActor [weak self] in
            _ = await self?.refreshLaunchAtLoginState()
        }
    }
}
