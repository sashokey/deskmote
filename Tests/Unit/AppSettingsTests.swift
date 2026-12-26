import AppKit
import Combine
import XCTest

@MainActor
final class SettingsCoordinatorTests: XCTestCase {
    func testTaskbarTransparencyDefaultsToTrueAndPersistsBothValues() throws {
        let suite = "DeskMote.Transparency.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("retained", forKey: "legacy-key")
        let launch = LaunchServiceStub(state: .off)
        var settings = SettingsCoordinator(launchAtLoginService: launch, defaults: defaults)
        let key = "deskmote.taskbar.transparent"
        XCTAssertNil(defaults.object(forKey: key))
        XCTAssertTrue(settings.isTaskbarTransparent)

        for value in [false, true] {
            var storedBeforePublication: Bool?
            let token = settings.$isTaskbarTransparent.dropFirst().sink { _ in
                storedBeforePublication = defaults.object(forKey: key) as? Bool
            }
            settings.setTaskbarTransparent(value)
            XCTAssertEqual(storedBeforePublication, value)
            XCTAssertEqual(defaults.object(forKey: key) as? Bool, value)
            withExtendedLifetime(token) {}
            settings = SettingsCoordinator(launchAtLoginService: launch, defaults: defaults)
            XCTAssertEqual(settings.isTaskbarTransparent, value)
            XCTAssertEqual(defaults.string(forKey: "legacy-key"), "retained")
        }
    }

    func testLaunchStateWaitsForTheServiceAndTracksItsChanges() async {
        let launch = LaunchServiceStub(state: .off)
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())

        XCTAssertNil(coordinator.launchAtLoginState)
        let firstRefreshAccepted = await coordinator.refreshLaunchAtLoginState()
        XCTAssertTrue(firstRefreshAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .off)

        launch.state = .requiresApproval
        let secondRefreshAccepted = await coordinator.refreshLaunchAtLoginState()
        XCTAssertTrue(secondRefreshAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .requiresApproval)
    }

    func testLaunchFailureLeavesTheServiceStateOff() async {
        let launch = LaunchServiceStub(state: .off)
        launch.setError = TestError.failed
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())

        guard case .failure = coordinator.setLaunchAtLogin(true) else {
            return XCTFail("expected failure")
        }
        XCTAssertNil(coordinator.launchAtLoginState)
        let deadline = ContinuousClock.now + .seconds(1)
        while coordinator.launchAtLoginState == nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(coordinator.launchAtLoginState, .off)
    }

    func testLaunchSuccessWaitsForActualApprovalState() async {
        let launch = LaunchServiceStub(state: .off)
        launch.stateAfterSet = .requiresApproval
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())

        guard case .success = coordinator.setLaunchAtLogin(true) else {
            return XCTFail("expected success")
        }
        XCTAssertNil(coordinator.launchAtLoginState)
        let deadline = ContinuousClock.now + .seconds(1)
        while coordinator.launchAtLoginState == nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(coordinator.launchAtLoginState, .requiresApproval)
    }

    func testOlderLaunchRefreshCannotOverwriteNewerResult() async {
        let reader = ControlledLaunchStateReader()
        let launch = ControlledLaunchService(reader: reader)
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())

        let older = Task { await coordinator.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(1)
        let newer = Task { await coordinator.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(2)

        await reader.resume(id: 1, state: .on)
        let newerAccepted = await newer.value
        XCTAssertTrue(newerAccepted)
        await reader.resume(id: 0, state: .off)
        let olderAccepted = await older.value
        XCTAssertFalse(olderAccepted)
        XCTAssertEqual(coordinator.launchAtLoginState, .on)
    }

    func testCancelledRefreshDoesNotPublishAResult() async {
        let reader = ControlledLaunchStateReader()
        let launch = ControlledLaunchService(reader: reader)
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())
        let refresh = Task { await coordinator.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(1)
        refresh.cancel()
        await reader.resume(id: 0, state: .on)
        let accepted = await refresh.value
        XCTAssertFalse(accepted)
        XCTAssertNil(coordinator.launchAtLoginState)
    }

    func testLaunchApprovalCanOpenSystemSettings() {
        let launch = LaunchServiceStub(state: .requiresApproval)
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())
        coordinator.openLoginItemsSettings()
        XCTAssertEqual(launch.settingsOpenCount, 1)
    }

    func testDisablingLoginInvalidatesTheFormerOnState() async {
        let launch = LaunchServiceStub(state: .on)
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())
        _ = await coordinator.refreshLaunchAtLoginState()
        XCTAssertEqual(coordinator.launchAtLoginState, .on)
        guard case .success = coordinator.setLaunchAtLogin(false) else {
            return XCTFail("Expected successful disable")
        }
        XCTAssertNil(coordinator.launchAtLoginState)
        XCTAssertEqual(launch.requests, [false])
    }

}

@MainActor
final class LaunchServiceStub: LaunchAtLoginServicing {
    var state: LaunchAtLoginState
    var stateAfterSet: LaunchAtLoginState?
    var setError: (any Error)?
    private(set) var settingsOpenCount = 0
    private(set) var requests: [Bool] = []

    init(state: LaunchAtLoginState) {
        self.state = state
    }

    func currentState() async -> LaunchAtLoginState { state }

    func setEnabled(_ enabled: Bool) throws {
        requests.append(enabled)
        if let setError { throw setError }
        state = stateAfterSet ?? (enabled ? .on : .off)
    }

    func openSystemSettings() {
        settingsOpenCount += 1
    }
}

private actor ControlledLaunchStateReader {
    private var nextID = 0
    private var continuations: [Int: CheckedContinuation<LaunchAtLoginState, Never>] = [:]

    func read() async -> LaunchAtLoginState {
        let id = nextID
        nextID += 1
        return await withCheckedContinuation { continuations[id] = $0 }
    }

    func waitForReadCount(_ count: Int) async {
        while nextID < count { await Task.yield() }
    }

    func resume(id: Int, state: LaunchAtLoginState) {
        continuations.removeValue(forKey: id)?.resume(returning: state)
    }
}

@MainActor
private final class ControlledLaunchService: LaunchAtLoginServicing {
    private let reader: ControlledLaunchStateReader
    private(set) var requests: [Bool] = []

    init(reader: ControlledLaunchStateReader) {
        self.reader = reader
    }

    func currentState() async -> LaunchAtLoginState { await reader.read() }
    func setEnabled(_ enabled: Bool) throws { requests.append(enabled) }
    func openSystemSettings() {}
}

private enum TestError: Error {
    case failed
}

@MainActor
final class StatusMenuControllerTests: XCTestCase {
    private final class StatusItem: StatusItemPresenting {
        var autosaveName: NSStatusItem.AutosaveName?
        var menu: NSMenu?
        var image: NSImage?
        private var visible: Bool
        private(set) var visibilityWrites: [Bool] = []
        private(set) var imageConfigurations = 0

        var isVisible: Bool {
            get { visible }
            set { visible = newValue; visibilityWrites.append(newValue) }
        }

        init(visible: Bool = true) { self.visible = visible }

        func configureAutosaveName(_ name: NSStatusItem.AutosaveName) { autosaveName = name }

        func configureButtonImage(_ image: NSImage?) {
            self.image = image
            imageConfigurations += 1
        }
    }

    private func makeController(item: StatusItem, launch: any LaunchAtLoginServicing,
                                modules: [DeskMoteModuleToggle] = [],
                                quit: @escaping @MainActor () -> Void = {}) -> StatusMenuController {
        let coordinator = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())
        return StatusMenuController(settingsCoordinator: coordinator,
                                    statusItem: item, modules: modules, quit: quit)
    }

    func testOnlyBackgroundMenuAddsTheTransparencyItem() async throws {
        _ = NSApplication.shared
        let suite = "DeskMote.BackgroundMenu.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let launch = LaunchServiceStub(state: .off)
        let settings = SettingsCoordinator(launchAtLoginService: launch, defaults: defaults)
        let item = StatusItem()
        var layoutStarts = 0
        var scrollStarts = 0
        var fnAttempts: [Bool] = []
        var fnStops = 0
        var fnAllowed = false
        let layout = DeskMoteModuleToggle(id: "command-shift", title: "Use Shift–Command to Switch Input Sources",
            defaults: defaults, start: { _ in layoutStarts += 1; return .running }, stop: {})
        let scroll = DeskMoteModuleToggle(id: "natural-switch", title: "Auto-Switch Scroll Direction",
            defaults: defaults, start: { _ in scrollStarts += 1; return .running }, stop: {})
        let fn = DeskMoteModuleToggle(id: "fn-command", title: "Use Fn as Command", defaults: defaults,
            start: { prompt in
                fnAttempts.append(prompt)
                return fnAllowed ? .running : .unavailable
            }, stop: { fnStops += 1 })
        let controller = StatusMenuController(settingsCoordinator: settings, statusItem: item,
            modules: [layout, scroll, fn])
        let status = try XCTUnwrap(item.menu)
        let background = controller.taskbarBackgroundMenu
        let transparency = try XCTUnwrap(background.item(withTitle: "Transparent Taskbar"))
        XCTAssertFalse(status === background)
        XCTAssertEqual(background.items.prefix(3).map(\.title),
                       ["Open at Login", "Hide Status Bar Icon", "Transparent Taskbar"])
        XCTAssertEqual(background.items.filter { $0 !== transparency }.map(\.title), status.items.map(\.title))
        XCTAssertNil(status.item(withTitle: "Transparent Taskbar"))
        XCTAssertEqual(transparency.state, .on)

        func send(_ menuItem: NSMenuItem) throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(menuItem.action), to: menuItem.target, from: menuItem))
        }
        for value in [false, true] {
            try send(transparency)
            XCTAssertEqual(settings.isTaskbarTransparent, value)
            XCTAssertEqual(transparency.state, value ? .on : .off)
            controller.menuWillOpen(status)
            controller.menuWillOpen(background)
            XCTAssertEqual(settings.isTaskbarTransparent, value)
        }

        XCTAssertFalse(status.items[0] === background.items[0])
        XCTAssertFalse(status.items[1] === background.items[1])
        try send(background.items[1])
        XCTAssertEqual(status.items[1].state, .on)
        XCTAssertEqual(background.items[1].state, .on)
        try send(status.items[1])
        XCTAssertEqual(status.items[1].state, .off)
        XCTAssertEqual(background.items[1].state, .off)

        let statusModule = try XCTUnwrap(status.item(withTitle: "Use Fn as Command"))
        let backgroundModule = try XCTUnwrap(background.item(withTitle: "Use Fn as Command"))
        for (menu, toggle) in [(status, statusModule), (background, backgroundModule)] {
            let index = try XCTUnwrap(menu.items.firstIndex { $0 === toggle })
            XCTAssertGreaterThan(index, 0)
            XCTAssertEqual(menu.items[index - 1].title, "Auto-Switch Scroll Direction")
            XCTAssertEqual(toggle.state, .off)
        }
        XCTAssertFalse(statusModule === backgroundModule)
        XCTAssertFalse(defaults.bool(forKey: "deskmote.module.fn-command"))
        try send(backgroundModule)
        XCTAssertEqual(statusModule.state, .off)
        XCTAssertEqual(backgroundModule.state, .off)
        XCTAssertFalse(defaults.bool(forKey: "deskmote.module.fn-command"))
        fnAllowed = true
        try send(backgroundModule)
        XCTAssertEqual(statusModule.state, .on)
        XCTAssertEqual(backgroundModule.state, .on)
        XCTAssertTrue(defaults.bool(forKey: "deskmote.module.fn-command"))
        fn.moduleStopped(.unavailable)
        XCTAssertEqual(statusModule.state, .off)
        XCTAssertEqual(backgroundModule.state, .off)
        XCTAssertFalse(defaults.bool(forKey: "deskmote.module.fn-command"))
        try send(statusModule)
        XCTAssertEqual(statusModule.state, .on)
        XCTAssertEqual(backgroundModule.state, .on)
        try send(backgroundModule)
        XCTAssertEqual(statusModule.state, .off)
        XCTAssertEqual(backgroundModule.state, .off)
        XCTAssertFalse(defaults.bool(forKey: "deskmote.module.fn-command"))
        XCTAssertEqual(fnAttempts, [true, true, true])
        XCTAssertEqual(fnStops, 1)
        XCTAssertEqual(layoutStarts, 0)
        XCTAssertEqual(scrollStarts, 0)
        for (menu, value) in [(background, true), (status, false)] {
            let loginItem = menu.items[0]
            let deadline = ContinuousClock.now + .seconds(1)
            while !loginItem.isEnabled, ContinuousClock.now < deadline { await Task.yield() }
            try send(loginItem)
            let applied = ContinuousClock.now + .seconds(1)
            while status.items[0].state != (value ? .on : .off), ContinuousClock.now < applied { await Task.yield() }
            XCTAssertEqual(status.items[0].state, value ? .on : .off)
            XCTAssertEqual(background.items[0].state, value ? .on : .off)
        }
        XCTAssertEqual(launch.requests, [true, false])
    }

    func testInputMenuHasProductionOrder() throws {
        let suite = "DeskMote.InputOrder.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsCoordinator(launchAtLoginService: LaunchServiceStub(state: .off), defaults: defaults)
        let item = StatusItem()
        let modules = DeskMoteModuleRegistry.production()
        let controller = StatusMenuController(settingsCoordinator: settings, statusItem: item, modules: modules, quit: {})
        defer { withExtendedLifetime(controller) {} }
        let menu = try XCTUnwrap(item.menu)
        let inputs = menu.items.drop(while: { !$0.isSectionHeader }).dropFirst()
        let titles = inputs.prefix(while: { !$0.isSeparatorItem }).map(\.title)
        let expectedTitles = [
            String(localized: "Use Shift–Command to Switch Input Sources"),
            String(localized: "Auto-Switch Scroll Direction"),
            String(localized: "Use Fn as Command"),
        ]
        XCTAssertEqual(titles, expectedTitles)
        XCTAssertTrue(modules.allSatisfy { !$0.isRunning })
    }

    func testModuleMenuContainsOnlyThePopulatedInputSection() throws {
        let item = StatusItem()
        let suite = "DeskMote.ModuleMenuTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var starts = 0
        var stops = 0
        let input = DeskMoteModuleToggle(
            id: "test-input", title: "Use Shift–Command to Switch Input Sources", defaults: defaults,
            start: { _ in starts += 1; return .running }, stop: { stops += 1 }
        )
        let controller = makeController(
            item: item, launch: LaunchServiceStub(state: .off),
            modules: [input]
        )
        let menu = try XCTUnwrap(item.menu)
        XCTAssertEqual(menu.items.map(\.title), [
            "Open at Login", "Hide Status Bar Icon", "", "Input", "Use Shift–Command to Switch Input Sources",
            "", "Quit"
        ])
        XCTAssertTrue(menu.items[3].isSectionHeader)
        XCTAssertEqual(menu.items[4].state, .off)
        XCTAssertEqual(starts, 0)
        menu.performActionForItem(at: 4)
        XCTAssertEqual(menu.items[4].state, .on)
        XCTAssertEqual(starts, 1)
        menu.performActionForItem(at: 4)
        XCTAssertEqual(menu.items[4].state, .off)
        XCTAssertEqual(stops, 1)
        withExtendedLifetime(controller) {}
    }

    func testDeniedPermissionDoesNotPersistAndSuccessfulActivationRestoresOnNextLaunch() throws {
        let suite = "DeskMote.ModuleToggleTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var access = false
        var attempts: [Bool] = []
        var stops = 0
        func makeToggle() -> DeskMoteModuleToggle {
            DeskMoteModuleToggle(id: "test-access", title: "Input", defaults: defaults, start: { prompt in
                attempts.append(prompt)
                return access ? .running : .permissionRequired
            }, stop: { stops += 1 })
        }

        let first = makeToggle()
        first.restore()
        XCTAssertTrue(attempts.isEmpty)
        first.choose()
        XCTAssertFalse(first.isRunning)
        makeToggle().restore()
        XCTAssertEqual(attempts, [true])
        access = true
        first.retryWaiting()
        XCTAssertTrue(first.isRunning)
        XCTAssertEqual(attempts, [true, false])
        first.stop()
        let next = makeToggle()
        next.restore()
        XCTAssertTrue(next.isRunning)
        XCTAssertEqual(attempts, [true, false, false])
        next.choose()
        XCTAssertFalse(next.isRunning)
        XCTAssertEqual(stops, 2)
        makeToggle().restore()
        XCTAssertEqual(attempts, [true, false, false])
    }

    func testDeferredRestoreChecksSessionWhenItsTaskStarts() async throws {
        let suite = "DeskMote.DeferredSession.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "deskmote.module.fn-command")
        var active = true
        var starts = 0
        let toggle = DeskMoteModuleToggle(id: "fn-command", title: "Test", defaults: defaults,
            requiresActiveSession: true, startAction: .deferred { _ in
                starts += 1
                return .running
            }, stop: {})
        toggle.mayStartWithAccessibility = { active }
        toggle.restore()
        active = false
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertFalse(toggle.isRunning)
        XCTAssertEqual(starts, 0)
        active = true
        toggle.retryWaiting()
        let deadline = ContinuousClock.now + .seconds(1)
        while !toggle.isRunning && .now < deadline { await Task.yield() }
        XCTAssertTrue(toggle.isRunning)
        XCTAssertEqual(starts, 1)
        toggle.stop()
    }

    func testStopDuringPermissionRetry() async throws {
        let domain = "DeskMote.Retry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let key = "deskmote.module.access"
        defaults.set(true, forKey: key)
        var retryPrompts: [Bool] = []
        var retry: CheckedContinuation<DeskMoteModuleToggle.StartResult, Never>?
        var stops = 0
        var completed = false
        let toggle = DeskMoteModuleToggle(id: "access", title: "Access", defaults: defaults,
            startAction: .deferred { prompt in
                retryPrompts.append(prompt)
                if retryPrompts.count == 1 { return .permissionRequired }
                let result = await withCheckedContinuation { retry = $0 }
                completed = true
                return result
            }, stop: { stops += 1 })
        toggle.restore()
        let deadline = ContinuousClock.now + .seconds(2)
        while retryPrompts.isEmpty && .now < deadline { await Task.yield() }
        XCTAssertEqual(retryPrompts, [false])
        toggle.retryWaiting()
        while retry == nil && .now < deadline { await Task.yield() }
        let pending = try XCTUnwrap(retry)
        XCTAssertEqual(retryPrompts, [false, false])
        toggle.choose()
        pending.resume(returning: .running)
        while !completed && .now < deadline { await Task.yield() }
        XCTAssertTrue(completed)
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(toggle.isRunning)
        XCTAssertEqual(defaults.object(forKey: key) as? Bool, false)
    }

    func testCancellingDeferredStartupInvalidatesOnlyTheOldAttempt() async throws {
        let suite = "DeskMote.DeferredStartup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var completions: [CheckedContinuation<DeskMoteModuleToggle.StartResult, Never>] = []
        var stops = 0
        let key = "deskmote.module.fn-command"
        let toggle = DeskMoteModuleToggle(id: "fn-command", title: "Test", defaults: defaults,
            requiresActiveSession: true, startAction: .deferred { _ in
                await withCheckedContinuation { completions.append($0) }
            }, stop: { stops += 1 })
        toggle.choose()
        let deadline = ContinuousClock.now + .seconds(2)
        while completions.isEmpty && .now < deadline { await Task.yield() }
        XCTAssertFalse(toggle.isRunning)
        XCTAssertFalse(defaults.bool(forKey: key))
        toggle.choose()
        XCTAssertEqual(stops, 1)
        toggle.choose()
        while completions.count < 2 && .now < deadline { await Task.yield() }
        guard completions.count == 2 else {
            completions.forEach { $0.resume(returning: .unavailable) }
            return XCTFail("Second activation did not start")
        }
        completions[0].resume(returning: .running)
        await Task.yield()
        XCTAssertFalse(toggle.isRunning)
        XCTAssertFalse(defaults.bool(forKey: key))
        completions[1].resume(returning: .running)
        while !toggle.isRunning && .now < deadline { await Task.yield() }
        XCTAssertTrue(toggle.isRunning)
        XCTAssertTrue(defaults.bool(forKey: key))
        toggle.stop()
        XCTAssertEqual(stops, 2)
    }

    func testFnCommandRestoresSilentlyOnceTheAppIsReady() throws {
        let suite = "DeskMote.FnCommandRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "deskmote.module.fn-command")
        var appReady = false
        var starts: [Bool] = []
        let toggle = DeskMoteModuleToggle(id: "fn-command", title: "Use Fn as Command", defaults: defaults,
            requiresActiveSession: true, start: { prompt in
                starts.append(prompt)
                return .running
            }, stop: {})
        toggle.mayStartWithAccessibility = { appReady }

        toggle.restore()
        toggle.choose()
        toggle.retryWaiting()
        XCTAssertTrue(defaults.bool(forKey: "deskmote.module.fn-command"))
        XCTAssertFalse(toggle.isRunning)
        XCTAssertTrue(starts.isEmpty)

        appReady = true
        toggle.retryWaiting()
        toggle.retryWaiting()
        XCTAssertTrue(toggle.isRunning)
        XCTAssertEqual(starts, [false])
    }

    func testUnavailableRestoredModuleStartsOnTheNextSelection() throws {
        let suite = "DeskMote.ModuleRestoreTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "deskmote.module.test-restore")
        var starts: [Bool] = []
        let input = DeskMoteModuleToggle(id: "test-restore", title: "Input", defaults: defaults, start: { prompt in
            starts.append(prompt)
            return prompt ? .running : .unavailable
        }, stop: {})
        input.restore()
        XCTAssertFalse(input.isRunning)
        input.choose()
        XCTAssertTrue(input.isRunning)
        XCTAssertEqual(starts, [false, true])
    }

    func testReportedModuleFailureClearsTheMenuAndTheNextSelectionStartsIt() throws {
        let item = StatusItem()
        let suite = "DeskMote.ModuleFailureTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var starts = 0
        let input = DeskMoteModuleToggle(id: "test-failure", title: "Input", defaults: defaults, start: { _ in
            starts += 1
            return .running
        }, stop: {})
        let controller = makeController(item: item, launch: LaunchServiceStub(state: .off), modules: [input])
        let menu = try XCTUnwrap(item.menu)
        menu.performActionForItem(at: 4)
        XCTAssertEqual(menu.items[4].state, .on)
        input.moduleStopped(.unavailable)
        XCTAssertEqual(menu.items[4].state, .off)
        menu.performActionForItem(at: 4)
        XCTAssertEqual(menu.items[4].state, .on)
        XCTAssertEqual(starts, 2)
        withExtendedLifetime(controller) {}
    }

    func testHideActionChangesOnlyStatusItemVisibilityAndMenuRefreshDoesNotRestoreIt() throws {
        let item = StatusItem()
        let launch = LaunchServiceStub(state: .off)
        var quits = 0
        let controller = makeController(item: item, launch: launch, quit: { quits += 1 })
        let menu = try XCTUnwrap(item.menu)
        XCTAssertEqual(menu.items.map(\.title), ["Open at Login", "Hide Status Bar Icon", "", "Quit"])
        XCTAssertEqual(menu.items[1].state, .off)
        menu.performActionForItem(at: 1)
        XCTAssertFalse(item.isVisible)
        XCTAssertTrue(menu.items[1].isEnabled)
        XCTAssertEqual(menu.items[1].state, .on)
        controller.menuWillOpen(menu)
        controller.menuDidClose(menu)
        XCTAssertFalse(item.isVisible)
        XCTAssertEqual(quits, 0)
        XCTAssertTrue(launch.requests.isEmpty)
    }

    func testNativeRestoredVisibilityIsNotOverriddenAtStartup() throws {
        let item = StatusItem(visible: false)
        let controller = makeController(item: item, launch: LaunchServiceStub(state: .off))
        withExtendedLifetime(controller) {
            XCTAssertEqual(item.autosaveName, "DeskMote.StatusBarIcon")
            XCTAssertFalse(item.isVisible)
            XCTAssertTrue(item.visibilityWrites.isEmpty)
            XCTAssertEqual(item.menu?.items[1].isEnabled, true)
            XCTAssertEqual(item.menu?.items[1].state, .on)
            XCTAssertEqual(item.image?.isTemplate, true)
        }
    }

    func testRestoringTheIconReusesItsMenuAndStablePersistenceIdentity() throws {
        let item = StatusItem(visible: false)
        let controller = makeController(item: item, launch: LaunchServiceStub(state: .off))
        let menu = try XCTUnwrap(item.menu)
        controller.showStatusBarIcon()
        controller.showStatusBarIcon()
        XCTAssertTrue(item.isVisible)
        XCTAssertTrue(menu.items[1].isEnabled)
        XCTAssertEqual(menu.items[1].state, .off)
        XCTAssertTrue(item.menu === menu)
        XCTAssertEqual(item.imageConfigurations, 1)
        XCTAssertEqual(item.autosaveName, "DeskMote.StatusBarIcon")
        let restoredItem = StatusItem(visible: false)
        let restoredController = makeController(item: restoredItem, launch: LaunchServiceStub(state: .off))
        withExtendedLifetime(restoredController) {
            XCTAssertEqual(restoredItem.autosaveName, item.autosaveName)
            XCTAssertFalse(restoredItem.isVisible)
        }
    }

    func testHideMenuItemTogglesBothWaysFromEitherRestoredState() throws {
        for initiallyVisible in [false, true] {
            let item = StatusItem(visible: initiallyVisible)
            let launch = LaunchServiceStub(state: .off)
            let controller = makeController(item: item, launch: launch)
            let menu = try XCTUnwrap(item.menu)
            XCTAssertTrue(item.visibilityWrites.isEmpty)
            for expectedVisibility in [!initiallyVisible, initiallyVisible, !initiallyVisible] {
                controller.menuWillOpen(menu)
                XCTAssertTrue(menu.items[1].isEnabled)
                XCTAssertEqual(menu.items[1].state, item.isVisible ? .off : .on)
                menu.performActionForItem(at: 1)
                controller.menuDidClose(menu)
                XCTAssertEqual(item.isVisible, expectedVisibility)
                XCTAssertEqual(menu.items[1].state, expectedVisibility ? .off : .on)
                XCTAssertTrue(menu.items[1].isEnabled)
            }
            XCTAssertEqual(item.visibilityWrites, [!initiallyVisible, initiallyVisible, !initiallyVisible])
            XCTAssertTrue(launch.requests.isEmpty)
            XCTAssertTrue(item.menu === menu)
        }
    }

    func testOpeningTheSharedMenuReflectsExternalVisibilityChangesWithoutWritingThem() throws {
        let item = StatusItem()
        let controller = makeController(item: item, launch: LaunchServiceStub(state: .off))
        let menu = try XCTUnwrap(item.menu)
        for visible in [false, true] {
            item.isVisible = visible
            let writes = item.visibilityWrites
            controller.menuWillOpen(menu)
            XCTAssertEqual(menu.items[1].state, visible ? .off : .on)
            XCTAssertTrue(menu.items[1].isEnabled)
            controller.menuDidClose(menu)
            XCTAssertEqual(item.visibilityWrites, writes)
        }
    }

    func testQuitRemainsSeparateFromHidingTheIcon() throws {
        let item = StatusItem()
        var quits = 0
        let controller = makeController(item: item, launch: LaunchServiceStub(state: .off), quit: { quits += 1 })
        let menu = try XCTUnwrap(item.menu)
        withExtendedLifetime(controller) {
            menu.performActionForItem(at: 3)
            XCTAssertEqual(quits, 1)
            XCTAssertTrue(item.isVisible)
            XCTAssertTrue(item.visibilityWrites.isEmpty)
        }
    }

    func testLaunchAtLoginRechecksTheSystemBeforeActingOnTheMenu() async throws {
        _ = NSApplication.shared
        let item = StatusItem()
        let launch = LaunchServiceStub(state: .off)
        let controller = makeController(item: item, launch: launch)
        let menu = try XCTUnwrap(item.menu)
        XCTAssertFalse(menu.items[0].isEnabled)
        await waitForEnabledLoginItem(menu)
        XCTAssertEqual(menu.items[0].state, .off)
        launch.state = .on
        menu.performActionForItem(at: 0)
        await waitForLaunchRequests(1, launch: launch)
        XCTAssertEqual(launch.requests, [false])
        withExtendedLifetime(controller) {}
    }

    func testBackgroundLoginStateRefreshCannotDiscardAnAcceptedMenuAction() async throws {
        _ = NSApplication.shared
        let reader = ControlledLaunchStateReader()
        let launch = ControlledLaunchService(reader: reader)
        let item = StatusItem()
        let settings = SettingsCoordinator(launchAtLoginService: launch, defaults: TaskbarMemoryDefaults())
        let controller = StatusMenuController(settingsCoordinator: settings, statusItem: item)
        let menu = try XCTUnwrap(item.menu)
        await reader.waitForReadCount(1)
        await reader.resume(id: 0, state: .on)
        await waitForEnabledLoginItem(menu)
        menu.performActionForItem(at: 0)
        await reader.waitForReadCount(2)
        let refresh = Task { await settings.refreshLaunchAtLoginState() }
        await reader.waitForReadCount(3)
        await reader.resume(id: 2, state: .on)
        _ = await refresh.value
        await reader.resume(id: 1, state: .on)
        let deadline = ContinuousClock.now + .seconds(1)
        while launch.requests.isEmpty, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertEqual(launch.requests, [false])
        if !launch.requests.isEmpty {
            await reader.waitForReadCount(4)
            await reader.resume(id: 3, state: .off)
        }
        withExtendedLifetime(controller) {}
    }

    func testLaunchAtLoginRemainsIndependentOfIconVisibility() async throws {
        let item = StatusItem()
        let launch = LaunchServiceStub(state: .off)
        let controller = makeController(item: item, launch: launch)
        let menu = try XCTUnwrap(item.menu)
        await waitForEnabledLoginItem(menu)
        menu.performActionForItem(at: 0)
        await waitForLaunchRequests(1, launch: launch)
        XCTAssertEqual(launch.requests, [true])
        menu.performActionForItem(at: 1)
        controller.showStatusBarIcon()
        await waitForEnabledLoginItem(menu)
        menu.performActionForItem(at: 0)
        await waitForLaunchRequests(2, launch: launch)
        XCTAssertEqual(launch.requests, [true, false])
        XCTAssertTrue(item.isVisible)
    }

    private func waitForEnabledLoginItem(_ menu: NSMenu) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while !menu.items[0].isEnabled, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(menu.items[0].isEnabled)
    }

    private func waitForLaunchRequests(_ count: Int, launch: LaunchServiceStub) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while launch.requests.count < count, ContinuousClock.now < deadline { await Task.yield() }
    }
}
