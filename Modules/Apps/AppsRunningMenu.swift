import AppKit

@MainActor
struct AppsQuitFocusEnvironment {
    let workspaceNotifications: NotificationCenter
    let windowNotifications: NotificationCenter
    let frontmost: () -> NSRunningApplication?
    let now: () -> TimeInterval
    let schedule: (TimeInterval, @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void
    let presentMenu: (NSMenu, CGPoint, NSView) -> Bool

    static let production = AppsQuitFocusEnvironment(workspaceNotifications: NSWorkspace.shared.notificationCenter,
        windowNotifications: .default, frontmost: { NSWorkspace.shared.frontmostApplication },
        now: { ProcessInfo.processInfo.systemUptime }, schedule: { delay, action in
            let timer = Timer(timeInterval: max(delay, 0), repeats: false) { _ in
                MainActor.assumeIsolated { action() }
            }
            RunLoop.main.add(timer, forMode: .default)
            return { timer.invalidate() }
        }, presentMenu: { menu, point, view in menu.popUp(positioning: nil, at: point, in: view) })
}

struct AppsQuitFocusRecovery {
    enum Event {
        case menuClosed
        case keyResigned
        case handoff(at: TimeInterval)
        case targetTerminated(at: TimeInterval)
    }

    enum Effect: Equatable {
        case none
        case restore
        case expired
    }

    static let correlationInterval: TimeInterval = 0.5

    private var menuClosed = false
    private var keyResigned = false
    private var handoff: TimeInterval?
    private var termination: TimeInterval?
    private var finished = false

    var unmatchedDate: TimeInterval? {
        guard !finished, (handoff == nil) != (termination == nil) else { return nil }
        return handoff ?? termination
    }

    mutating func receive(_ event: Event) -> Effect {
        guard !finished else { return .none }
        switch event {
        case .menuClosed: menuClosed = true
        case .keyResigned: keyResigned = true
        case let .handoff(time): if handoff == nil { handoff = time }
        case let .targetTerminated(time): if termination == nil { termination = time }
        }
        guard let handoff, let termination else { return .none }
        if abs(handoff - termination) > Self.correlationInterval {
            finished = true
            return .expired
        }
        guard menuClosed, keyResigned else { return .none }
        finished = true
        return .restore
    }
}

@MainActor
private final class AppsRunningRootMenu: NSMenu, NSMenuDelegate {
    let identity = UUID()
    weak var intendedPanel: NSWindow?
    var presentationRevision: UInt64?
    var isClosed = false
    var onOpen: ((AppsRunningRootMenu) -> Void)?
    var onClose: ((AppsRunningRootMenu) -> Void)?

    init() {
        super.init(title: "")
        delegate = self
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        delegate = self
    }

    func menuWillOpen(_ menu: NSMenu) { onOpen?(self) }
    func menuDidClose(_ menu: NSMenu) { onClose?(self) }
}

@MainActor
private final class AppsPendingQuitFocus {
    let identity = UUID()
    let menuIdentity: UUID
    let presentationRevision: UInt64
    weak var panel: NSWindow?
    let target: NSRunningApplication
    var successor: NSRunningApplication?
    var recovery = AppsQuitFocusRecovery()
    var awaitingAcceptance = true
    var bufferedEvents: [AppsQuitFocusRecovery.Event] = []
    var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    var cancelExpiry: (@MainActor () -> Void)?
    var cancelRestore: (@MainActor () -> Void)?

    init(menu: AppsRunningRootMenu, panel: NSWindow, revision: UInt64, target: NSRunningApplication) {
        menuIdentity = menu.identity
        presentationRevision = revision
        self.panel = panel
        self.target = target
    }

    func cancel() {
        cancelExpiry?()
        cancelRestore?()
        cancelExpiry = nil
        cancelRestore = nil
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
    }
}

@MainActor
final class AppsRunningMenu {
    private let commands: AppsMenuCommands
    private let focus: AppsQuitFocusSession
    let presentMenu: (NSMenu, CGPoint, NSView) -> Bool
    private let runningWindows: (pid_t) -> [AppsWindowAction]
    private let dismiss: () -> Void

    init(commands: AppsMenuCommands, environment: AppsQuitFocusEnvironment,
         searchField: NSSearchField, pins: AppsPinnedItems,
         runningWindows: @escaping (pid_t) -> [AppsWindowAction], dismiss: @escaping () -> Void) {
        self.commands = commands
        presentMenu = environment.presentMenu
        focus = AppsQuitFocusSession(commands: commands, environment: environment, searchField: searchField, pins: pins)
        self.runningWindows = runningWindows
        self.dismiss = dismiss
    }

    func invalidate() { focus.invalidate() }

    func menu(for app: NSRunningApplication, allowsQuit: Bool, isCurrent: @escaping () -> Bool) -> NSMenu? {
        guard commands.isActive, isCurrent() else { return nil }
        let menu = AppsRunningRootMenu()
        menu.autoenablesItems = false
        menu.onOpen = { [weak self] menu in self?.focus.runningMenuOpened(menu) }
        menu.onClose = { [weak self] menu in self?.focus.runningMenuClosed(menu) }
        let windows = runningWindows(app.processIdentifier)
        for window in windows {
            let entry = commands.item(window.title) { [weak self] in
                guard let self, isCurrent() else { return }
                dismiss()
                window.activate()
            }
            entry.state = window.isActive ? .on : .off
            menu.addItem(entry)
        }
        if !windows.isEmpty { menu.addItem(.separator()) }
        if let url = app.bundleURL {
            let options = NSMenu(title: String(localized: "Options", table: "Apps"))
            options.autoenablesItems = false
            options.addItem(commands.item(String(localized: "Show in Finder", table: "Apps")) { [weak self] in
                guard let self, isCurrent() else { return }
                dismiss()
                NSWorkspace.shared.activateFileViewerSelecting([url])
            })
            let item = NSMenuItem(title: options.title, action: nil, keyEquivalent: "")
            item.submenu = options
            menu.addItem(item)
        }
        let show = app.isHidden
        let visibilityTitle = show ? String(localized: "Show", table: "Apps") : String(localized: "Hide", table: "Apps")
        menu.addItem(commands.item(visibilityTitle) { [weak self] in
            guard let self, isCurrent(), app.isHidden == show else { return }
            dismiss()
            if show { app.activate(options: []) } else { app.hide() }
        })
        if allowsQuit {
            menu.addItem(commands.item(String(localized: "Quit", table: "Apps")) { [weak self, weak menu] in
                guard let self, isCurrent() else { return }
                focus.quitRunningApplication(app, from: menu)
            })
        }
        return menu
    }

}

@MainActor
private final class AppsQuitFocusSession {
    private let commands: AppsMenuCommands
    private let environment: AppsQuitFocusEnvironment
    private let searchField: NSSearchField
    private let pins: AppsPinnedItems
    private var runningRootIdentity: UUID?
    private var pendingQuitFocus: AppsPendingQuitFocus?

    init(commands: AppsMenuCommands, environment: AppsQuitFocusEnvironment,
         searchField: NSSearchField, pins: AppsPinnedItems) {
        self.commands = commands
        self.environment = environment
        self.searchField = searchField
        self.pins = pins
    }

    func runningMenuOpened(_ menu: AppsRunningRootMenu) {
        invalidate()
        runningRootIdentity = menu.identity
        menu.isClosed = false
        menu.intendedPanel = nil
        menu.presentationRevision = nil
        guard commands.isActive, let window = searchField.attachedWindow, window.isVisible, window.isKeyWindow,
              let editor = searchField.currentEditor(), window.firstResponder === editor else { return }
        menu.intendedPanel = window
        menu.presentationRevision = commands.revision
    }

    func runningMenuClosed(_ menu: AppsRunningRootMenu) {
        menu.isClosed = true
        guard let attempt = pendingQuitFocus, attempt.menuIdentity == menu.identity else { return }
        receiveQuitFocus(.menuClosed, for: attempt)
    }

    func quitRunningApplication(_ app: NSRunningApplication, from menu: AppsRunningRootMenu?) {
        guard let menu, runningRootIdentity == menu.identity, menu.presentationRevision == commands.revision,
              let panel = menu.intendedPanel, panel === searchField.attachedWindow, panel.isVisible, canRestoreSearch(in: panel),
              environment.frontmost()?.isEqual(app) == true else {
            _ = app.terminate()
            return
        }

        cancelPendingQuitFocus()
        let attempt = AppsPendingQuitFocus(menu: menu, panel: panel, revision: commands.revision, target: app)
        pendingQuitFocus = attempt
        if menu.isClosed { receiveQuitFocus(.menuClosed, for: attempt) }
        if !panel.isKeyWindow { receiveQuitFocus(.keyResigned, for: attempt) }
        observeQuitFocus(attempt, panel: panel)
        let accepted = app.terminate()
        guard pendingQuitFocus === attempt else { return }
        guard accepted else { cancelPendingQuitFocus(); return }
        attempt.awaitingAcceptance = false
        let events = attempt.bufferedEvents
        attempt.bufferedEvents.removeAll()
        for event in events { receiveQuitFocus(event, for: attempt) }
    }

    private func observeQuitFocus(_ attempt: AppsPendingQuitFocus, panel: NSWindow) {
        let workspace = environment.workspaceNotifications
        let windows = environment.windowNotifications
        let identity = attempt.identity
        let activation = workspace.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.quitFocusAppActivated(app, attemptID: identity) }
        }
        let termination = workspace.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.quitFocusAppTerminated(app, attemptID: identity) }
        }
        let resignation = windows.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let attempt = self.pendingQuitFocus, attempt.identity == identity else { return }
                self.receiveQuitFocus(.keyResigned, for: attempt)
            }
        }
        attempt.observers = [(workspace, activation), (workspace, termination), (windows, resignation)]
    }

    private func quitFocusAppActivated(_ app: NSRunningApplication?, attemptID: UUID) {
        guard let attempt = pendingQuitFocus, attempt.identity == attemptID, let app else { return }
        if let successor = attempt.successor {
            if !successor.isEqual(app) { cancelPendingQuitFocus() }
            return
        }
        if attempt.target.isEqual(app) { return }
        guard app.processIdentifier != attempt.target.processIdentifier else { cancelPendingQuitFocus(); return }
        attempt.successor = app
        receiveQuitFocus(.handoff(at: environment.now()), for: attempt)
    }

    private func quitFocusAppTerminated(_ app: NSRunningApplication?, attemptID: UUID) {
        guard let attempt = pendingQuitFocus, attempt.identity == attemptID, let app else { return }
        if attempt.target.isEqual(app) {
            receiveQuitFocus(.targetTerminated(at: environment.now()), for: attempt)
        } else if app.processIdentifier == attempt.target.processIdentifier {
            cancelPendingQuitFocus()
        }
    }

    private func receiveQuitFocus(_ event: AppsQuitFocusRecovery.Event, for attempt: AppsPendingQuitFocus) {
        guard pendingQuitFocus === attempt else { return }
        if attempt.awaitingAcceptance {
            attempt.bufferedEvents.append(event)
            return
        }
        let identity = attempt.identity
        switch attempt.recovery.receive(event) {
        case .none:
            if let unmatched = attempt.recovery.unmatchedDate {
                if attempt.cancelExpiry == nil {
                    let delay = AppsQuitFocusRecovery.correlationInterval - (environment.now() - unmatched)
                    attempt.cancelExpiry = environment.schedule(max(0, delay)) { [weak self] in
                        guard let self, let attempt = self.pendingQuitFocus, attempt.identity == identity,
                              attempt.recovery.unmatchedDate != nil else { return }
                        self.cancelPendingQuitFocus()
                    }
                }
            } else {
                attempt.cancelExpiry?()
                attempt.cancelExpiry = nil
            }
        case .expired:
            cancelPendingQuitFocus()
        case .restore:
            attempt.cancelExpiry?()
            attempt.cancelExpiry = nil
            attempt.cancelRestore = environment.schedule(0) { [weak self] in self?.restoreQuitFocus(attemptID: identity) }
        }
    }

    private func restoreQuitFocus(attemptID: UUID) {
        guard let attempt = pendingQuitFocus, attempt.identity == attemptID else { return }
        defer { if pendingQuitFocus === attempt { cancelPendingQuitFocus() } }
        guard commands.isActive, commands.revision == attempt.presentationRevision,
              runningRootIdentity == attempt.menuIdentity, !searchField.isHiddenOrHasHiddenAncestor,
              let panel = attempt.panel, panel === searchField.attachedWindow, panel.isVisible, canRestoreSearch(in: panel),
              let successor = attempt.successor, environment.frontmost()?.isEqual(successor) == true else { return }

        cancelPendingQuitFocus()
        if !panel.isKeyWindow { panel.makeKey() }
        if searchField.currentEditor() == nil || panel.firstResponder !== searchField.currentEditor() { panel.makeFirstResponder(searchField) }
    }

    private func canRestoreSearch(in panel: NSWindow) -> Bool {
        guard pins.folderID == nil, !searchField.isHiddenOrHasHiddenAncestor else { return false }
        guard let responder = panel.firstResponder else { return true }
        if responder === panel || responder === searchField { return true }
        return searchField.currentEditor() === responder
    }

    isolated deinit { cancelPendingQuitFocus() }

    func invalidate() {
        runningRootIdentity = nil
        cancelPendingQuitFocus()
    }

    private func cancelPendingQuitFocus() {
        let pending = pendingQuitFocus
        pendingQuitFocus = nil
        pending?.cancel()
    }
}
