import AppKit
import XCTest
#if !DESKMOTE_BASE
@testable import DeskMoteApps
#endif

@MainActor
final class TaskbarLeadingSlotTests: XCTestCase {
    private final class DetachedPanel: NSPanel {
        override func orderFrontRegardless() {}
        override func makeKey() {}
        override func orderOut(_ sender: Any?) {}
        override func close() {}
    }

    private func makeOrchestrator(snapshot: @escaping @MainActor () -> ScreenTopologySnapshot) -> TaskbarScreenOrchestrator {
        Self.detachedOrchestrator(runtime: AppRuntime(tracker: BehaviorInventory(BehaviorDesktop())), ordering: StripOrderStore(),
                                  topology: DisplayTopologyStore(initialSnapshot: snapshot()), snapshot: snapshot)
    }

    private static func detachedOrchestrator(runtime: AppRuntime, ordering: StripOrderStore, topology: DisplayTopologyStore,
                                             snapshot: @escaping @MainActor () -> ScreenTopologySnapshot) -> TaskbarScreenOrchestrator {
        TaskbarScreenOrchestrator(runtime: runtime, stripOrderStore: ordering, displayTopologyStore: topology,
                                 spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
                                 topologySnapshotProvider: snapshot, startCoordinator: startPanel, windowAdjustmentEnabled: false)
    }

    private static func startPanel(_ coordinator: PanelCoordinator) -> Bool {
        coordinator.setupDockPanel(makeTaskbarView: {
            TaskbarView(frame: $0, popup: BehaviorPopup(), contextMenu: BehaviorMenu())
        }, makeDockPanel: makePanel)
    }

    private static func makePanel(_ frame: CGRect) -> NSPanel {
        DetachedPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    }

    func testDesktopKeepsSuppliedPanelAttachment() async throws {
        _ = try XCTUnwrap(NSScreen.main)
        let marker = NSView()
        let calls = MainActorFixture(0)
        let panels = MainActorFixture<TaskbarScreenOrchestrator?>(nil)
        let fixture = ApplicationBehaviorTests.Fixture(trusted: true, configureEnvironment: { environment, _ in
            environment.makePanels = { runtime, order, topology in
                let orchestrator = Self.detachedOrchestrator(runtime: runtime, ordering: order, topology: topology) {
                    ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [], attributionTable: .empty)
                }
                orchestrator.leadingSlotFactory = { _ in
                    calls.value += 1
                    return TaskbarLeadingSlot(view: marker, leadingInset: 41, isPresented: { false },
                                              update: { _, _ in }, dismiss: { _ in })
                }
                panels.value = orchestrator
                return orchestrator
            }
        })
        defer { fixture.stop() }
        fixture.launch()
        let deadline = ContinuousClock.now + .seconds(3)
        while panels.value?.units.first == nil && .now < deadline {
            try await Task.sleep(for: .milliseconds(2))
        }
        let content = try XCTUnwrap(panels.value?.units.first?.coordinator.taskbarView?.taskbarContent)
        XCTAssertTrue(content.subviews.contains { $0 === marker })
        XCTAssertEqual(calls.value, 1)
    }

    private func visibleContent(of coordinator: PanelCoordinator) throws -> TaskbarContentView {
        let presenter = try XCTUnwrap(coordinator.taskbarPresenter)
        coordinator.presentation.assumeVisibleForTesting()
        presenter.setPanelVisible(true)
        return try XCTUnwrap(coordinator.taskbarView?.taskbarContent)
    }

    func testWindowClickWithNoAttachment() throws {
        let panels = makeOrchestrator {
            ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [], attributionTable: .empty)
        }
        panels.leadingSlotFactory = nil
        panels.start()
        defer { panels.stop() }
        let content = try visibleContent(of: XCTUnwrap(panels.units.first?.coordinator))
        let windows = ["document", "notes"].enumerated().map { index, name in
            let record = WindowRecord(id: WindowID(rawValue: name), appID: AppID(rawValue: "editor"), pid: 103,
                                      bundleIdentifier: "test.editor", title: name, bounds: nil, status: .inactive,
                                      cgWindowID: UInt32(400 + index), groupID: name)
            return TaskbarWindowPresentation(item: StripItem(record: record), title: name, isActive: false)
        }
        var activated: [String] = []
        content.actions.toggle = { activated.append($0.windowID.rawValue) }
        content.update(groups: [TaskbarGroupPresentation(id: "test.editor", name: "Editor", windows: windows)])
        content.layoutSubtreeIfNeeded()
        let buttons = content.buttonViews.values.sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(buttons.count, 2)
        let first = try XCTUnwrap(buttons.first)
        let second = try XCTUnwrap(buttons.last)
        XCTAssertFalse(content.subviews.contains { $0.accessibilityIdentifier() == "DeskMote.Apps" })
        XCTAssertEqual(first.frame.minX, 10)
        XCTAssertEqual(second.frame.minX - first.frame.maxX, 2)
        XCTAssertEqual(TaskbarMetrics.trailingInset, 10)
        first.clickForTesting()
        XCTAssertEqual(activated, ["document"])
    }

    #if DESKMOTE_BASE
    func testBaseUsesOriginalInsetAndHasNoLeadingSlot() throws {
        _ = try XCTUnwrap(NSScreen.main)
        var called = false
        let initial = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [], attributionTable: .empty)
        let orchestrator = makeOrchestrator { initial }
        orchestrator.leadingSlotFactory = DeskMoteModuleRegistry.makeLeadingSlotFactory {
            called = true
            return { _ in
                TaskbarLeadingSlot(view: NSView(), leadingInset: 41, isPresented: { false },
                                  update: { _, _ in }, dismiss: { _ in })
            }
        }
        defer { orchestrator.stop() }
        orchestrator.start()
        let content = try XCTUnwrap(orchestrator.units.first?.coordinator.taskbarView?.taskbarContent)
        XCTAssertFalse(called)
        XCTAssertFalse(content.subviews.contains { $0.accessibilityIdentifier() == "DeskMote.Apps" })
        XCTAssertEqual(TaskbarMetrics.leadingInset, 10)
        XCTAssertEqual(TaskbarMetrics.trailingInset, 10)
        XCTAssertEqual(TaskbarMetrics.buttonSpacing, 2)
    }
    #endif

    #if !DESKMOTE_BASE
    func testMenuOwnerSurvivesOtherDisplayRemoval() throws {
        func topology(_ keys: [String]) -> ScreenTopologySnapshot {
            ScreenTopologySnapshot(physicalDisplayCount: keys.count, identifiedDisplayUUIDs: keys, attributionTable: .empty)
        }
        let initial = topology(["A", "B"])
        let panels = TaskbarPanelSet(runtime: AppRuntime(tracker: BehaviorInventory(BehaviorDesktop())),
                                     stripOrderStore: StripOrderStore(), displayTopologyStore: DisplayTopologyStore(initialSnapshot: initial),
                                     spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
                                     startCoordinator: Self.startPanel)
        let apps = AppsModule(store: makeAppsFixtureStore(), appearance: appsTaskbarAppearance,
                              makePanel: Self.makePanel, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                              observeWorkspace: false, reduceMotion: { true })
        panels.leadingSlotFactory = makeFullLeadingSlotFactory(module: apps)
        defer { panels.tearDown() }
        XCTAssertTrue(panels.rebuild(snapshot: initial))
        let removed = try XCTUnwrap(panels.units.first?.coordinator)
        let owner = try XCTUnwrap(panels.units.last?.coordinator)
        let content = try visibleContent(of: owner)
        let trigger = try XCTUnwrap(content.subviews.compactMap { $0 as? NSButton }.first)
        trigger.performClick(nil)
        XCTAssertTrue(content.hasExplicitPopup)
        XCTAssertTrue(panels.rebuild(snapshot: topology(["B"])))
        XCTAssertTrue(panels.units.first?.coordinator === owner)
        XCTAssertTrue(content.hasExplicitPopup)
        XCTAssertTrue(panels.rebuild(snapshot: initial))
        XCTAssertFalse(panels.units.first?.coordinator === removed)
        XCTAssertEqual(content.subviews.compactMap { $0 as? NSButton }.count, 1)
        owner.presentation.applySpaceFullscreen(true)
        XCTAssertFalse(content.hasExplicitPopup)
    }

    func testFullLeadingSlotPreservesFramesAndDisplayLifecycle() throws {
        _ = try XCTUnwrap(NSScreen.main)
        let snapshot = MainActorFixture(ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty))
        let orchestrator = makeOrchestrator { snapshot.value }
        let module = AppsModule(store: makeAppsFixtureStore(), appearance: appsTaskbarAppearance,
                                makePanel: Self.makePanel, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                observeWorkspace: false, reduceMotion: { true })
        orchestrator.leadingSlotFactory = DeskMoteModuleRegistry.makeLeadingSlotFactory {
            makeFullLeadingSlotFactory(module: module)
        }
        defer { orchestrator.stop() }
        orchestrator.start()
        XCTAssertTrue(orchestrator.units.isEmpty)

        snapshot.value = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"],
                                          attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertEqual(orchestrator.units.map(\.key), ["A", "B"])
        let first = try XCTUnwrap(orchestrator.units.first?.coordinator.taskbarView?.taskbarContent)
        let last = try XCTUnwrap(orchestrator.units.last?.coordinator.taskbarView?.taskbarContent)
        let firstButton = try XCTUnwrap(first.subviews.compactMap { $0 as? NSButton }.first)
        let lastButton = try XCTUnwrap(last.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertFalse(firstButton === lastButton)
        XCTAssertEqual(firstButton.frame.origin.x, 0)
        XCTAssertEqual(firstButton.frame.width, 39)
        XCTAssertEqual(AppsMenuGeometry.windowLeadingInset, 41)
        firstButton.performClick(nil)
        XCTAssertTrue(first.hasExplicitPopup)
        lastButton.performClick(nil)
        XCTAssertFalse(first.hasExplicitPopup)
        XCTAssertTrue(last.hasExplicitPopup)

        snapshot.value = ScreenTopologySnapshot(physicalDisplayCount: 0, identifiedDisplayUUIDs: [], attributionTable: .empty)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        XCTAssertTrue(orchestrator.units.isEmpty)
        XCTAssertFalse(last.hasExplicitPopup)
    }
    #endif
}
