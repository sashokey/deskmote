import AppKit

@MainActor
final class ModuleSession {
    private let notifications: NotificationCenter
    private let isActive: @MainActor () -> Bool
    private let restore: () -> Void
    private let retry: () -> Void
    private var observer: (any NSObjectProtocol)?
    private var needsRestore = false

    init(notifications: NotificationCenter, isActive: @escaping @MainActor () -> Bool,
         restore: @escaping () -> Void, retry: @escaping () -> Void) {
        self.notifications = notifications
        self.isActive = isActive
        self.restore = restore
        self.retry = retry
    }

    func observe() {
        guard observer == nil else { return }
        needsRestore = true
        observer = notifications.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.observer != nil else { return }
                self.resume()
            }
        }
        if isActive() { resume() }
    }

    private func resume() {
        if needsRestore {
            needsRestore = false
            restore()
        } else {
            retry()
        }
    }

    func stop() {
        needsRestore = false
        if let observer {
            notifications.removeObserver(observer)
            self.observer = nil
        }
    }

    func resumeIfActive() {
        if isActive() { resume() }
    }

    isolated deinit { stop() }
}

@MainActor
final class ApplicationModules {
    let toggles: [DeskMoteModuleToggle]
    private let session: ModuleSession

    init(environment: ApplicationEnvironment, desktop: DesktopSession) {
        let modules = environment.makeModules?() ?? DeskMoteModuleRegistry.production()
        let isActive = environment.moduleSessionIsActive
        for toggle in modules {
            toggle.mayStartWithAccessibility = { [weak desktop] in desktop?.hasStarted == true && isActive() }
        }
        toggles = modules
        session = ModuleSession(notifications: environment.moduleSessionNotifications, isActive: isActive,
                                restore: { modules.forEach { $0.restore() } },
                                retry: { modules.forEach { $0.retryWaiting() } })
    }

    func observe() {
        if !toggles.isEmpty { session.observe() }
    }

    func resumeIfActive() { session.resumeIfActive() }

    func stop() {
        session.stop()
        toggles.forEach { $0.stop() }
    }
}
