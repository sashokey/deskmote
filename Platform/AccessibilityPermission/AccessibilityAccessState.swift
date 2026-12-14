import Foundation

@MainActor
final class AccessibilityPermissionModel {
    nonisolated static let pollInterval: TimeInterval = 1

    var onGranted: (() -> Void)?

    private let permissionService: PermissionService
    private let installLocation: AppInstallLocation
    private var timer: Timer?
    private var didRequestPrompt = false
    private var didNotifyGranted = false

    init(
        permissionService: PermissionService = PermissionService(),
        installLocation: AppInstallLocation
    ) {
        self.permissionService = permissionService
        self.installLocation = installLocation
    }

    func startPolling() {
        guard installLocation.allowsAccessibilityPrompt, !didNotifyGranted else { return }
        checkNow()
        guard !didNotifyGranted, timer == nil else { return }

        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.checkNow() }
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func requestSystemPromptIfNeeded() {
        guard installLocation.allowsAccessibilityPrompt,
              !didNotifyGranted,
              !didRequestPrompt else { return }
        didRequestPrompt = true
        permissionService.requestAccessibilityPermission()
    }

    func applicationDidBecomeActive() {
        checkNow()
    }

    func checkNow() {
        guard installLocation.allowsAccessibilityPrompt, !didNotifyGranted else { return }

        guard permissionService.hasRequiredPermissions() else { return }
        didNotifyGranted = true
        stop()
        let callback = onGranted
        onGranted = nil
        callback?()
    }

    isolated deinit { stop() }

    func stop() {
        timer?.invalidate()
        timer = nil
    }
}
