import AppKit
import Combine
import Synchronization
import XCTest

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

@MainActor
final class PanelLifecycleTests: XCTestCase {
    private final class DetachedDockPanel: NSPanel {
        var onOrderOut: (() -> Void)?
        var onOrderFront: (() -> Void)?
        var ordered = false
        var activeSpace = true
        var fullyOccluded = false

        override var isVisible: Bool { ordered }
        override var isOnActiveSpace: Bool { activeSpace }
        override var occlusionState: NSWindow.OcclusionState { ordered && !fullyOccluded ? [.visible] : [] }

        override func orderOut(_ sender: Any?) {
            ordered = false
            onOrderOut?()
        }

        override func orderFrontRegardless() {
            ordered = true
            onOrderFront?()
        }

        override func close() {}
    }

    #if DEBUG
    #endif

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
        XCTAssertEqual(coordinator.visibilityState, .unknown)
    }

    func testBorderlessWoWHidesOnlyItsDisplayUntilItLeavesFullscreenOrLosesFocus() async throws {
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
        let orchestrator = TaskbarScreenOrchestrator(
            runtime: runtime, stripOrderStore: StripOrderStore(),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { _ in true }
        )
        defer {
            orchestrator.suspendAndRelease()
            runtime.stop()
        }
        runtime.start()
        orchestrator.start()
        let left = try XCTUnwrap(orchestrator.units.first { $0.key == "left" }?.coordinator)
        let right = try XCTUnwrap(orchestrator.units.first { $0.key == "right" }?.coordinator)
        await waitUntil { left.visibilityState == .desktop && right.visibilityState == .desktop }
        XCTAssertEqual(left.visibilityState, .desktop)
        XCTAssertEqual(right.visibilityState, .desktop)

        let bundle = "com.blizzard.worldofwarcraft"
        var game = WindowRecord(id: .init(rawValue: "cgw-4687"), appID: .init(rawValue: bundle), pid: 42,
                                bundleIdentifier: bundle, title: "World of Warcraft", bounds: leftFrame,
                                status: .active, cgWindowID: 4687, isOnDesktop: true, displayUUID: "left",
                                borderlessFullscreenFrame: leftFrame)
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.visibilityState, .fullscreen)
        XCTAssertEqual(right.visibilityState, .desktop)

        game.bounds = CGRect(x: 0, y: 30, width: 2560, height: 1410)
        game.borderlessFullscreenFrame = nil
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.visibilityState, .desktop)

        game.bounds = rightFrame
        game.displayUUID = "right"
        game.borderlessFullscreenFrame = rightFrame
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(left.visibilityState, .desktop)
        XCTAssertEqual(right.visibilityState, .fullscreen)

        game.status = .inactive
        inventory.subject.send(.init(windows: [game.id: game], orderedWindowIDs: [game.id]))
        await waitUntil { runtime.snapshot.windows[game.id] == game }
        XCTAssertEqual(right.visibilityState, .desktop)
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
            runtime: runtime, stripOrderStore: StripOrderStore(),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: store,
            topologySnapshotProvider: { topology }, startCoordinator: { _ in true }
        )
        defer {
            shouldBlock.withLock { $0 = false }
            release.signal()
            orchestrator.suspendAndRelease()
            runtime.stop()
        }
        runtime.start()
        orchestrator.start()
        let left = try XCTUnwrap(orchestrator.units.first { $0.key == "left" }?.coordinator)
        let right = try XCTUnwrap(orchestrator.units.first { $0.key == "right" }?.coordinator)
        await waitUntil { left.visibilityState == .fullscreen && right.visibilityState == .fullscreen }
        XCTAssertEqual(left.visibilityState, .fullscreen)
        XCTAssertEqual(right.visibilityState, .fullscreen)
        XCTAssertFalse(layoutReadOnMain.withLock { $0 })

        shouldBlock.withLock { $0 = true }
        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1) }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { left.visibilityState == .desktop && blocked.withLock { $0 } }

        XCTAssertTrue(blocked.withLock { $0 })
        XCTAssertEqual(left.visibilityState, .desktop)
        XCTAssertEqual(right.visibilityState, .fullscreen)
        XCTAssertEqual(inventory.frontmostRefreshes, 1)
        XCTAssertFalse(layoutReadOnMain.withLock { $0 })
    }

    func testSuspendedPanelRejectsLaterSpaceVerdict() {
        let coordinator = coordinator()
        coordinator.applySpaceFullscreen(true, source: "managed-space")
        XCTAssertEqual(coordinator.visibilityState, .fullscreen)

        coordinator.tearDown()
        coordinator.applySpaceFullscreen(false, source: "late-event")

        XCTAssertEqual(coordinator.visibilityState, .unknown)
        XCTAssertFalse(coordinator.panelsAreVisible)
    }

    func testUnavailableSpaceCannotShowPanelAndFreshDesktopRestoresDecision() {
        let coordinator = coordinator()
        coordinator.applySpaceFullscreen(false, source: "managed-space")
        XCTAssertEqual(coordinator.visibilityState, .desktop)

        coordinator.applySpaceUnavailable(source: "layout-unavailable")
        XCTAssertEqual(coordinator.visibilityState, .unknown)
        XCTAssertFalse(coordinator.visibilityState.isVisible)

        coordinator.applySpaceFullscreen(false, source: "managed-space")
        XCTAssertEqual(coordinator.visibilityState, .desktop)
    }

    func testVisibilityHideCancelsInteractionsOnceBeforeOrderingOut() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let panel = DetachedDockPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
        let popup = BehaviorPopup()
        coordinator.dockPanel = panel
        coordinator.taskbarView = TaskbarView(frame: .zero, popup: popup, contextMenu: BehaviorMenu())
        coordinator.panelsAreVisible = true
        var effects: [String] = []
        popup.onDismiss = { effects.append("cancel interaction") }
        panel.onOrderOut = { effects.append("order out") }

        coordinator.applySpaceFullscreen(true, source: "managed-space")
        coordinator.applySpaceFullscreen(true, source: "duplicate")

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
        XCTAssertNil(coordinator.panelCurrentScreen(panel: panel))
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

        coordinator.applySpaceFullscreen(false, source: "managed-space")

        XCTAssertEqual(coordinator.visibilityState, .desktop)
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
        coordinator.applySpaceFullscreen(false, source: "managed-space")
        popup.present(content: NSView(), frame: .zero, anchorWindow: nil)
        XCTAssertTrue(popup.isPresented)

        coordinator.spaceWillChange()

        XCTAssertFalse(popup.isPresented)
        XCTAssertEqual(coordinator.visibilityState, .desktop)
        coordinator.tearDown()
    }

    func testHeightAdjustmentReceivesOnlyTheVisibleSmallPanelOnActiveSpace() {
        let coordinator = coordinator()
        defer { coordinator.tearDown() }
        let frame = CGRect(x: 0, y: 0, width: 800, height: TaskbarMetrics.height)
        let panel = DetachedDockPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        coordinator.dockPanel = panel
        coordinator.applySpaceFullscreen(false, source: "managed-space")
        coordinator.panelsAreVisible = true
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
        coordinator.applySpaceFullscreen(true, source: "managed-space")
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

        let cached = TaskbarScreenOrchestrator.adjustmentDisplays(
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
        let native = TaskbarScreenOrchestrator.adjustmentDisplays(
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
        var topology = two
        let layouts: TaskbarSpaceStore.Layouts = ["Main": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)]
        var modesAtPresentation: [Bool] = []
        let orchestrator = TaskbarScreenOrchestrator(runtime: runtime, stripOrderStore: StripOrderStore(defaults: defaults),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology),
            spaceStore: TaskbarSpaceStore(read: { _ in .init(layouts: layouts) }, notifications: NotificationCenter()),
            topologySnapshotProvider: { topology }, startCoordinator: { coordinator in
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
        defer { orchestrator.suspendAndRelease(); runtime.stop() }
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

        topology = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(orchestrator.units.map(\.key), [nil])
        let beforeReconnect = modesAtPresentation.count
        topology = two
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        await waitUntil { modesAtPresentation.count > beforeReconnect }
        XCTAssertEqual(Array(modesAtPresentation.dropFirst(beforeReconnect)), [false])
        let restored = try XCTUnwrap(orchestrator.units.first(where: { $0.key == display })?.coordinator.dockPanel)
        XCTAssertFalse(firstPanels.contains { $0 === restored })
    }

    func testDisplayDisconnectAndReconnectRebuildUnitsWithoutShowingPanels() {
        var snapshot = ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)
        var starts = 0
        let orchestrator = TaskbarScreenOrchestrator(runtime: AppRuntime(tracker: PanelInventory()),
            stripOrderStore: StripOrderStore(),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: snapshot),
            spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
            topologySnapshotProvider: { snapshot }, startCoordinator: { _ in starts += 1; return true })
        orchestrator.start()
        XCTAssertTrue(orchestrator.units.isEmpty)
        snapshot = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(orchestrator.units.map(\.key), ["A", "B"])
        XCTAssertEqual(starts, 2)
        snapshot = ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(orchestrator.units.isEmpty)
        orchestrator.suspendAndRelease()
    }

    private func coordinator(placement: TaskbarUnitPlacement = .primary,
                             screens: @escaping @MainActor () -> [NSScreen] = { [] },
                             mainScreen: @escaping @MainActor () -> NSScreen? = { nil }) -> PanelCoordinator {
        PanelCoordinator(placement: placement, runtime: AppRuntime(tracker: PanelInventory()),
                         stripOrderStore: StripOrderStore(),
                         displayTopologyStore: DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
                            physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)),
                         screenProvider: screens, mainScreenProvider: mainScreen)
    }

    private func waitUntil(_ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
    }
}
