import AppKit
import ApplicationServices
import Combine
import Synchronization
import XCTest
@testable import DeskMoteApps

@MainActor
private final class PanelInventory: WindowInventoryTracking {
    let subject: CurrentValueSubject<DockSnapshot, Never>
    var snapshots: AnyPublisher<DockSnapshot, Never> { subject.eraseToAnyPublisher() }
    private(set) var frontmostRefreshes = 0

    init(_ initial: DockSnapshot = .empty) { subject = CurrentValueSubject(initial) }
    func start() {}
    func stop() {}
    func refreshFrontmostWindow() { frontmostRefreshes += 1 }
}

private final class PanelActionRecorder: WindowActionExecuting {
    let targets = Mutex<[WindowActionIdentity]>([])

    func execute(_ request: PlatformActionRequest, snapshot: DockSnapshot, forcedMinimizedPrior: Bool,
                 cancellation: OperationCancellation, onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> Bool {
        guard request.kind == .activateWindow, let id = request.windowID, let target = snapshot.windows[id]?.actionIdentity else {
            return false
        }
        targets.withLock { $0.append(target) }
        return true
    }
}

@MainActor
final class PanelLifecycleTests: XCTestCase {
    func testSharedSpaceLayoutIsUsedOnlyForUnambiguousPanelFallbacks() {
        let local = SpaceLayoutSnapshot(orderedSpaceIDs: [2], fullscreenSpaceIDs: [], currentSpaceID: 2)
        let main = SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [1], currentSpaceID: 1)
        let single = PanelSpaceLayouts(layouts: ["A": local], panelCount: 1)
        XCTAssertEqual(single.layout(for: nil), local)
        XCTAssertNil(single.layout(for: "B"))
        let shared = PanelSpaceLayouts(layouts: ["Main": main], panelCount: 2)
        XCTAssertEqual(shared.layout(for: "B"), main)
        let separate = PanelSpaceLayouts(layouts: ["A": local, "Main": main], panelCount: 2)
        XCTAssertEqual(separate.layout(for: "A"), local)
        XCTAssertNil(separate.layout(for: "B"))
        XCTAssertNil(separate.layout(for: nil))
    }

    final class DetachedDockPanel: NSPanel {
        var onOrderOut: (() -> Void)?
        var onOrderFront: (() -> Void)?
        var ordered = false
        var activeSpace = true
        var fullyOccluded = false
        private var focused = false
        private(set) var responderRequests: [ObjectIdentifier] = []

        override var isVisible: Bool { ordered }
        override var isKeyWindow: Bool { focused }
        override var isOnActiveSpace: Bool { activeSpace }
        override var occlusionState: NSWindow.OcclusionState { ordered && !fullyOccluded ? [.visible] : [] }

        override func orderOut(_ sender: Any?) {
            ordered = false
            focused = false
            onOrderOut?()
        }

        override func orderFrontRegardless() {
            ordered = true
            onOrderFront?()
        }

        override func close() {}

        override func makeKey() { focused = true }

        override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
            if let responder { responderRequests.append(ObjectIdentifier(responder)) }
            return super.makeFirstResponder(responder)
        }
    }

    func testInitialPresentationWaitsForConfirmedDesktop() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let panel = DetachedDockPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        coordinator.dockPanel = panel
        var frontOrders = 0
        panel.onOrderFront = { frontOrders += 1 }

        coordinator.presentInitialPanels()

        XCTAssertEqual(frontOrders, 0)
        XCTAssertFalse(coordinator.panelsAreVisible)
        XCTAssertEqual(coordinator.presentation.visibilityState, .unknown)
    }

    func testBorderlessWindowOnlyHidesItsDisplayUntilResizeOrFocusLoss() async throws {
        let leftFrame = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        let rightFrame = leftFrame.offsetBy(dx: leftFrame.width, dy: 0)
        let topology = ScreenTopologySnapshot(
            physicalDisplayCount: 2, identifiedDisplayUUIDs: ["left", "right"],
            attributionTable: .init(displays: [.init(uuid: "left", cgFrame: leftFrame),
                                               .init(uuid: "right", cgFrame: rightFrame)], primaryUUID: "left")
        )
        let layouts: TaskbarSpaceStore.Layouts = [
            "left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
            "right": .init(orderedSpaceIDs: [2], fullscreenSpaceIDs: [], currentSpaceID: 2),
        ]
        let notifications = NotificationCenter()
        let store = TaskbarSpaceStore(read: { _ in .init(layouts: layouts) }, notifications: notifications)
        let inventory = PanelInventory()
        let runtime = AppRuntime(tracker: inventory)
        let presentation = CurrentValueSubject<SystemPresentation, Never>(.init(pid: 42, options: []))
        let orchestrator = TaskbarScreenOrchestrator(
            runtime: runtime, stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { _ in true },
            windowAdjustmentEnabled: false, presentationChanges: presentation.eraseToAnyPublisher()
        )
        defer {
            orchestrator.stop()
            runtime.stop()
        }
        runtime.start()
        orchestrator.start()
        let left = try XCTUnwrap(orchestrator.units.first { $0.key == "left" }?.coordinator)
        let right = try XCTUnwrap(orchestrator.units.first { $0.key == "right" }?.coordinator)
        await waitUntil { left.presentation.visibilityState == .desktop && right.presentation.visibilityState == .desktop }
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        XCTAssertEqual(right.presentation.visibilityState, .desktop)

        let bundle = "test.presentation"
        var game = WindowRecord(id: .init(rawValue: "cgw-4687"), appID: .init(rawValue: bundle), pid: 42,
                                bundleIdentifier: bundle, title: "Presentation", bounds: leftFrame,
                                status: .active, cgWindowID: 4687, isOnDesktop: true, displayUUID: "left",
                                borderlessFullscreenFrame: leftFrame)
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        for options: NSApplication.PresentationOptions in [.hideDock, [.autoHideDock, .autoHideMenuBar]] {
            presentation.send(.init(pid: 42, options: options))
            XCTAssertEqual(left.presentation.visibilityState, .desktop)
        }
        let immersive = SystemPresentation(pid: 42, options: [.hideDock, .hideMenuBar])
        presentation.send(.init(pid: 23, options: [.hideDock, .hideMenuBar]))
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        presentation.send(immersive)
        XCTAssertEqual(left.presentation.visibilityState, .fullscreen)
        XCTAssertEqual(right.presentation.visibilityState, .desktop)
        presentation.send(.init(pid: 42, options: []))
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        presentation.send(immersive)
        XCTAssertEqual(left.presentation.visibilityState, .fullscreen)

        game.bounds = CGRect(x: 0, y: 30, width: 2560, height: 1410)
        game.borderlessFullscreenFrame = game.bounds
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.presentation.visibilityState, .desktop)

        game.bounds = rightFrame
        game.displayUUID = "right"
        game.borderlessFullscreenFrame = rightFrame
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        XCTAssertEqual(right.presentation.visibilityState, .fullscreen)

        presentation.send(.init(pid: 23, options: [.hideDock, .hideMenuBar]))
        XCTAssertEqual(right.presentation.visibilityState, .desktop)
        presentation.send(.init(pid: 42, options: .fullScreen))
        XCTAssertEqual(right.presentation.visibilityState, .fullscreen)

        game.status = .inactive
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(right.presentation.visibilityState, .desktop)
    }

    func testConfirmedDesktopRestoresOnlyItsPanelWhileMembershipReadIsBlocked() async throws {
        let initial = [
            "left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 2),
            "right": SpaceLayoutSnapshot(orderedSpaceIDs: [3, 4], fullscreenSpaceIDs: [4], currentSpaceID: 4),
        ]
        let layouts = Mutex(initial)
        let shouldBlock = Mutex(false)
        let blocked = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let layoutReadOnMain = Mutex(false)
        let notifications = NotificationCenter()
        let store = TaskbarSpaceStore(read: { requests in
            if !requests.isEmpty, shouldBlock.withLock({ $0 }) {
                blocked.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 3)
            }
            return .init(layouts: layouts.withLock { $0 },
                         memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }))
        }, notifications: notifications, readLayouts: {
            if Thread.isMainThread { layoutReadOnMain.withLock { $0 = true } }
            return .success(layouts.withLock { $0 })
        })
        let topology = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["left", "right"],
                                              attributionTable: .empty)
        let window = WindowRecord(id: WindowID(rawValue: "left-window"), appID: AppID(rawValue: "test.editor"), pid: 42,
                                  bundleIdentifier: nil, title: "Document", bounds: nil, status: .inactive,
                                  cgWindowID: 10, isOnDesktop: true, groupID: "tabgrp-left", displayUUID: "left")
        let inventory = PanelInventory(.init(windows: [window.id: window], orderedWindowIDs: [window.id]))
        let runtime = AppRuntime(tracker: inventory)
        let orchestrator = TaskbarScreenOrchestrator(
            runtime: runtime, stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { _ in true }, windowAdjustmentEnabled: false
        )
        defer {
            shouldBlock.withLock { $0 = false }
            release.signal()
            orchestrator.stop()
            runtime.stop()
        }
        runtime.start()
        orchestrator.start()
        let left = try XCTUnwrap(orchestrator.units.first { $0.key == "left" }?.coordinator)
        let right = try XCTUnwrap(orchestrator.units.first { $0.key == "right" }?.coordinator)
        await waitUntil { left.presentation.visibilityState == .fullscreen && right.presentation.visibilityState == .fullscreen }
        XCTAssertEqual(left.presentation.visibilityState, .fullscreen)
        XCTAssertEqual(right.presentation.visibilityState, .fullscreen)
        XCTAssertFalse(layoutReadOnMain.withLock { $0 })

        shouldBlock.withLock { $0 = true }
        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1) }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { left.presentation.visibilityState == .desktop && blocked.withLock { $0 } }

        XCTAssertTrue(blocked.withLock { $0 })
        XCTAssertEqual(left.presentation.visibilityState, .desktop)
        XCTAssertEqual(right.presentation.visibilityState, .fullscreen)
        XCTAssertEqual(inventory.frontmostRefreshes, 1)
        XCTAssertFalse(layoutReadOnMain.withLock { $0 })
    }

    func testPreparedPanelShowsWithCurrentProjectionWhileMembershipIsBlocked() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let display = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let desktop = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 1)
        let fullscreen = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 2)
        let layouts = Mutex([display: desktop])
        let held = Mutex(false)
        let timedOut = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let notifications = NotificationCenter()
        let store = TaskbarSpaceStore(notifications: notifications,
            readLayouts: { .success(layouts.withLock { $0 }) },
            readMemberships: { requests, currentLayouts, _ in
                let current = currentLayouts[display]?.currentSpaceID ?? 1
                if current == 1, requests.contains(where: { $0.identity.windowID == 11 }),
                   held.withLock({ entered in
                       guard !entered else { return false }
                       entered = true
                       return true
                   }) {
                    if release.wait(timeout: .now() + 5) == .timedOut { timedOut.withLock { $0 = true } }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [current]) }),
                                      failures: []))
            })
        func window(_ title: String, _ number: UInt32) -> WindowRecord {
            let pid: pid_t = 2_000_000_000
            return WindowRecord(id: .init(rawValue: title), appID: .init(rawValue: "editor"), pid: pid,
                bundleIdentifier: nil, title: title, bounds: screen.frame, status: .inactive,
                cgWindowID: number, isOnDesktop: true, displayUUID: display,
                actionTarget: WindowActionTarget(element: AXElementKey(e: AXUIElementCreateApplication(pid))))
        }
        let old = window("Old", 10)
        let replacement = window("Replacement", 11)
        let inventory = PanelInventory(.init(windows: [old.id: old], orderedWindowIDs: [old.id]))
        let executor = PanelActionRecorder()
        let runtime = AppRuntime(tracker: inventory, actionExecutor: executor, isAppFrontmost: { _ in false })
        let topology = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [display],
            attributionTable: .init(displays: [.init(uuid: display, cgFrame: screen.frame)], primaryUUID: display))
        let orchestrator = TaskbarScreenOrchestrator(runtime: runtime,
            stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { coordinator in
                coordinator.setupDockPanel(makeDockPanel: { frame in
                    DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
                })
            }, windowAdjustmentEnabled: false)
        defer {
            release.signal()
            orchestrator.stop()
            runtime.stop()
        }
        runtime.start()
        orchestrator.start()
        let coordinator = try XCTUnwrap(orchestrator.units.first?.coordinator)
        let panel = try XCTUnwrap(coordinator.dockPanel as? DetachedDockPanel)
        let content = try XCTUnwrap(coordinator.taskbarView?.taskbarContent)
        func buttons() -> [String] { content.groups.flatMap(\.windows).map(\.id) }
        await waitUntil { panel.ordered && buttons() == ["Old"] }
        XCTAssertTrue(panel.ordered)
        XCTAssertEqual(buttons(), ["Old"])

        layouts.withLock { $0[display] = fullscreen }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil {
            coordinator.presentation.visibilityState == .fullscreen && !panel.ordered && store.snapshot.layouts[display] == fullscreen
        }
        XCTAssertEqual(coordinator.presentation.visibilityState, .fullscreen)
        XCTAssertFalse(panel.ordered)
        XCTAssertEqual(store.snapshot.layouts[display], fullscreen)

        inventory.subject.send(.init(windows: [replacement.id: replacement], orderedWindowIDs: [replacement.id]))
        await waitUntil { runtime.snapshot.windows[replacement.id]?.actionIdentity == replacement.actionIdentity }
        var shownLayouts: [Int?] = []
        var shownButtons: [[String]] = []
        panel.onOrderFront = {
            shownLayouts.append(store.activeLayouts[display]?.currentSpaceID)
            shownButtons.append(buttons())
        }
        layouts.withLock { $0[display] = desktop }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { held.withLock { $0 } && panel.ordered }
        XCTAssertTrue(held.withLock { $0 })
        XCTAssertTrue(panel.ordered)
        XCTAssertEqual(shownLayouts, [1])
        XCTAssertEqual(shownButtons, [[]])
        XCTAssertEqual(runtime.snapshot.windows[replacement.id]?.actionIdentity, replacement.actionIdentity)
        content.actions.activate(replacement.actionIdentity)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.targets.withLock { $0 }, [])
        XCTAssertFalse(timedOut.withLock { $0 })

        release.signal()
        await waitUntil { buttons() == ["Replacement"] }
        let identity = try XCTUnwrap(WindowSpaceIdentity(replacement.actionIdentity))
        XCTAssertEqual(store.snapshot.layouts[display], desktop)
        XCTAssertEqual(store.snapshot.memberships[identity], [1])
        XCTAssertTrue(store.canUseProjection(on: display, renderedSpaceRevision: store.confirmedSpaceRevision))
        XCTAssertEqual(buttons(), ["Replacement"])
        content.actions.activate(replacement.actionIdentity)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.targets.withLock { $0 }, [replacement.actionIdentity])
    }

    func testPendingPanelShowRejectsLostBindingAndRetries() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let display = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let connected = MainActorFixture([screen])
        let coordinator = coordinator(placement: .fixed(displayUUID: display),
                                      screens: { connected.value }, mainScreen: { connected.value.first })
        defer { coordinator.tearDown() }
        XCTAssertTrue(coordinator.setupDockPanel(makeDockPanel: { frame in
            DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        }))
        let panel = try XCTUnwrap(coordinator.dockPanel as? DetachedDockPanel)
        var frontOrders = 0
        panel.onOrderFront = { frontOrders += 1 }

        coordinator.presentation.applySpaceFullscreen(false)
        connected.value.removeAll()
        await flushPanelPresentation()
        XCTAssertEqual(frontOrders, 0)
        XCTAssertFalse(coordinator.panelsAreVisible)
        XCTAssertFalse(panel.ordered)

        connected.value = [screen]
        coordinator.presentation.applyPanelVisibility()
        await flushPanelPresentation()
        XCTAssertEqual(frontOrders, 1)
        XCTAssertTrue(panel.ordered)

        coordinator.presentation.applySpaceFullscreen(true)
        coordinator.presentation.applySpaceFullscreen(false)
        coordinator.presentation.applySpaceFullscreen(true)
        await flushPanelPresentation()
        XCTAssertEqual(frontOrders, 1)
        XCTAssertFalse(panel.ordered)
    }

    func testNewSpaceEventRevokesPendingShowUntilFreshLayout() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let display = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let desktop = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 1)
        let fullscreen = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 2)
        let topology = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [display],
            attributionTable: .init(displays: [.init(uuid: display, cgFrame: screen.frame)], primaryUUID: display))
        for freshLayout in [fullscreen, desktop] {
            let layout = Mutex(fullscreen)
            let holdNext = Mutex(false)
            let reading = Mutex(false)
            let release = DispatchSemaphore(value: 0)
            let notifications = NotificationCenter()
            let store = TaskbarSpaceStore(notifications: notifications, readLayouts: {
                let hold = holdNext.withLock {
                    defer { $0 = false }
                    return $0
                }
                if hold {
                    reading.withLock { $0 = true }
                    _ = release.wait(timeout: .now() + 5)
                }
                return .success([display: layout.withLock { $0 }])
            }, readMemberships: { _, _, _ in .success(.init(memberships: [:], failures: [])) })
            let runtime = AppRuntime(tracker: PanelInventory())
            var injectEvent = true
            var frontOrders = 0
            let orchestrator = TaskbarScreenOrchestrator(runtime: runtime,
                stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
                displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
                topologySnapshotProvider: { topology }, startCoordinator: { unit in
                    let existing = unit.presentation.onPanelPresentationChanged
                    unit.presentation.onPanelPresentationChanged = { [weak unit] in
                        existing?()
                        guard unit?.presentation.hasPendingPanelShow == true, injectEvent else { return }
                        injectEvent = false
                        DispatchQueue.main.async {
                            layout.withLock { $0 = freshLayout }
                            holdNext.withLock { $0 = true }
                            notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
                        }
                    }
                    return unit.setupDockPanel(makeDockPanel: { frame in
                        let panel = DetachedDockPanel(contentRect: frame, styleMask: .borderless,
                                                      backing: .buffered, defer: true)
                        panel.onOrderFront = { frontOrders += 1 }
                        return panel
                    })
                }, windowAdjustmentEnabled: false)
            defer {
                release.signal()
                orchestrator.stop()
                runtime.stop()
            }
            runtime.start()
            orchestrator.start()
            let unit = try XCTUnwrap(orchestrator.units.first?.coordinator)
            await waitUntil { unit.presentation.visibilityState == .fullscreen }
            XCTAssertEqual(unit.presentation.visibilityState, .fullscreen)
            for task in store.pendingWorkForTesting { await task.value }

            layout.withLock { $0 = desktop }
            notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
            await waitUntil { reading.withLock { $0 } && !injectEvent }
            XCTAssertTrue(reading.withLock { $0 })
            XCTAssertFalse(injectEvent)
            unit.presentation.applyPanelVisibility()
            await flushPanelPresentation()
            XCTAssertEqual(frontOrders, 0)
            XCTAssertFalse(unit.panelsAreVisible)

            release.signal()
            if freshLayout == desktop {
                await waitUntil { unit.panelsAreVisible }
                XCTAssertEqual(frontOrders, 1)
                XCTAssertTrue(unit.panelsAreVisible)
            } else {
                await waitUntil { unit.presentation.visibilityState == .fullscreen }
                XCTAssertEqual(unit.presentation.visibilityState, .fullscreen)
                XCTAssertEqual(frontOrders, 0)
                XCTAssertFalse(unit.panelsAreVisible)
            }
        }
    }

    func testSpaceEventWithUnchangedSnapshotExpiresAbsentOrderWithoutPanels() async {
        func record(_ id: String, pid: pid_t) -> WindowRecord {
            WindowRecord(id: .init(rawValue: id), appID: .init(rawValue: id), pid: pid, bundleIdentifier: nil,
                         title: id, bounds: nil, status: .inactive)
        }
        let first = record("a", pid: 41)
        let second = record("b", pid: 42)
        let inventory = PanelInventory(.init(windows: [first.id: first, second.id: second],
                                             orderedWindowIDs: [first.id, second.id]))
        let runtime = AppRuntime(tracker: inventory)
        var elapsed: TimeInterval = 1
        let order = StripOrderStore(defaults: TaskbarMemoryDefaults(), elapsed: { elapsed })
        let notifications = NotificationCenter()
        let store = TaskbarSpaceStore(read: { _ in nil }, notifications: notifications)
        let topology = ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)
        let orchestrator = TaskbarScreenOrchestrator(runtime: runtime, stripOrderStore: order,
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { _ in
                XCTFail("An empty topology must not start a panel")
                return false
            }, windowAdjustmentEnabled: false)
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.start()
        await waitUntil { order.liveOrder == ["a", "b"] }
        inventory.subject.send(.init(windows: [second.id: second], orderedWindowIDs: [second.id]))
        await waitUntil { order.hasAbsentRankMemory }
        XCTAssertEqual(order.liveOrder, ["a", "b"])
        XCTAssertTrue(order.hasAbsentRankMemory)
        XCTAssertTrue(orchestrator.units.isEmpty)
        let unchanged = store.snapshot
        elapsed += 6

        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)

        XCTAssertEqual(store.snapshot, unchanged)
        XCTAssertEqual(order.liveOrder, ["b"])
    }

    func testNativeViewModeCancelsOnFullscreenHideAndPanelStop() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let display = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let suite = "DeskMote.PanelViewModes.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var launches: [URL] = []
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [],
            openApplication: { url, _ in launches.append(url) })
        func detached(_ frame: CGRect) -> DetachedDockPanel {
            DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        }
        let popup = AppsPopupController(makePanel: detached, reduceMotion: { true })
        let module = AppsModule(store: store, appearance: appsTaskbarAppearance, makePanel: detached,
            makeMenuItem: TaskbarNativeMenuFactory.actionItem, observeWorkspace: false, reduceMotion: { true },
            makePopup: { popup })
        let coordinator = coordinator(placement: .fixed(displayUUID: display), screens: { [screen] }, mainScreen: { screen })
        coordinator.leadingSlotFactory = makeFullLeadingSlotFactory(module: module)
        defer { coordinator.tearDown() }
        XCTAssertTrue(coordinator.setupDockPanel(makeDockPanel: detached))
        coordinator.presentInitialPanels()
        coordinator.presentation.applySpaceFullscreen(false)
        await flushPanelPresentation()
        XCTAssertTrue(coordinator.panelsAreVisible)
        let content = try XCTUnwrap(coordinator.taskbarView?.taskbarContent)
        let apps = try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }
            .first { $0.accessibilityIdentifier() == "DeskMote.Apps" })

        func find(_ identifier: String, in view: NSView) -> NSView? {
            if view.identifier?.rawValue == identifier { return view }
            return view.subviews.lazy.compactMap { find(identifier, in: $0) }.first
        }
        func searchField(in view: NSView) -> NSSearchField? {
            if let search = view as? NSSearchField { return search }
            return view.subviews.lazy.compactMap { searchField(in: $0) }.first
        }
        func action(_ button: NSButton) throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        }
        func openApps() async throws -> (AppsMenuView, DetachedDockPanel, NSPopUpButton) {
            try action(apps)
            let panel = try XCTUnwrap(popup.panel as? DetachedDockPanel)
            let view = try XCTUnwrap(panel.contentView?.subviews.compactMap { $0 as? AppsMenuView }.first)
            await waitUntil { find("mode", in: view) != nil }
            let trigger = try XCTUnwrap(find("mode", in: view) as? NSPopUpButton, "All must mount a native pop-up button")
            return (view, panel, trigger)
        }

        func replay(_ item: NSMenuItem) throws {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }

        let (first, firstPanel, firstTrigger) = try await openApps()
        let search = try XCTUnwrap(searchField(in: first))
        let searchFocus = try XCTUnwrap(firstPanel.firstResponder)
        XCTAssertTrue(searchFocus === search.currentEditor())
        let old = try XCTUnwrap(firstTrigger.item(withTitle: "Grid"))
        let firstMenu = try XCTUnwrap(firstTrigger.menu)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: firstMenu)
        let beforeHide = firstPanel.responderRequests.count
        coordinator.presentation.applySpaceFullscreen(true)
        XCTAssertFalse(content.hasExplicitPopup)
        XCTAssertFalse(popup.isPresented)
        XCTAssertNil(firstTrigger.attachedWindow)
        XCTAssertFalse(firstPanel.responderRequests.dropFirst(beforeHide).contains(ObjectIdentifier(searchFocus)))
        XCTAssertFalse(firstPanel.responderRequests.dropFirst(beforeHide).contains(ObjectIdentifier(search)))

        coordinator.presentation.applySpaceFullscreen(false)
        await flushPanelPresentation()
        let (reopened, panel, trigger) = try await openApps()
        XCTAssertTrue(reopened === first)
        XCTAssertEqual(trigger.titleOfSelectedItem, "List")
        XCTAssertEqual(trigger.selectedItem?.state, .on)
        try replay(old)
        XCTAssertEqual(store.preferences.catalogMode, .list)
        XCTAssertEqual(trigger.titleOfSelectedItem, "List")

        let current = try XCTUnwrap(trigger.item(withTitle: "Category"))
        let currentMenu = try XCTUnwrap(trigger.menu)
        let restoredFocus = try XCTUnwrap(panel.firstResponder)
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: currentMenu)
        let beforeStop = panel.responderRequests.count
        reopened.stopMenuActions()
        XCTAssertNil(trigger.attachedWindow)
        XCTAssertTrue(panel.firstResponder === restoredFocus)
        XCTAssertFalse(panel.responderRequests.dropFirst(beforeStop).contains(ObjectIdentifier(restoredFocus)))
        XCTAssertFalse(panel.responderRequests.dropFirst(beforeStop).contains(ObjectIdentifier(search)))
        try replay(current)
        XCTAssertEqual(store.preferences.catalogMode, .list)
        XCTAssertTrue(store.pinboard.pins.isEmpty)
        XCTAssertTrue(launches.isEmpty)
    }

    func testSuspendedPanelRejectsLaterSpaceVerdict() {
        let coordinator = coordinator()
        coordinator.presentation.applySpaceFullscreen(true)
        XCTAssertEqual(coordinator.presentation.visibilityState, .fullscreen)

        coordinator.tearDown()
        coordinator.presentation.applySpaceFullscreen(false)

        XCTAssertEqual(coordinator.presentation.visibilityState, .unknown)
        XCTAssertFalse(coordinator.panelsAreVisible)
    }

    func testUnavailableSpaceCannotShowPanelAndFreshDesktopRestoresDecision() {
        let coordinator = coordinator()
        coordinator.presentation.applySpaceFullscreen(false)
        XCTAssertEqual(coordinator.presentation.visibilityState, .desktop)

        coordinator.presentation.applySpaceUnavailable()
        XCTAssertEqual(coordinator.presentation.visibilityState, .unknown)
        XCTAssertFalse(coordinator.presentation.visibilityState.isVisible)

        coordinator.presentation.applySpaceFullscreen(false)
        XCTAssertEqual(coordinator.presentation.visibilityState, .desktop)
    }

    func testVisibilityHideCancelsInteractionsOnceBeforeOrderingOut() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let panel = DetachedDockPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        let popup = BehaviorPopup()
        coordinator.dockPanel = panel
        coordinator.taskbarView = TaskbarView(frame: .zero, popup: popup, contextMenu: BehaviorMenu())
        coordinator.presentation.assumeVisibleForTesting()
        var effects: [String] = []
        popup.onDismiss = { effects.append("cancel interaction") }
        panel.onOrderOut = { effects.append("order out") }

        coordinator.presentation.applySpaceFullscreen(true)
        coordinator.presentation.applySpaceFullscreen(true)

        XCTAssertEqual(effects, ["cancel interaction", "order out"])
    }

    func testRelayoutWithoutAScreenCancelsInteractionsBeforeOrderingOut() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let panel = DetachedDockPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        let popup = BehaviorPopup()
        coordinator.dockPanel = panel
        coordinator.taskbarView = TaskbarView(frame: .zero, popup: popup, contextMenu: BehaviorMenu())
        var effects: [String] = []
        popup.onDismiss = { effects.append("cancel interaction") }
        panel.onOrderOut = { effects.append("order out") }

        coordinator.relayout()

        XCTAssertEqual(effects, ["cancel interaction", "order out"])
    }

    func testPanelCreationAndPlacementWaitForAnAvailableScreen() {
        let coordinator = coordinator()
        XCTAssertFalse(coordinator.start())
        XCTAssertNil(coordinator.dockPanel)
        XCTAssertNil(coordinator.currentScreen)
        let panel = DetachedDockPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        XCTAssertNil(coordinator.placement.panelCurrentScreen(panel: panel))
        coordinator.dockPanel = panel
        coordinator.relayout()
        XCTAssertFalse(panel.isVisible)
        coordinator.tearDown()
    }

    func testFixedPanelDoesNotShowOnTheFallbackDisplay() throws {
        guard let screen = NSScreen.screens.first else { throw XCTSkip("NSScreen is unavailable") }
        let coordinator = coordinator(placement: .fixed(displayUUID: UUID().uuidString),
                                      screens: { [screen] }, mainScreen: { screen })
        defer { coordinator.tearDown() }
        let panel = DetachedDockPanel(contentRect: TaskbarMetrics.panelFrame(on: screen.frame),
                                      styleMask: .borderless, backing: .buffered, defer: true)
        coordinator.dockPanel = panel
        coordinator.relayout()
        XCTAssertEqual(coordinator.currentScreen, screen)

        coordinator.presentation.applySpaceFullscreen(false)

        XCTAssertEqual(coordinator.presentation.visibilityState, .desktop)
        XCTAssertFalse(panel.ordered)
        XCTAssertFalse(coordinator.panelsAreVisible)
    }

    func testResidentPanelUsesNativeMissionControlHidingWithoutDesktopPresentation() {
        let coordinator = coordinator()
        let panel = NonConstrainingPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                                          backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        coordinator.configurePanel(panel, backgroundColor: .clear)

        XCTAssertTrue(panel.collectionBehavior.contains(.transient))
        XCTAssertFalse(panel.collectionBehavior.contains(.stationary))
        XCTAssertTrue(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.ignoresCycle))
        XCTAssertFalse(panel.isVisible)
        coordinator.tearDown()
    }

    func testDesktopSpaceChangeDismissesAnOpenPopupSynchronously() {
        let coordinator = coordinator()
        let popup = BehaviorPopup()
        coordinator.taskbarView = TaskbarView(frame: .zero, popup: popup, contextMenu: BehaviorMenu())
        coordinator.presentation.applySpaceFullscreen(false)
        popup.present(content: NSView(), frame: .zero, anchorWindow: nil)
        XCTAssertTrue(popup.isPresented)

        coordinator.presentation.spaceWillChange()

        XCTAssertFalse(popup.isPresented)
        XCTAssertEqual(coordinator.presentation.visibilityState, .desktop)
        coordinator.tearDown()
    }

    func testHeightAdjustmentReceivesOnlyTheVisibleSmallPanelOnActiveSpace() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let frame = CGRect(x: 0, y: 0, width: 800, height: TaskbarMetrics.height)
        let panel = DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        coordinator.dockPanel = panel
        coordinator.presentation.applySpaceFullscreen(false)
        coordinator.presentation.assumeVisibleForTesting()
        panel.ordered = true

        XCTAssertEqual(coordinator.visibleTaskbarFrame, frame)
        XCTAssertEqual(coordinator.visibleTaskbarFrame?.height, 32)
        panel.fullyOccluded = true
        XCTAssertNil(coordinator.visibleTaskbarFrame)
        panel.fullyOccluded = false
        XCTAssertEqual(coordinator.visibleTaskbarFrame, frame)
        panel.activeSpace = false
        XCTAssertNil(coordinator.visibleTaskbarFrame)
        panel.activeSpace = true
        coordinator.presentation.applySpaceFullscreen(true)
        XCTAssertNil(coordinator.visibleTaskbarFrame)
    }

    func testHeightDisplayUsesTopologyHitAndLiveScreenGeometry() {
        let primaryFrame = CGRect(x: 0, y: 0, width: 800, height: 700)
        let primaryVisible = CGRect(x: 0, y: 30, width: 800, height: 620)
        let secondaryFrame = CGRect(x: 800, y: 0, width: 600, height: 500)
        let historicalDisplay = WindowDisplayAttribution.Display(uuid: "A", cgFrame: primaryFrame)
        let topology = DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
            physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A"],
            attributionTable: .init(displays: [historicalDisplay], primaryUUID: "A"),
            uuidByDisplayID: [7: "A"]
        ))
        let readings = [
            DisplayIdentity.ScreenReading(id: 7, frame: primaryFrame, visibleFrame: primaryVisible),
            DisplayIdentity.ScreenReading(id: 9, frame: secondaryFrame, visibleFrame: secondaryFrame)
        ]
        let panelFrame = CGRect(x: 0, y: 2, width: 800, height: 32)
        var lookups: [CGDirectDisplayID] = []
        let resolve: (CGDirectDisplayID) -> String? = { id in
            lookups.append(id)
            return id == 7 ? "B" : nil
        }

        let cached = TaskbarHeightContext.adjustmentDisplays(
            screens: readings.lazy, panelFrames: [panelFrame], topology: topology,
            identity: .appliedTopology, resolveNativeUUID: resolve
        )
        XCTAssertEqual(lookups, [9])
        XCTAssertEqual(cached, [
            WindowAdjustmentDisplay(
                frame: primaryFrame, visibleFrame: CGRect(x: 0, y: 50, width: 800, height: 620),
                panelFrame: CGRect(x: 0, y: 666, width: 800, height: 32), displayUUID: "A"
            ),
            WindowAdjustmentDisplay(
                frame: CGRect(x: 800, y: 200, width: 600, height: 500),
                visibleFrame: CGRect(x: 800, y: 200, width: 600, height: 500), panelFrame: nil
            )
        ])
        let context = WindowHeightFallbackContext(epoch: 1, displays: cached, desktopIDs: ["A": 1])
        let overlapping = CGRect(x: 775, y: 50, width: 300, height: 650)
        XCTAssertEqual(context.display(for: overlapping), cached.last)
        XCTAssertNil(context.heightScanDisplay(for: overlapping))

        lookups.removeAll()
        let native = TaskbarHeightContext.adjustmentDisplays(
            screens: readings.lazy, panelFrames: [panelFrame], topology: topology,
            identity: .native, resolveNativeUUID: resolve
        )
        XCTAssertEqual(lookups, [7, 9])
        XCTAssertEqual(native.first?.displayUUID, "B")
    }

    func testTaskbarTransparencyUpdatesExistingAndReconnectedPanels() async throws {
        _ = NSApplication.shared
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let display = DisplayIdentity.uuidString(for: screen) else {
            throw XCTSkip("An AppKit screen is required by the detached panel fixture")
        }
        let defaultsName = "DeskMote.PanelTransparency.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        defaults.set(false, forKey: "deskmote.taskbar.transparent")
        let settings = SettingsCoordinator(launchAtLoginService: LaunchServiceStub(state: .off), defaults: defaults)
        let menu = StatusMenuController(settingsCoordinator: settings, statusItem: BehaviorStatusItem())
        let runtime = AppRuntime(tracker: PanelInventory())
        let table = WindowDisplayAttribution.Table(displays: [.init(uuid: display, cgFrame: screen.frame)], primaryUUID: nil)
        let two = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: [display], attributionTable: table)
        let topology = MainActorFixture(two)
        let layouts: TaskbarSpaceStore.Layouts = ["Main": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)]
        var modesAtPresentation: [Bool] = []
        let orchestrator = TaskbarScreenOrchestrator(runtime: runtime, stripOrderStore: StripOrderStore(defaults: defaults),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology.value),
            spaceStore: TaskbarSpaceStore(read: { _ in .init(layouts: layouts) }, notifications: NotificationCenter()),
            topologySnapshotProvider: { topology.value }, startCoordinator: { coordinator in
                guard coordinator.setupDockPanel(makeDockPanel: { frame in
                    let panel = DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
                    panel.onOrderFront = { [weak coordinator] in
                        if let mode = coordinator?.taskbarView?.isTaskbarTransparent { modesAtPresentation.append(mode) }
                    }
                    return panel
                }) else { return false }
                coordinator.presentInitialPanels()
                return true
            }, windowAdjustmentEnabled: false)
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.bindTaskbarTransparency(to: settings)
        orchestrator.start()
        await waitUntil { modesAtPresentation.count == 2 }
        XCTAssertEqual(modesAtPresentation, [false, false])

        let firstPanels = try orchestrator.units.map { try XCTUnwrap($0.coordinator.dockPanel) }
        let contents = try orchestrator.units.map { try XCTUnwrap($0.coordinator.taskbarView?.taskbarContent) }
        let window = WindowRecord(id: .init(rawValue: "test"), appID: .init(rawValue: "editor"), pid: 42,
            bundleIdentifier: "test.editor", title: "Editor", bounds: CGRect(x: 0, y: 30, width: 300, height: 200),
            status: .inactive, cgWindowID: 42, groupID: "test")
        let presentation = TaskbarWindowPresentation(item: StripItem(record: window), title: window.title, isActive: false)
        for content in contents {
            content.update(groups: [.init(id: "editor", name: "Editor", windows: [presentation])])
        }
        let buttons = try contents.map { try XCTUnwrap($0.buttonViews.values.first) }
        let action = try XCTUnwrap(menu.taskbarBackgroundMenu.item(withTitle: "Transparent Taskbar"))
        for value in [true, false] {
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(action.action), to: action.target, from: action))
            XCTAssertEqual(settings.isTaskbarTransparent, value)
            for (i, unit) in orchestrator.units.enumerated() {
                XCTAssertTrue(unit.coordinator.dockPanel === firstPanels[i])
                XCTAssertTrue(unit.coordinator.taskbarView?.taskbarContent === contents[i])
                XCTAssertTrue(contents[i].buttonViews.values.first === buttons[i])
                XCTAssertEqual(unit.coordinator.taskbarView?.isTaskbarTransparent, value)
            }
        }

        topology.value = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(orchestrator.units.map(\.key), [nil])
        let beforeReconnect = modesAtPresentation.count
        topology.value = two
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await waitUntil { modesAtPresentation.count > beforeReconnect }
        XCTAssertEqual(Array(modesAtPresentation.dropFirst(beforeReconnect)), [false])
        let restored = try XCTUnwrap(orchestrator.units.first(where: { $0.key == display })?.coordinator.dockPanel)
        XCTAssertFalse(firstPanels.contains { $0 === restored })
    }

    func testStoppedDisplaySetIgnoresReconnectAndRepeatedStarts() {
        let snapshot = ScreenTopologySnapshot(physicalDisplayCount: 2,
            identifiedDisplayUUIDs: ["A", "B"], attributionTable: .empty)
        var starts = 0
        let panels = TaskbarScreenOrchestrator(runtime: AppRuntime(tracker: PanelInventory()),
            stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: snapshot),
            spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
            topologySnapshotProvider: { snapshot }, startCoordinator: { _ in starts += 1; return true },
            windowAdjustmentEnabled: false)
        panels.start()
        panels.start()
        XCTAssertEqual(starts, 2)
        panels.stop()
        panels.start()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(panels.units.isEmpty)
        XCTAssertEqual(starts, 2)
    }

    func testDisplayDisconnectAndReconnectRebuildUnitsWithoutShowingPanels() {
        let snapshot = MainActorFixture(ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty))
        var starts = 0
        let orchestrator = TaskbarScreenOrchestrator(runtime: AppRuntime(tracker: PanelInventory()),
            stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: snapshot.value),
            spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
            topologySnapshotProvider: { snapshot.value }, startCoordinator: { _ in starts += 1; return true },
            windowAdjustmentEnabled: false)
        orchestrator.start()
        XCTAssertTrue(orchestrator.units.isEmpty)
        snapshot.value = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(orchestrator.units.map(\.key), ["A", "B"])
        XCTAssertEqual(starts, 2)
        snapshot.value = ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(orchestrator.units.isEmpty)
        orchestrator.stop()
    }

    private func coordinator(placement: TaskbarUnitPlacement = .primary,
                             screens: @escaping @MainActor () -> [NSScreen] = { [] },
                             mainScreen: @escaping @MainActor () -> NSScreen? = { nil }) -> PanelCoordinator {
        PanelCoordinator(placement: placement, runtime: AppRuntime(tracker: PanelInventory()),
                         stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
                         displayTopologyStore: DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
                            physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)),
                         screenProvider: screens, mainScreenProvider: mainScreen)
    }

    private func waitUntil(_ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
    }

    private func flushPanelPresentation() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}
