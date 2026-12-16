import AppKit
import CoreGraphics

@MainActor
public final class FnCommandModule {
    public enum StartResult: Sendable { case running, permissionRequired, unavailable }

    public var onInterruption: ((StartResult) -> Void)?
    private let notifications: NotificationCenter
    private let hasPermission: () -> Bool
    private let requestPermission: () -> Bool
    private let makeTap: () -> any FnCommandTapSession
    private var observers: [any NSObjectProtocol] = []
    private var active: (id: UUID, tap: any FnCommandTapSession)?
    private var startupID: UUID?
    private var resumption: Task<Void, Never>?
    private var sleeping = false
    private var sessionInactive = false
    private var suspended: Bool { sleeping || sessionInactive }

    public convenience init() {
        self.init(notifications: NSWorkspace.shared.notificationCenter,
                  hasPermission: CGPreflightPostEventAccess, requestPermission: CGRequestPostEventAccess,
                  makeTap: { FnCommandTap() })
    }

    init(notifications: NotificationCenter, hasPermission: @escaping () -> Bool,
         requestPermission: @escaping () -> Bool, makeTap: @escaping () -> any FnCommandTapSession) {
        self.notifications = notifications
        self.hasPermission = hasPermission
        self.requestPermission = requestPermission
        self.makeTap = makeTap
    }

    public func start(requestPermission: Bool) async -> StartResult {
        guard !Task.isCancelled, !suspended, startupID == nil, resumption == nil else { return .unavailable }
        if active != nil { return .running }
        let id = UUID()
        startupID = id
        observeWorkspace()
        let result = await activate(requestPermission: requestPermission)
        guard startupID == id else { return .unavailable }
        startupID = nil
        if result != .running { stop() }
        return result
    }

    private func activate(requestPermission: Bool) async -> StartResult {
        guard hasPermission() || (requestPermission && self.requestPermission()) else { return .permissionRequired }
        guard !Task.isCancelled, !suspended, !observers.isEmpty else { return .unavailable }

        let id = UUID()
        let tap = makeTap()
        active = (id, tap)
        let started = await tap.start(onFailure: { [weak self] in self?.tapFailed(id) })
        guard active?.id == id, started, !Task.isCancelled else { return .unavailable }
        return .running
    }

    public func stop() {
        startupID = nil
        retireTap()
        observers.forEach(notifications.removeObserver)
        observers.removeAll()
        sleeping = false
        sessionInactive = false
    }

    isolated deinit { stop() }

    private func retireTap() {
        resumption?.cancel()
        resumption = nil
        let tap = active?.tap
        active = nil
        tap?.stop()
    }

    private func tapFailed(_ id: UUID) {
        guard active?.id == id else { return }
        let result: StartResult = hasPermission() ? .unavailable : .permissionRequired
        stop()
        onInterruption?(result)
    }

    private func observeWorkspace() {
        guard observers.isEmpty else { return }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(notifications.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.workspaceChanged(name) }
            })
        }
    }

    private func workspaceChanged(_ name: Notification.Name) {
        guard !observers.isEmpty else { return }
        let wasSuspended = suspended
        switch name {
        case NSWorkspace.willSleepNotification: sleeping = true
        case NSWorkspace.didWakeNotification: sleeping = false
        case NSWorkspace.sessionDidResignActiveNotification: sessionInactive = true
        case NSWorkspace.sessionDidBecomeActiveNotification: sessionInactive = false
        default: return
        }
        if suspended {
            retireTap()
        } else if wasSuspended, startupID == nil {
            resumption = Task { [weak self] in
                guard let self, !Task.isCancelled else { return }
                let result = await activate(requestPermission: false)
                guard !Task.isCancelled else { return }
                resumption = nil
                if result != .running, !suspended {
                    stop()
                    onInterruption?(result)
                }
            }
        }
    }
}
