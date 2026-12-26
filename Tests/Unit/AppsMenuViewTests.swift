import AppKit
import Synchronization
import XCTest
@testable import DeskMoteApps

@MainActor
final class AppsMenuViewTests: XCTestCase {
    func testFooterLayoutClampsScrollAndKeepsFileManagerOutsideTheDocument() {
        let apps = (0..<12).map { AppsRunningFooter.Key.application(String($0)) }
        let layout = AppsRunningFooterLayout(bounds: CGRect(x: 0, y: 0, width: 642, height: 65))
        let overflow = layout.geometry(for: [.fileManager] + apps, preferredClipOriginX: 1000)
        XCTAssertEqual(overflow.clipOriginX, 64)
        XCTAssertEqual(overflow.scrollFrame.width, 488)
        XCTAssertEqual(overflow.buttonFrames[.fileManager]?.maxX, overflow.scrollFrame.minX)
        XCTAssertEqual(overflow.buttonFrames[apps[0]]?.minX, 0)
        let shrunk = layout.geometry(for: [.fileManager, apps[0]], preferredClipOriginX: overflow.clipOriginX)
        XCTAssertEqual(shrunk.clipOriginX, 0)
        XCTAssertEqual(shrunk.documentFrame.width, 46)
    }

    func testSearchRecomputesSameQueryAndWidthWhenCatalogURLChanges() {
        let catalog = AppsCatalogPresentation()
        let geometry = AppsCatalogGeometry(width: 642)
        let first = AppsMenuApplication(id: "editor", name: "Editor", url: URL(fileURLWithPath: "/one.app"), category: "other")
        let second = AppsMenuApplication(id: "editor", name: "Editor", url: URL(fileURLWithPath: "/two.app"), category: "other")
        catalog.replace(with: .init(installed: [first], all: [first], allUnavailable: false))
        catalog.search.setQuery("edi")
        XCTAssertEqual(catalog.search.page(in: geometry).rows, [first])
        catalog.replace(with: .init(installed: [second], all: [second], allUnavailable: false))
        XCTAssertEqual(catalog.search.page(in: geometry).rows, [second])
    }

    func testRetainedReorderCannotMoveANewFolderWithTheOriginalPinID() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let snapshot = await fixture.store.loadCatalog()
        for app in snapshot.installed { fixture.store.pinboard.pin(app) }
        let id = fixture.store.pinboard.pins[0].id
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: view.frame.size)
        let tile = try XCTUnwrap(viewWithIdentifier("pin-\(id)", in: view) as? NSButton)
        let move = try runningMenuItem("Move Later", on: tile)
        _ = fixture.store.pinboard.createFolder(from: id)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(move.action), to: move.target, from: move))
        XCTAssertEqual(fixture.store.pinboard.pins.first?.id, id)
    }

    private final class FocusView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private final class PointerPanel: NSPanel {
        var pointer = CGPoint.zero
        var simulatedBackingScale: CGFloat?
        var simulatesVisibility = false
        var simulatesKey = true
        private(set) var makeKeyCalls = 0

        override func orderFrontRegardless() {}
        override func makeKey() { makeKeyCalls += 1; simulatesKey = true }
        override var isKeyWindow: Bool { simulatesKey }
        override var isVisible: Bool { simulatesVisibility || super.isVisible }
        override var backingScaleFactor: CGFloat { simulatedBackingScale ?? super.backingScaleFactor }
    }

    private final class SizeSensitiveIcon: NSImage {
        override func draw(in rect: NSRect) {
            (rect.width == 38 ? NSColor.green : NSColor.red).setFill()
            rect.fill()
        }
    }

    private final class RunningFixture: NSRunningApplication, @unchecked Sendable {
        let suppliedIcon = NSImage(size: CGSize(width: 16, height: 16))
        private struct State: Sendable {
            var hideRequests: Int = 0
            var activateRequests: Int = 0
            var terminateRequests: Int = 0
            var acceptsTermination: Bool = true
            var onTerminate: (@MainActor @Sendable () -> Void)? = nil
            var terminatedState: Bool = false
            var activeState: Bool = false
            var hiddenState: Bool = false
            var pid: pid_t = 50_101
            var name: String = "Running Fixture"
            var identifier: String = "test.running.fixture"
            var location: URL? = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        }

        private let state = Mutex(State())

        var hideRequests: Int { state.withLock { $0.hideRequests } }
        var activateRequests: Int { state.withLock { $0.activateRequests } }
        var terminateRequests: Int { state.withLock { $0.terminateRequests } }
        var acceptsTermination: Bool {
            get { state.withLock { $0.acceptsTermination } }
            set { state.withLock { $0.acceptsTermination = newValue } }
        }
        var onTerminate: (@MainActor @Sendable () -> Void)? {
            get { state.withLock { $0.onTerminate } }
            set { state.withLock { $0.onTerminate = newValue } }
        }
        var terminatedState: Bool {
            get { state.withLock { $0.terminatedState } }
            set { state.withLock { $0.terminatedState = newValue } }
        }
        var activeState: Bool {
            get { state.withLock { $0.activeState } }
            set { state.withLock { $0.activeState = newValue } }
        }
        var hiddenState: Bool {
            get { state.withLock { $0.hiddenState } }
            set { state.withLock { $0.hiddenState = newValue } }
        }
        var pid: pid_t {
            get { state.withLock { $0.pid } }
            set { state.withLock { $0.pid = newValue } }
        }
        var name: String {
            get { state.withLock { $0.name } }
            set { state.withLock { $0.name = newValue } }
        }
        var identifier: String {
            get { state.withLock { $0.identifier } }
            set { state.withLock { $0.identifier = newValue } }
        }
        var location: URL? {
            get { state.withLock { $0.location } }
            set { state.withLock { $0.location = newValue } }
        }
        override var processIdentifier: pid_t { pid }
        override var localizedName: String? { name }
        override var bundleIdentifier: String? { identifier }
        override var activationPolicy: NSApplication.ActivationPolicy { .regular }
        override var isTerminated: Bool { terminatedState }
        override var isHidden: Bool { hiddenState }
        override var isActive: Bool { activeState }
        override var icon: NSImage? { suppliedIcon }
        override var bundleURL: URL? { location }
        override func hide() -> Bool {
            state.withLock { $0.hideRequests += 1 }
            return true
        }
        override func activate(options: NSApplication.ActivationOptions) -> Bool {
            state.withLock { $0.activateRequests += 1 }
            return true
        }
        override func terminate() -> Bool {
            state.withLock { $0.terminateRequests += 1 }
            MainActor.assumeIsolated { onTerminate?() }
            return acceptsTermination
        }
        override func isEqual(_ object: Any?) -> Bool { self === (object as? RunningFixture) }
        override var hash: Int { ObjectIdentifier(self).hashValue }
    }

    func testPinReorderingSkipsUnavailableNeighborsAndPreservesTheirSlots() async throws {
        let fixture = try makeCatalog(names: ["First", "Second"])
        defer { fixture.cleanUp() }
        let store = fixture.store
        let catalog = await store.loadCatalog()
        let first = try XCTUnwrap(catalog.installed.first { $0.name == "First" })
        let second = try XCTUnwrap(catalog.installed.first { $0.name == "Second" })
        func pinMissing(_ id: String) {
            let url = first.url.deletingLastPathComponent().appendingPathComponent(id + ".app")
            store.pinboard.pin(.init(id: id, name: id, url: url, category: "other"))
        }
        pinMissing("before")
        store.pinboard.pin(first)
        pinMissing("between")
        store.pinboard.pin(second)
        pinMissing("after")
        let firstID = store.pinboard.pins[1].id
        let folderID = try XCTUnwrap(store.pinboard.createFolder(from: store.pinboard.pins[3].id))
        let original = store.pinboard.pins
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: frame.size)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        func tile(_ id: UUID) throws -> NSButton {
            try XCTUnwrap(viewWithIdentifier("pin-\(id)", in: view) as? NSButton)
        }
        func menu(_ id: UUID) throws -> NSMenu {
            try XCTUnwrap(tile(id).menu(for: event))
        }
        XCTAssertNil(try menu(firstID).item(withTitle: "Move Earlier"))
        XCTAssertNil(try menu(folderID).item(withTitle: "Move Later"))
        try choose("Move Earlier", in: menu(folderID))
        XCTAssertLessThan(try tile(folderID).frame.minX, try tile(firstID).frame.minX)
        XCTAssertEqual(store.pinboard.pins.flatMap(\.applicationIDs), ["before", second.id, "between", first.id, "after"])
        try choose("Move Later", in: menu(folderID))
        XCTAssertLessThan(try tile(firstID).frame.minX, try tile(folderID).frame.minX)
        XCTAssertEqual(store.pinboard.pins, original)
    }

    func testDraggedPinsKeepMissingSlotsAndMatchThePreview() async throws {
        let fixture = try makeCatalog(names: ["First", "Second"])
        defer { fixture.cleanUp() }
        let store = fixture.store
        let snapshot = await store.loadCatalog()
        let first = try XCTUnwrap(snapshot.installed.first)
        let last = try XCTUnwrap(snapshot.installed.last)
        store.pinboard.pin(first)
        store.pinboard.pin(.init(id: "missing", name: "Missing", url: first.url.appendingPathExtension("disabled"), category: "other"))
        store.pinboard.pin(last)
        let catalog = AppsCatalogPresentation()
        catalog.replace(with: snapshot)
        let pins = AppsPinnedItems(store: store, catalog: catalog, commands: AppsMenuCommands(factory: TaskbarNativeMenuFactory.actionItem))
        let original = store.pinboard.pins
        let drag = try XCTUnwrap(pins.beginDrag(original[2].id, frames: [original[0].id: .zero, original[2].id: .zero]))
        pins.finishDrag(drag, drop: .insert(beside: original[0].id, after: true))
        XCTAssertEqual(store.pinboard.pins, original)
        let drop = AppsPinnedItems.Drop.insert(beside: original[0].id, after: false)
        XCTAssertEqual(drag.preview(drop: drop), [original[2].id, original[0].id])
        pins.finishDrag(drag, drop: drop)
        XCTAssertEqual(store.pinboard.pins, [original[2], original[1], original[0]])
    }

    func testDraggingPinnedTilePersistsItsNewPositionWithoutLaunchingIt() async throws {
        let fixture = try makeCatalog(names: ["One", "Three", "Two"])
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().forEach(fixture.store.pinboard.pin)
        let original = fixture.store.pinboard.pins.map(\.id)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {
            XCTFail("Dragging must not launch a pinned app")
        }
        panel.contentView = view
        try await waitForButton("One", in: view)
        let source = try XCTUnwrap(button("One", in: view))
        let destination = try XCTUnwrap(button("Two", in: view))
        let start = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
        let end = destination.convert(CGPoint(x: destination.bounds.maxX - 1, y: destination.bounds.midY), to: nil)
        func event(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1))
        }
        let up = try event(.leftMouseUp, end)
        NSApp.postEvent(up, atStart: true)
        source.mouseDown(with: try event(.leftMouseDown, start))
        source.mouseDragged(with: try event(.leftMouseDragged, end))
        XCTAssertNil(destination.layer?.animation(forKey: "apps-pin-shift"))
        source.mouseUp(with: up)
        _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true)
        XCTAssertEqual(fixture.store.pinboard.pins.map(\.id), [original[1], original[2], original[0]])
    }

    func testDroppingPinnedAppOnIconCreatesFolderAndDroppingOnFolderAddsApp() async throws {
        let fixture = try makeCatalog(names: ["One", "Two", "Three", "Four"])
        defer { fixture.cleanUp() }
        let catalog = fixture.store.installedApplications()
        let applications = try ["One", "Two", "Three", "Four"].map { name in
            try XCTUnwrap(catalog.first { $0.name == name })
        }
        applications.forEach(fixture.store.pinboard.pin)
        let original = fixture.store.pinboard.pins
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {
            XCTFail("A completed drag must not launch an app")
        }
        panel.contentView = view
        try await waitForButton("One", in: view)

        func drop(_ sourceID: UUID, on targetID: UUID) throws {
            let buttons = descendants(of: view, as: NSButton.self)
            let source = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "pin-\(sourceID)" })
            let destination = try XCTUnwrap(buttons.first { $0.identifier?.rawValue == "pin-\(targetID)" })
            let targetFrame = destination.frame
            let selection = try XCTUnwrap(destination.subviews.compactMap { $0 as? NSBox }.first)
            let start = source.convert(CGPoint(x: source.bounds.midX, y: 26), to: nil)
            let end = destination.convert(CGPoint(x: destination.bounds.midX, y: 26), to: nil)
            func event(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
                try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 0,
                                                windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                                clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1))
            }
            source.mouseDown(with: try event(.leftMouseDown, start))
            source.mouseDragged(with: try event(.leftMouseDragged, end))
            XCTAssertEqual(destination.frame, targetFrame)
            XCTAssertGreaterThan(selection.fillColor.alphaComponent, 0)
            source.mouseUp(with: try event(.leftMouseUp, end))
        }

        try drop(original[0].id, on: original[2].id)
        XCTAssertEqual(fixture.store.pinboard.pins.map(\.id), [original[1].id, original[2].id, original[3].id])
        XCTAssertEqual(fixture.store.pinboard.pins[1].applicationIDs, [applications[2].id, applications[0].id])
        XCTAssertEqual(fixture.store.pinboard.pins[1].name, "")
        try drop(original[3].id, on: original[2].id)
        XCTAssertEqual(fixture.store.pinboard.pins.map(\.id), [original[1].id, original[2].id])
        XCTAssertEqual(fixture.store.pinboard.pins[1].applicationIDs, [applications[2].id, applications[0].id, applications[3].id])
        XCTAssertEqual(makeAppsFixtureStore(defaults: fixture.defaults).pinboard.pins, fixture.store.pinboard.pins)
    }

    func testDraggingPinnedTileSlidesItsNeighborIntoTheVacatedSlot() async throws {
        let fixture = try makeCatalog(names: ["One", "Three", "Two"])
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().forEach(fixture.store.pinboard.pin)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { false }) {}
        panel.contentView = view
        try await waitForButton("One", in: view)
        let source = try XCTUnwrap(button("One", in: view))
        let neighbor = try XCTUnwrap(button("Three", in: view))
        let unaffected = try XCTUnwrap(button("Two", in: view))
        let vacatedFrame = source.frame
        let start = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
        let end = neighbor.convert(CGPoint(x: neighbor.bounds.maxX - 1, y: neighbor.bounds.midY), to: nil)
        func event(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: 1, pressure: 1))
        }

        source.mouseDown(with: try event(.leftMouseDown, start))
        source.mouseDragged(with: try event(.leftMouseDragged, end))

        XCTAssertEqual(neighbor.frame, vacatedFrame)
        XCTAssertEqual(source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil), end)
        XCTAssertNil(source.layer?.animation(forKey: "apps-pin-shift"))
        XCTAssertNil(unaffected.layer?.animation(forKey: "apps-pin-shift"))
        let movement = try XCTUnwrap(neighbor.layer?.animation(forKey: "apps-pin-shift") as? CABasicAnimation)
        let from = try XCTUnwrap((movement.fromValue as? NSValue)?.pointValue)
        let to = try XCTUnwrap((movement.toValue as? NSValue)?.pointValue)
        XCTAssertEqual(to.x - from.x, -96, accuracy: 0.01)
        XCTAssertEqual(to.y, from.y, accuracy: 0.01)
        XCTAssertGreaterThan(movement.duration, 0)
    }

    func testDraggingPinnedTileOverAClippedSlotCancelsReorder() async throws {
        let fixture = try makeCatalog(names: (0..<12).map { "App " + String(("00" + String($0)).suffix(2)) })
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().forEach(fixture.store.pinboard.pin)
        let order = fixture.store.pinboard.pins.map(\.id)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("App 07", in: view)
        let source = try XCTUnwrap(button("App 07", in: view))
        let destination = try XCTUnwrap(button("App 00", in: view))
        let scroll = try XCTUnwrap(source.enclosingScrollView)
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: 130))
        scroll.reflectScrolledClipView(clip)
        let start = source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil)
        let end = destination.convert(CGPoint(x: destination.bounds.midX, y: destination.bounds.midY), to: nil)
        XCTAssertTrue(clip.bounds.contains(clip.convert(start, from: nil)))
        XCTAssertFalse(clip.bounds.contains(clip.convert(end, from: nil)))
        func event(_ kind: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: 0,
                                            windowNumber: panel.windowNumber, context: nil, eventNumber: 1,
                                            clickCount: 1, pressure: kind == .leftMouseUp ? 0 : 1))
        }
        source.mouseDown(with: try event(.leftMouseDown, start))
        source.mouseDragged(with: try event(.leftMouseDragged, end))
        source.mouseUp(with: try event(.leftMouseUp, end))
        XCTAssertEqual(fixture.store.pinboard.pins.map(\.id), order)
    }

    func testAppSelectionDismissesBeforeForegroundRequest() async throws {
        let running = RunningFixture()
        running.identifier = "test.apps.0"
        running.location = nil
        var opened: [URL] = []
        var intents: [AppsLauncher.OpenIntent] = []
        var effects: [String] = []
        let fixture = try makeCatalog(runningApplications: [running], openApplication: { url, intent in
            opened.append(url)
            intents.append(intent)
            effects.append("open")
        })
        defer { fixture.cleanUp() }
        let applications = fixture.store.installedApplications()
        let viewer = try XCTUnwrap(applications.first { $0.id == running.identifier })
        let calculator = try XCTUnwrap(applications.first { $0.id == "test.apps.1" })
        fixture.store.pinboard.pin(viewer)
        fixture.store.pinboard.pin(calculator)
        let pin = try XCTUnwrap(fixture.store.pinboard.pins.first { $0.applicationIDs == [viewer.id] })
        let folder = try XCTUnwrap(fixture.store.pinboard.createFolder(from: XCTUnwrap(fixture.store.pinboard.pins.last?.id)))
        fixture.store.pinboard.renameFolder(folder, to: "Tools")
        var dismissals = 0
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store,
                                reduceMotion: { true }) { dismissals += 1; effects.append("dismiss") }
        try await waitForButton(calculator.name, in: view)
        func invoke(_ identifier: String) throws {
            let target = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
                $0.identifier?.rawValue == identifier
            })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(target.action), to: target.target, from: target))
        }
        try invoke("catalog-app-\(viewer.id)")
        view.prepareForPresentation(size: view.frame.size)
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        search.stringValue = viewer.name
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try invoke("catalog-app-\(viewer.id)")
        view.prepareForPresentation(size: view.frame.size)
        try invoke("pin-\(pin.id)")
        view.prepareForPresentation(size: view.frame.size)
        try invoke("pin-\(folder)")
        try invoke("folder-app-\(calculator.id)")
        XCTAssertEqual(opened, [viewer.url, viewer.url, viewer.url, calculator.url])
        XCTAssertEqual(intents, [.foreground, .foreground, .foreground, .foreground])
        XCTAssertEqual(effects, Array(repeating: ["dismiss", "open"], count: 4).flatMap { $0 })
        XCTAssertEqual(dismissals, 4)
        XCTAssertEqual(running.activateRequests, 0)

        view.prepareForPresentation(size: view.frame.size)
        try invoke("running-\(running.pid)")
        XCTAssertEqual(dismissals, 5)
        XCTAssertEqual(running.activateRequests, 1)
    }

    func testRetiredOrReboundButtonCannotOpenReplacement() async throws {
        var opened: [URL] = []
        let fixture = try makeCatalog(names: ["Anchor", "After Reopen"], openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        var dismissals = 0
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store) { dismissals += 1 }
        panel.contentView = view
        try await waitForButton("Anchor", in: view)
        view.prepareForPresentation(size: frame.size)
        let control = try XCTUnwrap(button("Anchor", in: view))
        let selector = try XCTUnwrap(control.action)
        let target = try XCTUnwrap(control.target as AnyObject?)
        var tracked = false
        view.withTrackedPressForTest(on: control) {
            tracked = true
            view.stopMenuActions()
            view.prepareForPresentation(size: frame.size)
            XCTAssertTrue(NSApp.sendAction(selector, to: target, from: control))
        }
        XCTAssertTrue(tracked)
        XCTAssertEqual(opened, [])
        XCTAssertEqual(dismissals, 0)
        let current = try XCTUnwrap(button("Anchor", in: view))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(dismissals, 1)
    }


    func testRetainedAccessibilityElementCannotLaunchInReopenedMenu() async throws {
        var opened: [URL] = []
        let names = (0..<70).map { "Fixture " + String(("00" + String($0)).suffix(3)) }
        let fixture = try makeCatalog(names: names, openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let app = try XCTUnwrap(fixture.store.installedApplications().first { $0.name == names[0] })
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        var dismissals = 0
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store) { dismissals += 1 }
        try await waitForButton(app.name, in: view)
        view.prepareForPresentation(size: frame.size)
        let host = try XCTUnwrap(catalogButton(app.id, in: view)?.parentView)
        func lastElement() throws -> NSAccessibilityElement {
            try XCTUnwrap((host.accessibilityChildren() as? [any NSAccessibilityProtocol])?.compactMap { $0 as? NSAccessibilityElement }
                .first { $0.accessibilityLabel() == names.last })
        }
        let stale = try lastElement()
        view.stopMenuActions()
        view.prepareForPresentation(size: frame.size)
        XCTAssertFalse(stale.accessibilityPerformPress())
        XCTAssertEqual(opened, [])
        XCTAssertEqual(dismissals, 0)
        let current = try lastElement()
        XCTAssertFalse(current === stale)
        XCTAssertTrue(current.accessibilityPerformPress())
        let expectedURL = try XCTUnwrap(fixture.store.installedApplications().first { $0.name == names.last }?.url)
        XCTAssertEqual(opened, [expectedURL])
        XCTAssertEqual(dismissals, 1)
    }

    func testIndependentExitRemovesTileWithoutClosingApps() throws {
        for focusFirst in [false, true] {
            let exiting = RunningFixture()
            let survivor = RunningFixture()
            survivor.pid = 50_102
            survivor.name = "Survivor"
            survivor.identifier = "test.survivor"
            let finder = RunningFixture()
            finder.pid = 50_103
            finder.name = "Fixture Finder"
            finder.identifier = "test.finder"
            let fixed = AppsMenuApplication(id: finder.identifier, name: finder.name,
                                            url: try XCTUnwrap(finder.location), category: "utilities")
            var inventory = [exiting, survivor, finder]
            let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
            let store = makeAppsFixtureStore(runningApplicationSnapshot: { inventory }, systemFileManager: fixed)
            let menu = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                   frame: frame, store: store) {}
            let popup = AppsPopupController(makePanel: {
                PointerPanel(contentRect: $0, styleMask: .borderless, backing: .buffered, defer: true)
            }, reduceMotion: { true })
            defer { popup.dismissImmediately() }
            popup.present(content: menu, frame: frame, anchorWindow: nil)
            let panel = try XCTUnwrap(popup.panel)
            let oldFinder = try XCTUnwrap(button(finder.name, in: menu))
            let survivorButton = try XCTUnwrap(button(survivor.name, in: menu))
            XCTAssertNotNil(button(exiting.name, in: menu))
            let runningSubviewCount = oldFinder.subviews.count
            if focusFirst { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel) }
            inventory = [survivor]
            menu.refreshRunningApps()
            if !focusFirst { NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel) }

            XCTAssertTrue(popup.panel === panel)
            XCTAssertNil(button(exiting.name, in: menu))
            XCTAssertTrue(button(survivor.name, in: menu) === survivorButton)
            XCTAssertTrue(button(finder.name, in: menu) === oldFinder)
            XCTAssertEqual(oldFinder.subviews.count, runningSubviewCount - 1)
        }
    }

    func testRunningQuitWaitsForObservedRemoval() throws {
        for accepts in [true, false] {
            let app = RunningFixture()
            app.acceptsTermination = accepts
            var running = [app]
            let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { running })
            var dismissals = 0
            let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) { dismissals += 1 }
            let target = try XCTUnwrap(button(app.name, in: view))
            let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            let quit = try XCTUnwrap(target.menu(for: click)?.items.first { $0.title == "Quit" })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quit.action), to: quit.target, from: quit))
            XCTAssertEqual(app.terminateRequests, 1)
            XCTAssertEqual(dismissals, 0)
            view.refreshRunningApps()
            XCTAssertTrue(button(app.name, in: view) === target)
            running = []
            view.refreshRunningApps()
            XCTAssertNil(button(app.name, in: view))
            XCTAssertEqual(dismissals, 0)
        }
    }

    @MainActor
    private final class FooterClock {
        private var callbacks: [@MainActor (TimeInterval) -> Void] = []
        private(set) var cancellations = 0
        var starts: Int { callbacks.count }

        func start(_ view: NSView, tick: @escaping @MainActor (TimeInterval) -> Void) -> @MainActor () -> Void {
            callbacks.append(tick)
            return { [weak self] in self?.cancellations += 1 }
        }

        func step(_ time: TimeInterval, run: Int? = nil) {
            let index = run ?? callbacks.count - 1
            if callbacks.indices.contains(index) { callbacks[index](time) }
        }
    }

    private final class FooterInventory {
        var running: [RunningFixture]
        var reduceMotion = false
        var opened: [URL] = []

        init(running: [RunningFixture]) { self.running = running }
    }

    private struct FooterFixture {
        let panel: PointerPanel
        let view: AppsMenuView
        let clock: FooterClock
        let inventory: FooterInventory
        let store: AppsMenuStore
        let finder: AppsMenuApplication
    }

    private func footerFixture(_ running: [RunningFixture], width: CGFloat = 642,
                               readDockBadges: (@MainActor () async -> [String: String])? = nil) -> FooterFixture {
        let inventory = FooterInventory(running: running)
        let clock = FooterClock()
        let finder = AppsMenuApplication(id: "test.finder", name: "Finder Fixture",
            url: URL(fileURLWithPath: "/fixture/Finder.app"), category: "utilities")
        let frame = CGRect(x: 0, y: 0, width: width, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.simulatesVisibility = true
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { inventory.running },
            readDockBadges: readDockBadges,
            systemFileManager: finder, openApplication: { url, _ in inventory.opened.append(url) })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: store, reduceMotion: { inventory.reduceMotion },
            runningFooterFrameSource: clock.start) {}
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        view.presentedOpeningFinished()
        return FooterFixture(panel: panel, view: view, clock: clock, inventory: inventory, store: store, finder: finder)
    }

    func testRunningFooterMirrorsDockBadgesWithoutReplacingButtons() async throws {
        let apps = makeRunningFixtures(count: 2)
        apps[0].location = URL(fileURLWithPath: "/fixture/Chat.app", isDirectory: true)
        apps[1].location = URL(fileURLWithPath: "/other/Chat.app", isDirectory: true)
        let snapshots = [
            ["/fixture/Chat.app": "1", "/fixture/Finder.app": "•"],
            ["/fixture/Chat.app": "123"],
            ["/fixture/Chat.app": "123456789"],
            [:]
        ]
        var index = 0
        let fixture = footerFixture(apps) { snapshots[index] }
        defer { fixture.panel.close() }
        let chat = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let other = try XCTUnwrap(button(apps[1].name, in: fixture.view))
        let finder = try XCTUnwrap(button(fixture.finder.name, in: fixture.view))
        let initialFrame = chat.frame
        let icon = try XCTUnwrap(chat.subviews.compactMap { $0 as? NSImageView }.first)
        func badge(_ button: NSButton) -> NSTextField? {
            descendants(of: button, as: NSTextField.self).first { !$0.isHiddenOrHasHiddenAncestor }
        }
        for expected in ["1", "123", "123456789", nil] {
            let deadline = ContinuousClock.now + .seconds(3)
            while badge(chat)?.stringValue != expected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(badge(chat)?.stringValue, expected)
            XCTAssertNil(badge(other))
            XCTAssertEqual(badge(finder)?.stringValue, index == 0 ? "•" : nil)
            XCTAssertTrue(button(apps[0].name, in: fixture.view) === chat)
            XCTAssertEqual(chat.frame, initialFrame)
            XCTAssertTrue(chat.subviews.contains(icon))
            if let expected {
                let label = try XCTUnwrap(badge(chat))
                XCTAssertLessThanOrEqual(label.fittingSize.width, label.frame.width)
                let bubble = try XCTUnwrap(label.parentView)
                if expected == "1" {
                    XCTAssertEqual(bubble.frame.width, bubble.frame.height)
                    try assertContinuousBadgeFill(bubble)
                } else {
                    XCTAssertGreaterThan(bubble.frame.width, bubble.frame.height)
                }
                let rect = label.convert(label.bounds, to: chat)
                XCTAssertTrue(chat.hitTest(chat.convert(CGPoint(x: rect.midX, y: rect.midY), to: chat.parentView)) === chat)
                XCTAssertTrue(chat.bounds.contains(rect))
                XCTAssertEqual(rect.maxX, icon.frame.maxX)
                XCTAssertLessThan(rect.midY, icon.frame.midY)
                XCTAssertEqual(chat.accessibilityLabel(), "\(apps[0].name), \(expected)")
                index += 1
            } else {
                XCTAssertEqual(chat.accessibilityLabel(), apps[0].name)
            }
        }
        XCTAssertEqual(fixture.clock.starts, 0)
    }

    private func assertContinuousBadgeFill(_ badge: NSView) throws {
        let image = try XCTUnwrap(badge.bitmapImageRepForCachingDisplay(in: badge.bounds))
        badge.cacheDisplay(in: badge.bounds, to: image)
        let width = image.pixelsWide
        let height = image.pixelsHigh
        XCTAssertLessThan(try XCTUnwrap(image.colorAt(x: 0, y: 0)).alphaComponent, 0.05)
        let inset = width * 3 / 10
        for x in [inset, width - inset - 1] {
            var previous: NSColor?
            for y in (height / 5)..<(height * 4 / 5) {
                let pixel = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                XCTAssertGreaterThan(pixel.alphaComponent, 0.99)
                XCTAssertGreaterThan(pixel.redComponent, 0.8)
                XCTAssertGreaterThan(pixel.redComponent, 2 * max(pixel.greenComponent, pixel.blueComponent))
                if let previous {
                    XCTAssertEqual(pixel.redComponent, previous.redComponent, accuracy: 0.04, "Row \(y)")
                    XCTAssertEqual(pixel.greenComponent, previous.greenComponent, accuracy: 0.04, "Row \(y)")
                    XCTAssertEqual(pixel.blueComponent, previous.blueComponent, accuracy: 0.04, "Row \(y)")
                }
                previous = pixel
            }
        }
    }

    func testRunningFooterStartsBadgeUpdatesWhenEarlySearchClears() async throws {
        let app = RunningFixture()
        app.location = URL(fileURLWithPath: "/fixture/Chat.app")
        let store = makeAppsFixtureStore(runningApplicationSnapshot: { [app] },
                                         readDockBadges: { ["/fixture/Chat.app": "5"] })
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let menu = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: store, reduceMotion: { true }, deferCatalog: true) {}
        menu.prepareForPresentation(size: frame.size)
        panel.contentView = menu
        try editSearch("chat", in: menu)
        menu.presentedFirstFrame()
        let chat = try XCTUnwrap(button(app.name, in: menu))
        XCTAssertTrue(chat.isHiddenOrHasHiddenAncestor)
        try editSearch("", in: menu)
        let deadline = ContinuousClock.now + .seconds(2)
        while chat.accessibilityLabel() == app.name, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(chat.accessibilityLabel(), "\(app.name), 5")
    }

    func testRunningFooterRejectsLateBadgesAfterDismissal() async throws {
        let app = RunningFixture()
        app.location = URL(fileURLWithPath: "/fixture/Chat.app")
        var pending: CheckedContinuation<[String: String], Never>?
        let fixture = footerFixture([app]) { await withCheckedContinuation { pending = $0 } }
        defer { fixture.panel.close() }
        let deadline = ContinuousClock.now + .seconds(2)
        while pending == nil, ContinuousClock.now < deadline { await Task.yield() }
        let read = try XCTUnwrap(pending)
        fixture.view.stopMenuActions()
        read.resume(returning: ["/fixture/Chat.app": "42"])
        await Task.yield()
        let chat = try XCTUnwrap(button(app.name, in: fixture.view))
        XCTAssertEqual(chat.accessibilityLabel(), app.name)
        XCTAssertTrue(descendants(of: chat, as: NSTextField.self).allSatisfy(\.isHiddenOrHasHiddenAncestor))
    }

    func testRunningFooterMembershipStartsAtCurrentGeometry() throws {
        let apps = makeRunningFixtures(count: 3)
        let fixture = footerFixture(apps)
        defer { fixture.panel.close() }
        let a = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let c = try XCTUnwrap(button(apps[2].name, in: fixture.view))
        let fixed = try XCTUnwrap(button(fixture.finder.name, in: fixture.view))
        let scroll = try XCTUnwrap(a.enclosingScrollView)
        let footer = try XCTUnwrap(scroll.parentView)

        func assertCenters(_ x: CGFloat, _ z: CGFloat, _ f: CGFloat, line: UInt = #line) {
            XCTAssertEqual(footer.convert(a.bounds, from: a).midX, x, accuracy: 0.01, line: line)
            XCTAssertEqual(footer.convert(c.bounds, from: c).midX, z, accuracy: 0.01, line: line)
            XCTAssertEqual(footer.convert(fixed.bounds, from: fixed).midX, f, accuracy: 0.01, line: line)
        }

        fixture.inventory.running.remove(at: 1)
        fixture.view.refreshRunningApps()
        XCTAssertNil(button(apps[1].name, in: fixture.view))
        assertCenters(298, 390, 252)
        fixture.clock.step(0.08)
        XCTAssertEqual(scroll.frame.minX, 295.125, accuracy: 0.01)
        XCTAssertEqual(scroll.contentView.bounds.minX, 0, accuracy: 0.01)
        assertCenters(318.125, 369.875, 272.125)
        fixture.clock.step(0.16)
        assertCenters(321, 367, 275)
        XCTAssertEqual(fixture.clock.starts, 1)
        XCTAssertEqual(fixture.clock.cancellations, 1)

        fixture.inventory.running.insert(apps[1], at: 1)
        fixture.view.refreshRunningApps()
        assertCenters(321, 367, 275)
        fixture.clock.step(0.08)
        assertCenters(300.875, 387.125, 254.875)
        let b = try XCTUnwrap(button(apps[1].name, in: fixture.view))
        let document = try XCTUnwrap(scroll.documentView)
        let intersection = b.frame.intersection(c.frame)
        XCTAssertFalse(intersection.isEmpty)
        let point = document.convert(CGPoint(x: intersection.midX, y: intersection.midY), to: document.parentView)
        XCTAssertTrue(document.hitTest(point) === c)
        fixture.clock.step(0.16)
        assertCenters(298, 390, 252)
        XCTAssertEqual(fixture.clock.starts, 2)
        XCTAssertEqual(fixture.clock.cancellations, 2)
        XCTAssertTrue(button(apps[0].name, in: fixture.view) === a)
        XCTAssertTrue(button(apps[2].name, in: fixture.view) === c)
    }

    func testRunningFooterFadesInsertVisibleOnlyInDestination() throws {
        let apps = makeRunningFixtures(count: 3)
        let fixture = footerFixture([apps[0]])
        defer { fixture.panel.close() }
        let a = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let scroll = try XCTUnwrap(a.enclosingScrollView)
        let oldFrame = scroll.frame
        let oldVisible = scroll.documentVisibleRect
        fixture.inventory.running = apps
        fixture.view.refreshRunningApps()
        let c = try XCTUnwrap(button(apps[2].name, in: fixture.view))
        XCTAssertEqual(scroll.frame, oldFrame)
        XCTAssertFalse(c.frame.intersects(oldVisible))
        XCTAssertNotNil(c.layer?.animation(forKey: "apps-running-appear"))
        fixture.clock.step(0.16)
        XCTAssertTrue(scroll.documentVisibleRect.contains(c.frame))
    }

    func testRunningFooterUsesAnimatedHitTargets() throws {
        let apps = makeRunningFixtures(count: 3)
        apps[0].location = URL(fileURLWithPath: "/fixture/App-A.app")
        let fixture = footerFixture(apps)
        defer { fixture.panel.close() }
        let a = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let footer = try XCTUnwrap(a.enclosingScrollView?.parentView)
        let y = footer.convert(a.bounds, from: a).midY
        let point = CGPoint(x: 296, y: y)
        let windowPoint = footer.convert(point, to: nil)
        fixture.panel.pointer = windowPoint
        let move = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: windowPoint, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.panel.windowNumber,
            context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        a.mouseMoved(with: move)
        fixture.inventory.running.remove(at: 1)
        fixture.view.refreshRunningApps()
        fixture.clock.step(0.08)
        XCTAssertFalse(CGRect(x: 298, y: y - 25, width: 46, height: 50).contains(point))
        let hit = a.hitTest(footer.convert(point, to: a.parentView))
        XCTAssertTrue(hit === a)

        let tooltip = try XCTUnwrap(descendants(of: fixture.view, as: NSTextField.self).first {
            $0.stringValue == apps[0].name && !$0.isHiddenOrHasHiddenAncestor
        })
        let anchor = footer.convert(tooltip.bounds, from: tooltip)
        XCTAssertEqual(anchor.midX, footer.convert(a.bounds, from: a).midX, accuracy: 0.5)
        let quit = try runningMenuItem("Quit", on: a)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quit.action), to: quit.target, from: quit))
        XCTAssertEqual(apps.map(\.terminateRequests), [1, 0, 0])
        let action = try XCTUnwrap(a.action)
        fixture.view.withTrackedPressForTest(on: a) {
            XCTAssertTrue(NSApp.sendAction(action, to: a.target, from: a))
        }
        XCTAssertEqual(fixture.inventory.opened, [try XCTUnwrap(apps[0].location)])
    }

    func testRunningFooterRetargetsWithoutJumpingOrRestartingForRebind() throws {
        let apps = makeRunningFixtures(count: 3)
        let fixture = footerFixture(apps)
        defer { fixture.panel.close() }
        let a = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let c = try XCTUnwrap(button(apps[2].name, in: fixture.view))
        let finder = try XCTUnwrap(button(fixture.finder.name, in: fixture.view))
        let footer = try XCTUnwrap(a.enclosingScrollView?.parentView)
        func frames() -> [CGRect] { [a, c, finder].map { footer.convert($0.bounds, from: $0) } }
        let original = frames()
        fixture.inventory.running.remove(at: 1)
        fixture.view.refreshRunningApps()
        fixture.clock.step(0.04)
        let intermediate = frames()
        let exit = try XCTUnwrap(footer.subviews.compactMap { $0 as? NSImageView }.first)
        let replacement = RunningFixture()
        replacement.name = "Replacement"
        replacement.identifier = apps[0].identifier
        replacement.pid = apps[0].pid + 400
        replacement.location = apps[0].location
        fixture.inventory.running[0] = replacement
        fixture.view.refreshRunningApps()
        XCTAssertEqual(fixture.clock.starts, 1)
        XCTAssertEqual(frames(), intermediate)
        XCTAssertTrue(button(replacement.name, in: fixture.view) === a)
        let quit = try runningMenuItem("Quit", on: a)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quit.action), to: quit.target, from: quit))
        XCTAssertEqual(replacement.terminateRequests, 1)
        XCTAssertEqual(apps[0].terminateRequests, 0)

        fixture.inventory.running.insert(apps[1], at: 1)
        fixture.view.refreshRunningApps()
        XCTAssertEqual(frames(), intermediate)
        XCTAssertNil(exit.parentView)
        fixture.clock.step(0.16, run: 0)
        XCTAssertEqual(frames(), intermediate)
        fixture.clock.step(0.16)
        XCTAssertEqual(frames(), original)

        fixture.inventory.running.swapAt(0, 2)
        fixture.view.refreshRunningApps()
        XCTAssertEqual(fixture.clock.starts, 2)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 390, accuracy: 0.01)

        fixture.inventory.running.remove(at: 1)
        fixture.view.refreshRunningApps()
        fixture.clock.step(0.04)
        let reordered = frames()
        fixture.inventory.running.reverse()
        fixture.view.refreshRunningApps()
        XCTAssertEqual(frames(), reordered)
        fixture.clock.step(0.16)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 321, accuracy: 0.01)
        XCTAssertEqual(fixture.clock.cancellations, fixture.clock.starts)
    }

    func testRunningFooterKeepsNativeScrollDuringAnimatedClamp() throws {
        let apps = makeRunningFixtures(count: 12)
        let fixture = footerFixture(apps, width: 430)
        defer { fixture.panel.close() }
        let a = try XCTUnwrap(button(apps[0].name, in: fixture.view))
        let finder = try XCTUnwrap(button(fixture.finder.name, in: fixture.view))
        let scroll = try XCTUnwrap(a.enclosingScrollView)
        let clip = scroll.contentView
        let document = try XCTUnwrap(scroll.documentView)
        func scrollTo(_ x: CGFloat) {
            clip.scroll(to: CGPoint(x: x, y: 0))
            scroll.reflectScrolledClipView(clip)
        }
        scrollTo(60)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        fixture.inventory.running.removeLast()
        fixture.view.refreshRunningApps()
        fixture.clock.step(0.04)
        scrollTo(40)
        fixture.clock.step(0.08)
        XCTAssertEqual(clip.bounds.origin.x, 40, accuracy: 0.01)
        let viewport = scroll.documentVisibleRect
        let outside = CGPoint(x: viewport.minX - 2, y: a.frame.midY)
        XCTAssertTrue(a.frame.contains(outside))
        let outsideInFooter = document.convert(outside, to: scroll.parentView)
        XCTAssertFalse(scroll.hitTest(outsideInFooter) === a)
        fixture.clock.step(0.16)
        XCTAssertEqual(clip.bounds.origin.x, 40, accuracy: 0.01)

        fixture.inventory.running = [apps[0]]
        fixture.view.refreshRunningApps()
        fixture.clock.step(0.04)
        XCTAssertTrue(scroll.hasHorizontalScroller)
        XCTAssertNotNil(clip.layer?.mask)
        fixture.clock.step(0.16)
        XCTAssertEqual(clip.bounds.origin.x, 0, accuracy: 0.01)
        XCTAssertFalse(scroll.hasHorizontalScroller)
        XCTAssertTrue(scroll.documentView === document)
        XCTAssertTrue(button(fixture.finder.name, in: fixture.view) === finder)
        XCTAssertNil(finder.enclosingScrollView)
        let footer = try XCTUnwrap(scroll.parentView)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 238, accuracy: 0.01)
    }

    func testRunningFooterSettlesWhenMotionIsUnavailable() async throws {
        let apps = makeRunningFixtures(count: 3)
        let fixture = footerFixture(apps)
        defer { fixture.panel.close() }
        let view = fixture.view
        let clock = fixture.clock
        let inventory = fixture.inventory
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        let a = try XCTUnwrap(button(apps[0].name, in: view))
        let c = try XCTUnwrap(button(apps[2].name, in: view))
        let finder = try XCTUnwrap(button(fixture.finder.name, in: view))
        let footer = try XCTUnwrap(a.enclosingScrollView?.parentView)

        XCTAssertEqual(clock.starts, 0)
        inventory.running.remove(at: 1)
        view.refreshRunningApps()
        clock.step(0.04)
        search.stringValue = "query"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(clock.cancellations, 1)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 321, accuracy: 0.01)
        inventory.running = apps
        view.refreshRunningApps()
        XCTAssertEqual(clock.starts, 1)

        view.prepareForPresentation(size: view.frame.size)
        view.presentedOpeningFinished()
        inventory.running.remove(at: 1)
        view.refreshRunningApps()
        clock.step(0.04)
        let closing = footer.convert(a.bounds, from: a)
        view.stopMenuActions()
        inventory.running = [apps[0]]
        view.refreshRunningApps()
        XCTAssertEqual(footer.convert(a.bounds, from: a), closing)
        XCTAssertTrue(button(apps[2].name, in: view) === c)
        view.prepareForPresentation(size: view.frame.size)
        XCTAssertNil(button(apps[2].name, in: view))
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 344, accuracy: 0.01)
        let resumed = footer.convert(a.bounds, from: a)
        clock.step(0.16, run: 1)
        XCTAssertEqual(footer.convert(a.bounds, from: a), resumed)

        view.presentedOpeningFinished()
        inventory.running = apps
        view.refreshRunningApps()
        inventory.reduceMotion = true
        clock.step(0.03)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 298, accuracy: 0.01)
        XCTAssertEqual(clock.cancellations, clock.starts)

        inventory.reduceMotion = false
        inventory.running.remove(at: 1)
        view.refreshRunningApps()
        clock.step(0.04)
        view.setFrameSize(NSSize(width: 620, height: 676))
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        let nextC = try XCTUnwrap(button(apps[2].name, in: view))
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 310, accuracy: 0.01)
        XCTAssertEqual(footer.convert(nextC.bounds, from: nextC).midX, 356, accuracy: 0.01)
        XCTAssertEqual(footer.convert(finder.bounds, from: finder).midX, 264, accuracy: 0.01)
        XCTAssertEqual(clock.cancellations, clock.starts)

        inventory.running = apps
        view.refreshRunningApps()
        clock.step(0.04)
        fixture.panel.contentView = NSView()
        XCTAssertEqual(clock.cancellations, clock.starts)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 287, accuracy: 0.01)
        fixture.panel.contentView = view
        view.prepareForPresentation(size: NSSize(width: 620, height: 676))
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 287, accuracy: 0.01)

        fixture.store.pinboard.pin(fixture.finder)
        let folderID = try XCTUnwrap(fixture.store.pinboard.createFolder(from: XCTUnwrap(fixture.store.pinboard.pins.last?.id)))
        fixture.store.pinboard.renameFolder(folderID, to: "Footer Fixture Folder")
        view.prepareForPresentation(size: view.frame.size)
        view.presentedOpeningFinished()
        try await waitForButton("Footer Fixture Folder", in: view)
        inventory.running.remove(at: 1)
        view.refreshRunningApps()
        clock.step(0.04)
        let folder = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
            $0.identifier?.rawValue == "pin-\(folderID)"
        })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(folder.action), to: folder.target, from: folder))
        XCTAssertEqual(clock.cancellations, clock.starts)
        XCTAssertEqual(footer.convert(a.bounds, from: a).midX, 310, accuracy: 0.01)
    }

    func testRunningFooterKeepsDocumentButtonsAndScrollPosition() throws {
        let fixtures = makeRunningFixtures(count: 12)
        let manager = AppsMenuApplication(id: "test.file.manager", name: "File Manager Fixture",
            url: URL(fileURLWithPath: "/fixture/Finder.app"), category: "utilities")
        var running = Array(fixtures.prefix(11))
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 430, height: 676),
            store: makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { running },
                                 systemFileManager: manager), reduceMotion: { true }) {}
        let survivor = try XCTUnwrap(button(fixtures[0].name, in: view))
        let fixed = try XCTUnwrap(button(manager.name, in: view))
        let scroll = try XCTUnwrap(survivor.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 60, y: 0))
        scroll.reflectScrolledClipView(clip)
        XCTAssertEqual(clip.bounds.origin.x, 60)

        running.append(fixtures[11])
        view.refreshRunningApps()
        running.remove(at: 2)
        running.swapAt(0, 1)
        view.refreshRunningApps()
        view.refreshRunningApps()
        XCTAssertTrue(scroll.documentView === document)
        XCTAssertTrue(button(fixtures[0].name, in: view) === survivor)
        XCTAssertTrue(button(manager.name, in: view) === fixed)
        XCTAssertEqual(clip.bounds.origin.x, 60)
        XCTAssertNil(button(fixtures[2].name, in: view))
        XCTAssertNotNil(button(fixtures[11].name, in: view))

        running = [fixtures[0]]
        view.refreshRunningApps()
        XCTAssertTrue(button(fixtures[0].name, in: view) === survivor)
        XCTAssertEqual(clip.bounds.origin.x, 0)
        running = []
        view.refreshRunningApps()
        XCTAssertTrue(scroll.documentView === document)
        XCTAssertTrue(button(manager.name, in: view) === fixed)
    }

    func testFixedManagerRejectsRetainedProcessCommandsWithoutChangingItsLaunchBinding() throws {
        let original = RunningFixture()
        original.identifier = "test.manager"
        original.name = "Manager"
        let manager = AppsMenuApplication(id: original.identifier, name: original.name,
            url: try XCTUnwrap(original.location), category: "utilities")
        let replacement = RunningFixture()
        replacement.identifier = original.identifier
        replacement.pid = original.pid + 1
        var running = [original]
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { running },
                                         systemFileManager: manager)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: CGRect(x: 0, y: 0, width: 430, height: 676), store: store, reduceMotion: { true }) {}
        let tile = try XCTUnwrap(button(original.name, in: view) as? AppsMenuButton)
        let revision = tile.catalogBindingRevision
        for other in [[replacement], []] {
            let stale = try runningMenuItem("Hide", on: tile)
            running = other
            view.refreshRunningApps()
            running = [original]
            view.refreshRunningApps()
            XCTAssertTrue(button(original.name, in: view) === tile)
            XCTAssertEqual(tile.catalogBindingRevision, revision)
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stale.action), to: stale.target, from: stale))
            XCTAssertEqual(original.hideRequests, 0)
        }
        let current = try runningMenuItem("Hide", on: tile)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        XCTAssertEqual(original.hideRequests, 1)
    }

    func testRetainedHideStaysInvalidAfterScrolledTileRebindsBackToOriginalProcess() throws {
        var running = makeRunningFixtures(count: 12)
        let original = running[3]
        let replacement = RunningFixture()
        replacement.identifier = original.identifier
        replacement.pid = original.pid
        replacement.location = nil
        let store = makeAppsFixtureStore(runningApplicationSnapshot: { running })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: CGRect(x: 0, y: 0, width: 430, height: 676), store: store, reduceMotion: { true }) {}
        let tile = try XCTUnwrap(button(original.name, in: view))
        let scroll = try XCTUnwrap(tile.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 60, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        let stale = try runningMenuItem("Hide", on: tile)

        running[3] = replacement
        view.refreshRunningApps()
        XCTAssertTrue(button(replacement.name, in: view) === tile)
        running[3] = original
        view.refreshRunningApps()
        XCTAssertTrue(button(original.name, in: view) === tile)
        XCTAssertEqual(scroll.contentView.bounds.minX, 60)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stale.action), to: stale.target, from: stale))
        XCTAssertEqual(original.hideRequests, 0)
        XCTAssertEqual(replacement.hideRequests, 0)
        let current = try runningMenuItem("Hide", on: tile)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        XCTAssertEqual(original.hideRequests, 1)
    }

    func testRunningFooterRebindsDuplicateToCurrentProcess() throws {
        let first = RunningFixture()
        first.name = "First copy"
        first.location = nil
        let second = RunningFixture()
        second.pid += 1
        second.name = "Second copy"
        second.location = nil
        var running = [first, second]
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { running })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) {}
        let original = try XCTUnwrap(button(first.name, in: view))
        second.activeState = true
        view.refreshRunningApps()
        let current = try XCTUnwrap(button(second.name, in: view))
        XCTAssertTrue(current === original)
        XCTAssertEqual(current.accessibilityLabel(), second.name)
        XCTAssertTrue(current.subviews.compactMap { $0 as? NSImageView }.first?.image === second.suppliedIcon)
        XCTAssertNil(button(first.name, in: view))
        let quit = try runningMenuItem("Quit", on: current)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(quit.action), to: quit.target, from: quit))
        XCTAssertEqual(first.terminateRequests, 0)
        XCTAssertEqual(second.terminateRequests, 1)
        running = [first]
        view.refreshRunningApps()
        XCTAssertTrue(button(first.name, in: view) === original)
    }

    func testRetiredQuitCannotTerminateTheSameProcessOnReopen() throws {
        let process = RunningFixture()
        let fixture = footerFixture([process])
        defer { fixture.panel.close() }
        let view = fixture.view
        let old = try runningMenuItem("Quit", on: XCTUnwrap(button(process.name, in: view)))
        view.stopMenuActions()
        view.prepareForPresentation(size: view.frame.size)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(old.action), to: old.target, from: old))
        XCTAssertEqual(process.terminateRequests, 0)
        let current = try runningMenuItem("Quit", on: XCTUnwrap(button(process.name, in: view)))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        XCTAssertEqual(process.terminateRequests, 1)
    }

    func testRetiredPinMenusCannotUnpinDuringDismissalOrOnReopen() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let catalog = await fixture.store.loadCatalog()
        for app in catalog.installed { fixture.store.pinboard.pin(app) }
        _ = fixture.store.pinboard.createFolder(from: fixture.store.pinboard.pins[1].id)
        let original = fixture.store.pinboard.pins
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: view.frame.size)
        let unpins = try original.map { pin in
            try runningMenuItem("Unpin", on: XCTUnwrap(viewWithIdentifier("pin-\(pin.id)", in: view) as? NSButton))
        }
        view.stopMenuActions()
        let first = unpins[0]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(first.action), to: first.target, from: first))
        XCTAssertEqual(fixture.store.pinboard.pins, original)
        view.prepareForPresentation(size: view.frame.size)
        let second = unpins[1]
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(second.action), to: second.target, from: second))
        XCTAssertEqual(fixture.store.pinboard.pins, original)
    }

    func testStaleFooterMenuCannotQuitReplacement() throws {
        let first = RunningFixture()
        first.name = "Old process"
        let replacement = RunningFixture()
        replacement.name = "New process"
        replacement.pid += 1
        var running = [first]
        var opens = 0
        var dismissals = 0
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { running },
            openApplication: { _, _ in opens += 1 })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) { dismissals += 1 }
        let oldButton = try XCTUnwrap(button(first.name, in: view))
        let oldQuit = try runningMenuItem("Quit", on: oldButton)
        running = [replacement]
        view.refreshRunningApps()
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(oldQuit.action), to: oldQuit.target, from: oldQuit))
        XCTAssertEqual(first.terminateRequests, 0)
        XCTAssertEqual(replacement.terminateRequests, 0)
        let replacementButton = try XCTUnwrap(button(replacement.name, in: view))
        let currentQuit = try runningMenuItem("Quit", on: replacementButton)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(currentQuit.action), to: currentQuit.target, from: currentQuit))
        XCTAssertEqual(replacement.terminateRequests, 1)
        running = []
        view.refreshRunningApps()
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(replacementButton.action), to: replacementButton.target,
                                       from: replacementButton))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(currentQuit.action), to: currentQuit.target, from: currentQuit))
        XCTAssertEqual(replacement.terminateRequests, 1)
        XCTAssertEqual(opens, 0)
        XCTAssertEqual(dismissals, 0)
    }

    func testRunningFooterMembershipAnimationHonorsReduceMotion() throws {
        let fixtures = makeRunningFixtures(count: 5)
        var running = [fixtures[0]]
        var reduceMotion = false
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.simulatesVisibility = true
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: makeAppsFixtureStore(applicationDirectories: [],
            runningApplicationSnapshot: { running }), reduceMotion: { reduceMotion }) {}
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        func appearance(_ app: RunningFixture) throws -> CAAnimation? {
            try XCTUnwrap(button(app.name, in: view)).layer?.animation(forKey: "apps-running-appear")
        }

        running.append(fixtures[1])
        view.refreshRunningApps()
        XCTAssertNil(try appearance(fixtures[1]))
        view.presentedOpeningFinished()

        running.reverse()
        view.refreshRunningApps()
        XCTAssertNil(try appearance(fixtures[0]))
        XCTAssertNil(try appearance(fixtures[1]))
        running.append(fixtures[2])
        view.refreshRunningApps()
        let fade = try XCTUnwrap(try appearance(fixtures[2]) as? CABasicAnimation)
        XCTAssertEqual(fade.keyPath, "opacity")
        XCTAssertEqual(fade.duration, TaskbarMotion.reorderTransition, accuracy: 0.001)
        view.refreshRunningApps()
        XCTAssertNil(try appearance(fixtures[0]))

        reduceMotion = true
        running.removeLast()
        running.append(fixtures[3])
        view.refreshRunningApps()
        XCTAssertNil(try appearance(fixtures[3]))
        let remaining = try XCTUnwrap(button(fixtures[3].name, in: view))
        let footer = try XCTUnwrap(remaining.enclosingScrollView?.parentView)
        XCTAssertTrue(footer.subviews.compactMap { $0 as? NSImageView }.isEmpty)
        XCTAssertNil(button(fixtures[2].name, in: view))

        reduceMotion = false
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        search.stringValue = "search"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        running.append(fixtures[4])
        view.refreshRunningApps()
        XCTAssertNil(try appearance(fixtures[4]))
    }

    func testQuitFocusRecoveryOrdersEventsAndRestoresOnce() {
        let events: [AppsQuitFocusRecovery.Event] = [.handoff(at: 10), .targetTerminated(at: 10.004), .menuClosed, .keyResigned]
        func permutations<T>(_ source: [T]) -> [[T]] {
            guard !source.isEmpty else { return [[]] }
            return source.indices.flatMap { index in
                var rest = source
                let first = rest.remove(at: index)
                return permutations(rest).map { [first] + $0 }
            }
        }
        let orders = permutations(events)
        XCTAssertEqual(orders.count, 24)
        for order in orders {
            var recovery = AppsQuitFocusRecovery()
            XCTAssertEqual(order.map { recovery.receive($0) }, [.none, .none, .none, .restore])
            XCTAssertEqual(order.map { recovery.receive($0) }, [.none, .none, .none, .none])
        }
        var delayed = AppsQuitFocusRecovery()
        let reverseOrder: [AppsQuitFocusRecovery.Event] = [
            .menuClosed, .handoff(at: 10), .keyResigned, .targetTerminated(at: 10.007),
        ]
        XCTAssertEqual(reverseOrder.map { delayed.receive($0) }, [.none, .none, .none, .restore])
    }

    func testQuitFocusRecoveryRejectsUncorrelatedHandoff() {
        for exitFirst in [false, true] {
            let pairs: [(TimeInterval, AppsQuitFocusRecovery.Effect)] = [(0.499, .restore), (0.501, .expired)]
            for (gap, expected) in pairs {
                var recovery = AppsQuitFocusRecovery()
                let handoff = AppsQuitFocusRecovery.Event.handoff(at: 10)
                let exit = AppsQuitFocusRecovery.Event.targetTerminated(at: 10 + gap)
                XCTAssertEqual(recovery.receive(exitFirst ? exit : handoff), .none)
                XCTAssertEqual(recovery.receive(exitFirst ? handoff : exit), expected == .expired ? .expired : .none)
                XCTAssertEqual(recovery.receive(.menuClosed), .none)
                XCTAssertEqual(recovery.receive(.keyResigned), expected == .expired ? .none : .restore)
            }
        }
    }

    private final class CountedNotifications: NotificationCenter, @unchecked Sendable {
        private let observers = Mutex<Set<ObjectIdentifier>>([])
        var active: Int { observers.withLock { $0.count } }

        override func addObserver(forName name: NSNotification.Name?, object obj: Any?, queue: OperationQueue?,
                                  using block: @escaping @Sendable (Notification) -> Void) -> any NSObjectProtocol {
            let token = super.addObserver(forName: name, object: obj, queue: queue, using: block)
            _ = observers.withLock { $0.insert(ObjectIdentifier(token)) }
            return token
        }

        override func removeObserver(_ observer: Any) {
            _ = observers.withLock { $0.remove(ObjectIdentifier(observer as AnyObject)) }
            super.removeObserver(observer)
        }
    }

    @MainActor
    private final class QuitClock {
        struct Work {
            let date: TimeInterval
            let action: @MainActor @Sendable () -> Void
            var pending = true
        }

        var now: TimeInterval = 10
        private(set) var calls: [Work] = []

        func schedule(after delay: TimeInterval, _ action: @escaping @MainActor @Sendable () -> Void) -> @MainActor () -> Void {
            let index = calls.count
            calls.append(Work(date: now + delay, action: action))
            return { [weak self] in self?.calls[index].pending = false }
        }

        func drain() {
            let ready = calls.indices.filter { calls[$0].pending && calls[$0].date <= now }
            for index in ready where calls[index].pending {
                calls[index].pending = false
                calls[index].action()
            }
        }

        func deliverEvenIfCancelled(_ indices: [Int]) {
            for i in indices { calls[i].action() }
        }
    }

    @MainActor
    private final class QuitFocusFixture {
        let workspace = CountedNotifications()
        let windows = CountedNotifications()
        let clock = QuitClock()
        let footerClock = FooterClock()
        let panel: PointerPanel
        let apps: [RunningFixture]
        var running: [RunningFixture]
        var frontmost: RunningFixture?
        var popup: NSMenu?
        private let test: XCTestCase
        lazy var store: AppsMenuStore = {
            let finder = AppsMenuApplication(id: "test.quit.finder", name: "Finder Fixture",
                url: URL(fileURLWithPath: "/fixture/Finder.app"), category: "utilities")
            return test.makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { [weak self] in
                self?.running ?? []
            }, systemFileManager: finder)
        }()
        lazy var view = makeView()

        private func makeView() -> AppsMenuView {
            let environment = AppsQuitFocusEnvironment(workspaceNotifications: workspace, windowNotifications: windows,
                frontmost: { [weak self] in self?.frontmost }, now: { [clock] in clock.now },
                schedule: clock.schedule, presentMenu: { [weak self] menu, _, _ in
                    self?.popup = menu
                    menu.delegate?.menuWillOpen?(menu)
                    return true
                })
            return AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store, reduceMotion: { false },
                runningFooterFrameSource: footerClock.start, quitFocusEnvironment: environment) {}
        }

        init(test: XCTestCase, apps: [RunningFixture]) {
            self.test = test
            self.apps = apps
            running = apps
            frontmost = apps[1]
            let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
            panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.simulatesVisibility = true
        }

        func activate(_ app: RunningFixture) {
            frontmost = app
            workspace.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                           userInfo: [NSWorkspace.applicationUserInfoKey: app])
        }

        func terminate(_ app: RunningFixture) {
            app.terminatedState = true
            running.removeAll { $0 === app }
            workspace.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil,
                           userInfo: [NSWorkspace.applicationUserInfoKey: app])
            view.refreshRunningApps()
        }

        func resignKey() {
            panel.simulatesKey = false
            _ = panel.makeFirstResponder(nil)
            windows.post(name: NSWindow.didResignKeyNotification, object: panel)
        }
    }

    private func quitFocusFixture() -> QuitFocusFixture {
        let fixture = QuitFocusFixture(test: self, apps: makeRunningFixtures(count: 3))
        let view = fixture.view
        view.prepareForPresentation(size: view.frame.size)
        fixture.panel.contentView = view
        view.presentedOpeningFinished()
        view.focusSearch()
        return fixture
    }

    private func openRunningMenu(on button: NSButton, fixture: QuitFocusFixture, accessible: Bool = false) throws -> NSMenu {
        if accessible {
            XCTAssertTrue(button.accessibilityPerformShowMenu())
            return try XCTUnwrap(fixture.popup)
        }
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: fixture.clock.now, windowNumber: fixture.panel.windowNumber,
            context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(button.menu(for: click))
        menu.delegate?.menuWillOpen?(menu)
        return menu
    }

    private func choose(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    func testForegroundQuitRestoresSearchAndSurvivingTooltip() throws {
        for accessible in [false, true] {
            for exitBeforeResign in [false, true] {
                let fixture = quitFocusFixture()
                defer { fixture.panel.close() }
                let search = try XCTUnwrap(descendants(of: fixture.view, as: NSSearchField.self).first)
                XCTAssertTrue(fixture.panel.firstResponder === search.currentEditor())
                let target = fixture.apps[1]
                let selected = try XCTUnwrap(button(target.name, in: fixture.view))
                let menu = try openRunningMenu(on: selected, fixture: fixture, accessible: accessible)
                if exitBeforeResign {
                    let successor = fixture.apps[2]
                    if accessible {
                        target.onTerminate = { [weak fixture, weak target] in
                            guard let fixture, let target else { return }
                            fixture.activate(successor)
                            fixture.clock.now = 10.004
                            fixture.terminate(target)
                        }
                    }
                    try choose("Quit", in: menu)
                    if !accessible {
                        fixture.activate(successor)
                        fixture.clock.now = 10.004
                        fixture.terminate(target)
                    }
                    fixture.clock.now = 11
                    fixture.clock.drain()
                    XCTAssertEqual(fixture.panel.makeKeyCalls, 0)
                    menu.delegate?.menuDidClose?(menu)
                    fixture.resignKey()
                } else {
                    fixture.resignKey()
                    menu.delegate?.menuDidClose?(menu)
                    try choose("Quit", in: menu)
                    fixture.terminate(target)
                    fixture.clock.now = 10.007
                    fixture.activate(fixture.apps[2])
                }
                XCTAssertEqual(fixture.panel.makeKeyCalls, 0)
                XCTAssertEqual(target.terminateRequests, 1)
                fixture.clock.drain()
                fixture.clock.drain()
                XCTAssertEqual(fixture.panel.makeKeyCalls, 1)
                XCTAssertTrue(fixture.view.attachedWindow === fixture.panel)
                let editor = try XCTUnwrap(search.currentEditor())
                XCTAssertTrue(fixture.panel.firstResponder === editor)
                XCTAssertNil(button(target.name, in: fixture.view))

                fixture.footerClock.step(0.08)
                let survivor = try XCTUnwrap(button(fixture.apps[2].name, in: fixture.view))
                let point = survivor.convert(CGPoint(x: survivor.bounds.midX, y: survivor.bounds.midY), to: nil)
                fixture.panel.pointer = point
                let movement = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: fixture.panel.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
                survivor.mouseMoved(with: movement)
                XCTAssertTrue(descendants(of: fixture.view, as: NSTextField.self).contains {
                    $0.stringValue == fixture.apps[2].name && !$0.isHiddenOrHasHiddenAncestor
                })
            }
        }
    }

    func testQuitFocusRecoveryDoesNotRestoreStaleIntent() async throws {
        let cases = ["background", "unselected", "external", "rejected", "cancelled", "pid reused",
                     "new successor", "reopened", "new root", "rename"]
        for scenario in cases {
            let fixture = quitFocusFixture()
            defer { fixture.panel.close() }
            let target = fixture.apps[1]
            let successor = fixture.apps[2]
            let search = try XCTUnwrap(descendants(of: fixture.view, as: NSSearchField.self).first)
            let searchEditor = try XCTUnwrap(search.currentEditor())
            if scenario == "rename" {
                fixture.store.pinboard.pin(try XCTUnwrap(fixture.store.systemFileManager))
                let folder = try XCTUnwrap(fixture.store.pinboard.createFolder(from: XCTUnwrap(fixture.store.pinboard.pins.last?.id)))
                fixture.store.pinboard.renameFolder(folder, to: "Quit Fixture Folder")
                fixture.view.prepareForPresentation(size: fixture.view.frame.size)
                fixture.view.presentedOpeningFinished()
                try await waitForButton("Quit Fixture Folder", in: fixture.view)
                fixture.view.focusSearch()
            }
            if scenario == "background" { fixture.frontmost = successor }
            if scenario == "rejected" {
                target.acceptsTermination = false
                target.onTerminate = { [weak fixture] in fixture?.activate(successor) }
            }
            let buttonA = try XCTUnwrap(button(target.name, in: fixture.view))
            let menu = scenario == "external" ? nil : try openRunningMenu(on: buttonA, fixture: fixture)
            if let menu, scenario != "unselected" { try choose("Quit", in: menu) }
            if let menu { menu.delegate?.menuDidClose?(menu) }
            fixture.resignKey()
            fixture.activate(successor)
            fixture.clock.now = scenario == "cancelled" ? 10.501 : 10.004

            if scenario == "cancelled" {
                fixture.clock.drain()
                XCTAssertEqual(fixture.workspace.active, 0)
                XCTAssertEqual(fixture.windows.active, 0)
            }
            if scenario == "pid reused" {
                let replacement = RunningFixture()
                replacement.pid = target.pid
                fixture.terminate(replacement)
            } else {
                fixture.terminate(target)
            }

            if scenario == "new successor" { fixture.activate(fixture.apps[0]) }
            if scenario == "reopened" {
                fixture.view.stopMenuActions()
                fixture.view.prepareForPresentation(size: fixture.view.frame.size)
            }
            if scenario == "new root" {
                _ = try openRunningMenu(on: XCTUnwrap(button(successor.name, in: fixture.view)), fixture: fixture)
            }
            if scenario == "rename" {
                let folder = try XCTUnwrap(button("Quit Fixture Folder", in: fixture.view))
                let renameMenu = try openRunningMenu(on: folder, fixture: fixture)
                try choose("Rename Folder", in: renameMenu)
                let field = try XCTUnwrap(descendants(of: fixture.view, as: NSTextField.self).first {
                    $0.accessibilityLabel() == "Rename Folder"
                })
                let current = try XCTUnwrap(field.currentEditor())
                XCTAssertTrue(current === searchEditor)
                fixture.clock.drain()
                XCTAssertTrue(field.currentEditor() === fixture.panel.firstResponder)
                XCTAssertNil(search.currentEditor())
            }
            fixture.clock.drain()
            fixture.clock.drain()
            XCTAssertEqual(fixture.panel.makeKeyCalls, 0, scenario)
            XCTAssertEqual(target.terminateRequests, ["unselected", "external"].contains(scenario) ? 0 : 1, scenario)
        }

        let fixture = quitFocusFixture()
        defer { fixture.panel.close() }
        let first = fixture.apps[1]
        let second = fixture.apps[2]
        let menu = try openRunningMenu(on: XCTUnwrap(button(first.name, in: fixture.view)), fixture: fixture)
        try choose("Quit", in: menu)
        fixture.activate(second)
        fixture.terminate(first)
        menu.delegate?.menuDidClose?(menu)
        fixture.resignKey()
        let obsolete = Array(fixture.clock.calls.indices)
        XCTAssertGreaterThanOrEqual(obsolete.count, 2)
        fixture.panel.simulatesKey = true
        fixture.view.focusSearch()
        let secondMenu = try openRunningMenu(on: XCTUnwrap(button(second.name, in: fixture.view)), fixture: fixture)
        try choose("Quit", in: secondMenu)
        XCTAssertEqual(second.terminateRequests, 1)
        fixture.clock.deliverEvenIfCancelled(obsolete)
        XCTAssertEqual(fixture.panel.makeKeyCalls, 0)
        XCTAssertEqual(fixture.workspace.active, 2)
        secondMenu.delegate?.menuDidClose?(secondMenu)
        fixture.activate(fixture.apps[0])
        fixture.terminate(second)
        fixture.resignKey()
        fixture.clock.drain()
        XCTAssertEqual(fixture.panel.makeKeyCalls, 1)
    }

    func testRunningFooterAnimationUsesOldClipAndClearsOnDismiss() throws {
        let fixtures = makeRunningFixtures(count: 12)
        var running = fixtures
        let frame = CGRect(x: 0, y: 0, width: 430, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.simulatesVisibility = true
        defer { panel.close() }
        let clock = FooterClock()
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: makeAppsFixtureStore(applicationDirectories: [],
            runningApplicationSnapshot: { running }), reduceMotion: { false }, runningFooterFrameSource: clock.start) {}
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        view.presentedOpeningFinished()
        let first = try XCTUnwrap(button(fixtures[0].name, in: view))
        let scroll = try XCTUnwrap(first.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let footer = try XCTUnwrap(scroll.parentView)
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 20, y: 0))
        scroll.reflectScrolledClipView(clip)
        let region = first.bounds.intersection(first.convert(scroll.documentVisibleRect, from: document))
        XCTAssertGreaterThan(region.width, 0)
        XCTAssertLessThan(region.width, first.bounds.width)
        let formerClip = footer.convert(region, from: first)
        func exitImages() -> [NSImageView] { footer.subviews.compactMap { $0 as? NSImageView } }

        running.removeFirst()
        view.refreshRunningApps()
        XCTAssertNil(button(fixtures[0].name, in: view))
        XCTAssertNil(first.parentView)
        let departing = try XCTUnwrap(exitImages().first)
        XCTAssertEqual(departing.frame, formerClip)
        XCTAssertFalse(departing.isAccessibilityElement())
        XCTAssertNil(departing.hitTest(CGPoint(x: formerClip.midX, y: formerClip.midY)))
        XCTAssertNotNil(departing.layer?.animation(forKey: "apps-running-exit"))

        running.insert(fixtures[0], at: 0)
        view.refreshRunningApps()
        XCTAssertNil(departing.parentView)
        XCTAssertNotNil(button(fixtures[0].name, in: view))
        running = [fixtures[0]]
        view.refreshRunningApps()
        view.stopMenuActions()
        XCTAssertTrue(exitImages().isEmpty)
        view.prepareForPresentation(size: frame.size)
        view.presentedOpeningFinished()
        running = []
        view.refreshRunningApps()
        XCTAssertEqual(exitImages().count, 1)
        clock.step(0.16)
        XCTAssertEqual(scroll.frame.width, 0)
        view.stopMenuActions()
        XCTAssertTrue(exitImages().isEmpty)
    }

    private func makeRunningFixtures(count: Int) -> [RunningFixture] {
        (0..<count).map { index in
            let app = RunningFixture()
            app.pid += pid_t(index)
            app.name = "Running \(index)"
            app.identifier += ".\(index)"
            app.location = nil
            return app
        }
    }

    private func runningMenuItem(_ title: String, on button: NSButton) throws -> NSMenuItem {
        let click = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        return try XCTUnwrap(button.menu(for: click)?.items.first { $0.title == title })
    }

    func testSystemFileManagerOccupiesTheLeadingSlotOutsideTheRunningScroller() throws {
        let suite = "DeskMote.AppsMenuViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let other = RunningFixture()
        let manager = RunningFixture()
        manager.pid = 50_102
        manager.name = "File Manager Fixture"
        manager.identifier = "test.file.manager"
        let application = AppsMenuApplication(id: manager.identifier, name: manager.name,
            url: try XCTUnwrap(manager.location), category: "utilities")
        var runningApplications = [other, manager]
        var opened: [URL] = []
        var intents: [AppsLauncher.OpenIntent] = []
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [],
                                  runningApplicationSnapshot: { runningApplications },
                                  systemFileManager: application, openApplication: { url, intent in
            opened.append(url)
            intents.append(intent)
        })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) {}
        let leading = try XCTUnwrap(button(manager.name, in: view))
        let running = try XCTUnwrap(button(other.name, in: view))
        XCTAssertNil(leading.enclosingScrollView)
        XCTAssertLessThan(leading.convert(leading.bounds, to: view).minX,
                          running.convert(running.bounds, to: view).minX)
        XCTAssertEqual(descendants(of: view, as: NSButton.self).filter { $0.title == manager.name }.count, 1)
        runningApplications = [other]
        var dismissed = false
        let reopened = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: view.frame, store: store) { dismissed = true }
        let stoppedManager = try XCTUnwrap(button(manager.name, in: reopened))
        XCTAssertNil(stoppedManager.enclosingScrollView)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stoppedManager.action), to: stoppedManager.target, from: stoppedManager))
        XCTAssertEqual(opened, [application.url])
        XCTAssertEqual(intents, [.foreground])
        XCTAssertTrue(dismissed)
    }

    func testRunningApplicationClickUsesOpeningInsteadOfOnlyActivation() throws {
        let app = RunningFixture()
        app.location = URL(fileURLWithPath: "/nonexistent/DeskMote Test Fixture.app")
        var dismissed = false
        var opened: [URL] = []
        var intents: [AppsLauncher.OpenIntent] = []
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { [app] },
                                  openApplication: { url, intent in
            opened.append(url)
            intents.append(intent)
        })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) { dismissed = true }
        let target = try XCTUnwrap(button(app.name, in: view))
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(target.action), to: target.target, from: target))
        XCTAssertTrue(dismissed)
        XCTAssertEqual(app.activateRequests, 0)
        XCTAssertEqual(opened, [try XCTUnwrap(app.location)])
        XCTAssertEqual(intents, [.foreground])
    }

    func testRunningAppsHoverShowsOnlyNameAndUsesTheBundleIcon() async throws {
        let app = RunningFixture()
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { [app] })
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let window = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: store) {}
        window.contentView = view
        let button = try XCTUnwrap(button("Running Fixture", in: view))
        let selection = try XCTUnwrap(button.subviews.compactMap { $0 as? NSBox }.first)
        let imageView = try XCTUnwrap(button.subviews.compactMap { $0 as? NSImageView }.first)
        let deadline = ContinuousClock.now + .seconds(1)
        while imageView.image == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(imageView.image)
        XCTAssertFalse(imageView.image === app.suppliedIcon)
        func tooltip() -> NSTextField? {
            descendants(of: view, as: NSTextField.self).first {
                $0.stringValue == app.localizedName && !$0.isDescendant(of: button)
            }
        }
        func hoverEvent(_ kind: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: kind, location: window.pointer, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 1, trackingNumber: 1, userData: nil))
        }
        XCTAssertNil(tooltip())
        window.pointer = button.convert(CGPoint(x: button.bounds.midX, y: button.bounds.midY), to: nil)
        button.mouseEntered(with: try hoverEvent(.mouseEntered))
        let title = try XCTUnwrap(tooltip())
        let titleFrame = title.convert(title.bounds, to: nil)
        let iconFrame = imageView.convert(imageView.bounds, to: nil)
        XCTAssertGreaterThan(titleFrame.minY, iconFrame.maxY)
        XCTAssertEqual(titleFrame.midX, iconFrame.midX, accuracy: 0.5)
        XCTAssertEqual(selection.fillColor.alphaComponent, 0)
        XCTAssertFalse(window.isVisible)
        window.pointer = .zero
        button.mouseExited(with: try hoverEvent(.mouseExited))
        XCTAssertNil(tooltip())
    }

    func testRunningIconMatchesPinnedSizeAndCentersWithItsDot() async throws {
        let app = RunningFixture()
        let finderIcon = try XCTUnwrap(NSImage(contentsOfFile: "/System/Library/CoreServices/Finder.app/Contents/Resources/Finder.icns"))
        let fixture = try makeCatalog(names: ["Pinned Fixture"], runningApplications: [app], readIcon: { _ in finderIcon })
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().forEach(fixture.store.pinboard.pin)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        panel.contentView = view
        try await waitForButton("Pinned Fixture", in: view)
        let pinned = try XCTUnwrap(button("Pinned Fixture", in: view))
        let running = try XCTUnwrap(button("Running Fixture", in: view))
        let icon = try XCTUnwrap(running.subviews.compactMap { $0 as? NSImageView }.first)
        let pinnedIcon = try XCTUnwrap(pinned.subviews.compactMap { $0 as? NSImageView }.first)
        let footer = try XCTUnwrap(running.enclosingScrollView?.parentView)
        let deadline = ContinuousClock.now + .seconds(1)
        while icon.image == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(icon.image)
        XCTAssertEqual(icon.frame.size, pinnedIcon.frame.size)

        let renderModes = [NSAppearance.Name.aqua, .darkAqua].flatMap { appearance in
            [1, 2].map { (appearance, $0) }
        }
        for (appearance, scale) in renderModes {
            view.appearance = NSAppearance(named: appearance)
            let pixelsWide = Int(footer.bounds.width) * scale
            let pixelsHigh = Int(footer.bounds.height) * scale
            let bitmap = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = footer.bounds.size
            footer.effectiveAppearance.performAsCurrentDrawingAppearance { footer.cacheDisplay(in: footer.bounds, to: bitmap) }
            if appearance == .darkAqua, scale == 1, let png = bitmap.representation(using: .png, properties: [:]) {
                let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
                attachment.name = "Apps running footer"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
            let center = Int(icon.convert(icon.bounds, to: footer).midX) * scale
            let rows = (2 * scale..<(pixelsHigh - 2 * scale)).filter { y in
                ((center - 5 * scale)...(center + 5 * scale)).contains { x in
                    (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.4
                }
            }
            let first = try XCTUnwrap(rows.first)
            let last = try XCTUnwrap(rows.last)
            XCTAssertGreaterThan(last - first, 36 * scale)
            XCTAssertEqual(CGFloat(first + last + 1) / CGFloat(2 * scale), footer.bounds.midY, accuracy: 1)
        }
    }

    func testRunningAppContextMenuShowsNativeActionsAndRoutesHideToTheApp() throws {
        let app = RunningFixture()
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { [app] })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: store) {}
        let button = try XCTUnwrap(button("Running Fixture", in: view))
        let rightClick = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                         timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                                                         clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(button.menu(for: rightClick))
        XCTAssertEqual(menu.items.first { $0.title == "Options" }?.submenu?.items.map(\.title), ["Show in Finder"])
        XCTAssertNotNil(menu.items.first { $0.title == "Quit" })
        let hide = try XCTUnwrap(menu.items.first { $0.title == "Hide" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(hide.action), to: hide.target, from: hide))
        XCTAssertEqual(app.hideRequests, 1)
        app.hiddenState = true
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(hide.action), to: hide.target, from: hide))
        XCTAssertEqual(app.activateRequests, 0)
    }

    func testScrollKeepsHoverOnOnlyTheRowUnderTheStationaryPointer() async throws {
        let fixture = try makeCatalog(names: (1...25).map { "Test App \($0)" })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let window = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        window.contentView = view
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        search.stringValue = "Test App"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        try await waitForButton("Test App 1", in: view)
        let first = try XCTUnwrap(button("Test App 1", in: view))
        let second = try XCTUnwrap(button("Test App 2", in: view))
        func hasHover(_ button: NSButton) -> Bool { hoverGlass(in: button) != nil }
        let scroll = try XCTUnwrap(first.enclosingScrollView)
        let pointer = first.convert(CGPoint(x: first.bounds.midX, y: first.bounds.midY), to: nil)
        let enter = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: pointer, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime + 2, windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 1, userData: nil))
        first.mouseEntered(with: enter)
        XCTAssertTrue(hasHover(first))

        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: clip.bounds.minX, y: clip.bounds.minY + second.frame.minY - first.frame.minY))
        scroll.reflectScrolledClipView(clip)

        XCTAssertFalse(hasHover(first))
        XCTAssertTrue(hasHover(second))

        let outside = CGPoint(x: -1, y: -1)
        let staleExit = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseExited, location: outside, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 1, windowNumber: window.windowNumber, context: nil,
            eventNumber: 2, trackingNumber: 1, userData: nil))
        first.mouseExited(with: staleExit)
        XCTAssertTrue(hasHover(second))
        let exit = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseExited, location: outside, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime + 3, windowNumber: window.windowNumber, context: nil,
            eventNumber: 3, trackingNumber: 1, userData: nil))
        second.mouseExited(with: exit)
        scroll.reflectScrolledClipView(clip)
        XCTAssertFalse(hasHover(second))
    }

    func testNativeViewModeIsAccessibleAndFitsTheAllHeader() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        _ = await fixture.store.loadCatalog()
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        let app = try XCTUnwrap(Bundle(url: products.appendingPathComponent("DeskMote.app")))
        let locales = app.localizations.filter { $0 != "Base" }
        XCTAssertGreaterThan(locales.count, 1)
        let configurations: [(NSAppearance.Name, Int, Int)] = [
            (.aqua, 1, 642), (.aqua, 2, 600), (.darkAqua, 1, 642), (.darkAqua, 2, 600),
            (.aqua, 1, 506), (.darkAqua, 2, 506),
        ]
        let modes: [(mode: AppsMenuCatalogMode, title: String)] = [(.list, "List"), (.grid, "Grid"), (.category, "Category")]
        for (appearance, scale, width) in configurations {
            fixture.store.preferences.catalogMode = .list
            let frame = CGRect(x: 0, y: 0, width: width, height: 676)
            let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.simulatedBackingScale = CGFloat(scale)
            defer { panel.close() }
            let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                frame: frame, store: fixture.store, reduceMotion: { true }) {}
            view.appearance = NSAppearance(named: appearance)
            view.prepareForPresentation(size: frame.size)
            panel.contentView = view
            for (index, selection) in modes.enumerated() {
                let popup = try modePopup(in: view)
                let heading = try checkNativeViewModeHeader(popup, mode: selection.mode, title: selection.title, width: width, scale: scale)
                if selection.mode == .list {
                    try checkLocalizedViewModeWidths(app: app, locales: locales, popup: popup,
                                                     availableWidth: popup.frame.maxX - heading.frame.maxX)
                }

                view.stopMenuActions()
                panel.contentView = nil
                view.prepareForPresentation(size: frame.size)
                panel.contentView = view
                let reopened = try modePopup(in: view)
                XCTAssertFalse(reopened === popup)
                _ = try checkNativeViewModeHeader(reopened, mode: selection.mode, title: selection.title, width: width, scale: scale)
                if index + 1 < modes.count {
                    try selectMode(modes[index + 1].mode, in: reopened)
                }
            }
            XCTAssertFalse(panel.isVisible)
        }
    }

    private func checkNativeViewModeHeader(_ popup: NSPopUpButton, mode: AppsMenuCatalogMode,
                                           title: String, width: Int, scale: Int) throws -> NSTextField {
        let header = try XCTUnwrap(popup.parentView)
        let labels = header.subviews.compactMap { $0 as? NSTextField }
        let heading = try XCTUnwrap(labels.first { $0.stringValue == "All" })
        let host = mode == .category ? header : try XCTUnwrap(header.parentView)
        let children = try XCTUnwrap(host.accessibilityChildren() as? [any NSAccessibilityProtocol])
        XCTAssertFalse(labels.contains { $0.stringValue == "View:" })
        if mode != .category {
            XCTAssertTrue(children.contains { $0 as? NSTextField === heading })
        }
        XCTAssertTrue(children.contains { $0 as? NSPopUpButton === popup })
        XCTAssertTrue(popup.isAccessibilityElement())
        XCTAssertEqual(popup.accessibilityRole(), .popUpButton)
        XCTAssertEqual(popup.accessibilityLabel(), "View:")
        XCTAssertEqual(popup.titleOfSelectedItem, title)
        XCTAssertEqual(popup.accessibilityValue() as? String, title)
        XCTAssertTrue(header.bounds.contains(heading.frame))
        XCTAssertTrue(header.bounds.contains(popup.frame))
        XCTAssertLessThanOrEqual(heading.frame.maxX, popup.frame.minX)
        XCTAssertEqual(popup.frame.maxX, 584 * CGFloat(width) / 642, accuracy: 0.01)
        XCTAssertGreaterThanOrEqual(popup.frame.width, popup.fittingSize.width - 0.5)
        XCTAssertEqual(popup.frame.height, popup.fittingSize.height, accuracy: 0.01)
        try checkNativeViewModeInk(heading: heading, popup: popup, in: header, scale: scale)
        return heading
    }

    private func checkLocalizedViewModeWidths(app: Bundle, locales: [String], popup: NSPopUpButton,
                                              availableWidth: CGFloat) throws {
        for locale in locales {
            let path = try XCTUnwrap(app.path(forResource: "Apps", ofType: "strings", inDirectory: nil,
                                             forLocalization: locale), locale)
            let localized = try XCTUnwrap(NSDictionary(contentsOfFile: path) as? [String: String])
            let reference = NSPopUpButton(frame: .zero, pullsDown: false)
            reference.controlSize = popup.controlSize
            reference.addItems(withTitles: try popup.itemTitles.map { try XCTUnwrap(localized[$0]) })
            XCTAssertFalse(try XCTUnwrap(localized["View:"]).isEmpty, locale)
            for item in reference.itemArray {
                reference.select(item)
                XCTAssertLessThanOrEqual(ceil(reference.fittingSize.width), availableWidth, locale)
            }
        }
    }

    private func checkNativeViewModeInk(heading: NSTextField, popup: NSPopUpButton, in header: NSView,
                                        scale: Int) throws {
        header.layoutSubtreeIfNeeded()
        let region = CGRect(x: 0, y: 0, width: ceil(header.bounds.width), height: 26)
        let bitmap = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(region.width) * scale,
            pixelsHigh: Int(region.height) * scale, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = region.size
        header.effectiveAppearance.performAsCurrentDrawingAppearance {
            header.cacheDisplay(in: region, to: bitmap)
        }

        let appearance = header.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let pixelScale = CGFloat(scale)
        func lowerInkRow(in crop: CGRect) -> Int? {
            let columns = Int(ceil(crop.minX * pixelScale))..<Int(floor(crop.maxX * pixelScale))
            let rows = Int(ceil(crop.minY * pixelScale))..<Int(floor(crop.maxY * pixelScale))
            return rows.reversed().first { y in
                columns.contains { x in
                    guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                          pixel.alphaComponent > 0.8 else { return false }
                    let luminance = (pixel.redComponent + pixel.greenComponent + pixel.blueComponent) / 3
                    return appearance == .darkAqua ? luminance > 0.60 : luminance < 0.35
                }
            }
        }

        let headingGlyphs = CGRect(x: heading.frame.minX + 1, y: heading.frame.minY,
                                   width: 24, height: heading.frame.height)
        let leadingModeGlyph = CGRect(x: popup.frame.minX + 6, y: popup.frame.minY + 4,
                                      width: 10, height: popup.frame.height - 7)
        let message = "\(popup.titleOfSelectedItem ?? "") at \(header.bounds.width) pt, \(scale)×, \(appearance?.rawValue ?? "")"
        let headingRow = try XCTUnwrap(lowerInkRow(in: headingGlyphs), message)
        let modeRow = try XCTUnwrap(lowerInkRow(in: leadingModeGlyph), message)
        XCTAssertLessThanOrEqual(abs(headingRow - modeRow), 1, "\(message), ink rows \(headingRow) and \(modeRow)")
    }

    func testAllShowsNoticeWhenSpotlightCatalogIsUnavailable() async {
        let store = makeAppsFixtureStore(applicationDirectories: [], runningApplicationSnapshot: { [] }, readIndex: { _ in nil })
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: store, dismiss: {})
        _ = await store.loadCatalog()
        view.prepareForPresentation(size: frame.size)

        let notice = String(localized: "macOS app catalog is unavailable.")
        XCTAssertTrue(descendants(of: view, as: NSTextField.self).contains { $0.stringValue == notice })
    }

    func testAllCatalogKeepsHorizontalOriginWhenViewportIsNarrowerThanDocument() async throws {
        let fixture = try makeCatalog(names: (1...25).map { "Test App \($0)" })
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Test App 1", in: view)
        let scroller = try XCTUnwrap(button("Test App 1", in: view)?.enclosingScrollView)
        let document = try XCTUnwrap(scroller.documentView)
        let clip = scroller.contentView
        clip.frame.size.width -= 36
        XCTAssertGreaterThan(document.frame.width, clip.bounds.width)

        let origin = clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 24, dy: 100)).origin
        clip.scroll(to: origin)
        scroller.reflectScrolledClipView(clip)

        XCTAssertEqual(clip.bounds.minX, 0)
        XCTAssertEqual(clip.bounds.minY, 100)
    }

    func testLargeCatalogRendersIconsOnlyNearTheViewport() async throws {
        let names = (0..<180).map { "Test App " + String(("00" + String($0)).suffix(3)) }
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        let started = ContinuousClock.now
        try await waitForButton(names[0], in: view)
        let first = try XCTUnwrap(button(names[0], in: view))
        let scroller = try XCTUnwrap(first.enclosingScrollView)
        let rows = descendants(of: scroller, as: NSButton.self).filter { $0.title.hasPrefix("Test App") }
        func hasIcon(_ row: NSButton) -> Bool { row.subviews.contains { $0 is NSImageView } }
        XCTAssertTrue(hasIcon(first))
        XCTAssertNil(button(names[names.count - 1], in: view))
        XCTAssertLessThan(rows.filter(hasIcon).count, 38)
        print("Catalog first viewport: \(started.duration(to: .now)); rendered \(rows.filter(hasIcon).count) rows")

        let clip = scroller.contentView
        let document = try XCTUnwrap(scroller.documentView)
        clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: document.frame.height)).origin)
        scroller.reflectScrolledClipView(clip)
        let last = try XCTUnwrap(button(names[names.count - 1], in: view))
        XCTAssertTrue(hasIcon(last))
    }

    func testExpandingAndPinningKeepTheExistingAllRows() async throws {
        let names = (0..<30).map { "Test App " + String(("00" + String($0)).suffix(2)) }
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().suffix(16).forEach(fixture.store.pinboard.pin)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        let name = names[0]
        try await waitForButton(name, in: view)
        let row = try XCTUnwrap(button(name, in: view))

        try XCTUnwrap(button("Show all", in: view)).performClick(nil)
        XCTAssertTrue(row === button(name, in: view))
        try XCTUnwrap(button("Show less", in: view)).performClick(nil)
        XCTAssertTrue(row === button(name, in: view))

        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                                                    clickCount: 1, pressure: 1))
        let menu = try XCTUnwrap(row.menu(for: event))
        let pin = try XCTUnwrap(menu.items.first { $0.title == "Pin" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pin.action), to: pin.target, from: pin))
        let deadline = ContinuousClock.now + .seconds(1)
        while fixture.store.pinboard.pins.count < 17, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(fixture.store.pinboard.pins.count, 17)
        let allRow = descendants(of: view, as: NSButton.self).first {
            $0.title == name && $0.identifier?.rawValue.hasPrefix("catalog-app-") == true
        }
        XCTAssertTrue(row === allRow)
    }

    func testAllModesPrepareBeforeTheFirstSwitch() async throws {
        let names = (0..<180).map { "Test App " + String(("00" + String($0)).suffix(3)) }
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Test App 000", in: view)
        let listRow = try XCTUnwrap(button("Test App 000", in: view))
        let expected = Set(AppsMenuCatalogMode.allCases)
        let deadline = ContinuousClock.now + .seconds(1)
        while view.preparedViewModes != expected, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(view.preparedViewModes, expected)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        XCTAssertTrue(button("Test App 000", in: view) === listRow)
        XCTAssertNil(button("Test App 179", in: view))
    }

    func testAlphabeticalGeometryRevealsUninstantiatedTarget() throws {
        let apps = (0..<90).map { index in
            AppsMenuApplication(id: "fixture.app.\(index)", name: index == 89 ? "Zebra" : "Apple \(index)",
                url: URL(fileURLWithPath: "/fixture/\(index).app"), category: "utilities")
        }
        let last = NSUserInterfaceItemIdentifier("catalog-app-fixture.app.89")
        let first = NSUserInterfaceItemIdentifier("catalog-app-fixture.app.0")
        let firstClip = CGRect(x: 0, y: 0, width: 642, height: 520)
        for width in [642.0, 600.0] as [CGFloat] {
            let geometry = AppsCatalogGeometry(width: width)
            let scale = width / 642
            for grid in [false, true] {
                let layout = geometry.alphabeticalLayout(apps, grid: grid, top: 44.5)
                let sections = layout.items.map(\.identifier.rawValue).filter { $0.hasPrefix("section-") }
                XCTAssertEqual(sections, ["section-A", "section-Z"])
                XCTAssertEqual(layout.height, grid ? 1500.5 : 3924.5)
                let firstFrame = try XCTUnwrap(layout.frame(for: first))
                let lastFrame = try XCTUnwrap(layout.frame(for: last))
                if grid {
                    XCTAssertEqual(firstFrame.midX, 81 * scale, accuracy: 0.001)
                    XCTAssertEqual(firstFrame.width, 96 * scale - 2, accuracy: 0.001)
                    XCTAssertEqual(firstFrame.minY, 77.5)
                    XCTAssertEqual(lastFrame.minY, 1393.5)
                } else {
                    XCTAssertEqual(firstFrame.minX, 62 * scale, accuracy: 0.001)
                    XCTAssertEqual(firstFrame.width, width - 124 * scale, accuracy: 0.001)
                    XCTAssertEqual(firstFrame.minY, 78.5)
                    XCTAssertEqual(lastFrame.minY, 3866.5)
                }
                XCTAssertTrue(layout.items(intersecting: firstClip).contains { $0.identifier == first })
                XCTAssertFalse(layout.items(intersecting: firstClip).contains { $0.identifier == last })
            }
        }
    }

    func testListGridSwitchFixtureTiming() async throws {
        let names = (0..<180).map { "Catalog Fixture " + String(("00" + String($0)).suffix(3)) }
        for scale in [1.0, 2.0] as [CGFloat] {
            let fixture = try makeCatalog(names: names, readIcon: { _ in NSImage(size: CGSize(width: 64, height: 64)) })
            defer { fixture.cleanUp() }
            let frame = CGRect(x: 0, y: 0, width: scale == 1 ? 642 : 600, height: 676)
            let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.simulatedBackingScale = scale
            panel.isReleasedWhenClosed = false
            defer { panel.close() }
            let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                    frame: frame, store: fixture.store, reduceMotion: { true }) {}
            panel.contentView = view
            try await waitForButton(names[0], in: view)
            let readyDeadline = ContinuousClock.now + .seconds(2)
            while view.preparedViewModes.count < AppsMenuCatalogMode.allCases.count,
                  ContinuousClock.now < readyDeadline { await Task.yield() }
            XCTAssertEqual(view.preparedViewModes, Set(AppsMenuCatalogMode.allCases))
            for iteration in 0..<12 {
                let mode: AppsMenuCatalogMode = iteration.isMultiple(of: 2) ? .grid : .list
                let selected = mode.rawValue.capitalized
                let control = try modePopup(in: view)
                let start = ContinuousClock.now
                try selectMode(mode, in: control)
                XCTAssertEqual(fixture.store.preferences.catalogMode, mode)
                view.layoutSubtreeIfNeeded()
                let duration = start.duration(to: .now).components
                XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, selected)
                XCTAssertNotNil(button(names[0], in: view))
                let elapsed = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
                let mounted = descendants(of: view, as: NSButton.self).filter {
                    $0.identifier?.rawValue.hasPrefix("catalog-app-") == true
                }.count
                print("list-grid-fixture scale=\(scale) step=\(iteration) mode=\(selected) ms=\(elapsed) controls=\(mounted)")
            }
        }
    }

    func testListGridKeepsOneAllHostAndBoundsMaterializedRows() async throws {
        let names = (0..<90).map { "Catalog App " + String(("00" + String($0)).suffix(3)) }
        var opened: [URL] = []
        let fixture = try makeCatalog(names: names, openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let apps = fixture.store.installedApplications()
        let first = try XCTUnwrap(apps.first { $0.name == names[0] })
        let last = try XCTUnwrap(apps.first { $0.name == names[89] })
        fixture.store.pinboard.pin(first)
        let pin = try XCTUnwrap(fixture.store.pinboard.pins.first)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store) {}
        panel.contentView = view
        let deadline = ContinuousClock.now + .seconds(2)
        while catalogButton(first.id, in: view) == nil, ContinuousClock.now < deadline { await Task.yield() }
        let listHost = try XCTUnwrap(catalogButton(first.id, in: view)?.parentView)
        let pinned = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
            $0.identifier?.rawValue == "pin-\(pin.id)"
        })
        try selectMode(.grid, in: modePopup(in: view))
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "Grid")
        let gridHost = try XCTUnwrap(catalogButton(first.id, in: view)?.parentView)
        XCTAssertTrue(listHost === gridHost)
        XCTAssertTrue(pinned.parentView != nil)
        XCTAssertLessThan(gridHost.subviews.compactMap { $0 as? NSButton }.count, names.count)
        XCTAssertNil(catalogButton(last.id, in: view))

        let offscreen = try XCTUnwrap((gridHost.accessibilityChildren() as? [any NSAccessibilityProtocol])?.compactMap { $0 as? NSAccessibilityElement }
            .first { $0.accessibilityLabel() == last.name })
        XCTAssertTrue(offscreen.accessibilityPerformPress())
        let revealed = try XCTUnwrap(catalogButton(last.id, in: view))
        let scroll = try XCTUnwrap(revealed.enclosingScrollView)
        XCTAssertTrue(revealed.convert(revealed.bounds, to: scroll.documentView).intersects(scroll.documentVisibleRect))
        XCTAssertEqual(opened, [last.url])
    }

    func testReusedRowIgnoresPriorIconAndRoutesCurrentAction() async throws {
        let names = (0..<90).map { "Catalog App " + String(("00" + String($0)).suffix(3)) }
        let artwork = NSImage(size: CGSize(width: 64, height: 64))
        var delayed: CheckedContinuation<NSImage, Never>?
        let awaitingOld = MainActorFixture(true)
        var opened: [URL] = []
        let fixture = try makeCatalog(names: names, readIcon: { url in
            if awaitingOld.value, url.deletingPathExtension().lastPathComponent == names[0] {
                return await withCheckedContinuation { delayed = $0 }
            }
            return artwork
        }, openApplication: { url, _ in opened.append(url) })
        defer {
            delayed?.resume(returning: artwork)
            fixture.cleanUp()
        }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton(names[0], in: view)
        let original = try XCTUnwrap(button(names[0], in: view))
        let oldIcon = try XCTUnwrap(original.subviews.compactMap { $0 as? NSImageView }.first)
        let stalePin = try runningMenuItem("Pin", on: original)
        let deadline = ContinuousClock.now + .seconds(2)
        while delayed == nil, ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertNotNil(delayed)

        let scroll = try XCTUnwrap(original.enclosingScrollView)
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: 2000))
        scroll.reflectScrolledClipView(clip)
        XCTAssertNil(button(names[0], in: view))
        let current = try XCTUnwrap(descendants(of: view, as: NSButton.self).first { $0 === original })
        let application = try XCTUnwrap(fixture.store.installedApplications().first { $0.name == current.title })
        XCTAssertNotEqual(application.name, names[0])
        XCTAssertEqual(current.accessibilityLabel(), application.name)
        XCTAssertNil(oldIcon.parentView)
        let imageView = try XCTUnwrap(current.subviews.compactMap { $0 as? NSImageView }.first)
        let iconDeadline = ContinuousClock.now + .seconds(2)
        while imageView.image == nil, ContinuousClock.now < iconDeadline { await Task.yield() }
        let image = try XCTUnwrap(imageView.image)
        awaitingOld.value = false
        delayed?.resume(returning: NSImage(size: CGSize(width: 24, height: 24)))
        delayed = nil
        await Task.yield()
        XCTAssertTrue(imageView.image === image)

        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stalePin.action), to: stalePin.target, from: stalePin))
        await Task.yield()
        XCTAssertTrue(fixture.store.pinboard.pins.isEmpty)
        let revealedPosition = clip.bounds.origin
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(current.action), to: current.target, from: current))
        XCTAssertEqual(opened, [application.url])
        view.prepareForPresentation(size: view.frame.size)
        clip.scroll(to: revealedPosition)
        scroll.reflectScrolledClipView(clip)
        let reopenedRow = try XCTUnwrap(catalogButton(application.id, in: view))
        let currentPin = try runningMenuItem("Pin", on: reopenedRow)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(currentPin.action), to: currentPin.target, from: currentPin))
        let pinDeadline = ContinuousClock.now + .seconds(1)
        while fixture.store.pinboard.pins.isEmpty, ContinuousClock.now < pinDeadline { await Task.yield() }
        XCTAssertEqual(fixture.store.pinboard.pins.first?.applicationIDs, [application.id])
    }

    private func catalogButton(_ id: String, in view: NSView) -> NSButton? {
        descendants(of: view, as: NSButton.self).first { $0.identifier?.rawValue == "catalog-app-\(id)" }
    }

    func testRetainedAccessibilityItemKeepsItsTargetWhenAControlIsReused() async throws {
        let names = (0..<90).map { "Catalog App " + String(("00" + String($0)).suffix(3)) }
        var opened: [URL] = []
        let fixture = try makeCatalog(names: names, openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let first = try XCTUnwrap(fixture.store.installedApplications().first { $0.name == names[0] })
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton(first.name, in: view)
        let original = try XCTUnwrap(catalogButton(first.id, in: view))
        let host = try XCTUnwrap(original.parentView)
        func firstAccessibilityItem() -> AnyObject? {
            (host.accessibilityChildren() as? [any NSAccessibilityProtocol])?.first { item in
                if let button = item as? NSButton { return button.accessibilityLabel() == first.name }
                return (item as? NSAccessibilityElement)?.accessibilityLabel() == first.name
            }.map { $0 as AnyObject }
        }
        let retained = try XCTUnwrap(firstAccessibilityItem())
        let scroll = try XCTUnwrap(original.enclosingScrollView)
        let clip = scroll.contentView
        func scrollAway() {
            clip.scroll(to: CGPoint(x: 0, y: 2000))
            scroll.reflectScrolledClipView(clip)
        }
        scrollAway()
        XCTAssertNotEqual(original.title, first.name)
        XCTAssertTrue(firstAccessibilityItem() === retained)
        let element = try XCTUnwrap(retained as? NSAccessibilityElement)
        _ = element.accessibilityPerformShowMenu()
        let revealed = try XCTUnwrap(catalogButton(first.id, in: view))
        XCTAssertTrue(revealed.convert(revealed.bounds, to: scroll.documentView).intersects(scroll.documentVisibleRect))
        XCTAssertEqual(try runningMenuItem("Pin", on: revealed).title, "Pin")
        scrollAway()
        XCTAssertTrue(element.accessibilityPerformPress())
        XCTAssertEqual(opened, [first.url])
    }

    func testCachedAllExposesItsHeadingModeAndUnavailableNoticeToAccessibility() async throws {
        let fixture = try makeCatalog(names: ["Fixture App"])
        defer { fixture.cleanUp() }
        let application = try XCTUnwrap(fixture.store.installedApplications().first)
        let roots = [application.url.deletingLastPathComponent()]
        let indexed = AppsMenuIndexedApplication(url: application.url, displayName: application.name, hiddenBySystem: false)
        let warm = makeAppsFixtureStore(defaults: fixture.defaults, applicationDirectories: roots, readIndex: { _ in [indexed] })
        _ = await warm.loadCatalog()
        let failing = makeAppsFixtureStore(defaults: fixture.defaults, applicationDirectories: roots, readIndex: { _ in nil })
        let snapshot = await failing.loadCatalog()
        XCTAssertTrue(snapshot.allUnavailable)
        XCTAssertEqual(snapshot.all?.map(\.id), [application.id])
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: failing) {}
        let host = try XCTUnwrap(catalogButton(application.id, in: view)?.parentView)
        let accessible = (host.accessibilityChildren() as? [any NSAccessibilityProtocol] ?? []).compactMap { item -> String? in
            if let text = item as? NSTextField { return text.stringValue }
            if let button = item as? NSButton { return button.accessibilityLabel() }
            return (item as? NSAccessibilityElement)?.accessibilityLabel()
        }
        XCTAssertTrue(accessible.contains("All"))
        XCTAssertTrue(accessible.contains("View:"))
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "List")
        XCTAssertTrue(accessible.contains("macOS app catalog is unavailable."))
    }

    func testReopenedMenuShowsCachedApplicationsImmediately() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let first = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        try await waitForButton("Calculator", in: first)
        let reopened = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        XCTAssertNotNil(button("Calculator", in: reopened))
        XCTAssertFalse(descendants(of: reopened, as: NSTextField.self).contains { $0.stringValue == "Loading apps…" })
    }

    func testCatalogShowsRowsBeforeRequestedIconsArrive() async throws {
        let icon = NSImage(size: CGSize(width: 48, height: 48))
        var waiting: [CheckedContinuation<Void, Never>] = []
        let ready = MainActorFixture(false)
        let fixture = try makeCatalog(names: ["Test App"], readIcon: { _ in
            if !ready.value { await withCheckedContinuation { waiting.append($0) } }
            return icon
        })
        defer {
            ready.value = true
            waiting.forEach { $0.resume() }
            fixture.cleanUp()
        }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Test App", in: view)
        let row = try XCTUnwrap(button("Test App", in: view))
        let image = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertTrue(row.subviews.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "Test App" })
        XCTAssertNil(image.image)
        ready.value = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
        let deadline = ContinuousClock.now + .seconds(1)
        while image.image == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(image.image)
    }

    func testListIconUsesArtworkRenderedAtPinnedSize() async throws {
        let source = SizeSensitiveIcon(size: CGSize(width: 64, height: 64))
        let fixture = try makeCatalog(names: ["Test App"], readIcon: { _ in source })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        panel.contentView = view
        try await waitForButton("Test App", in: view)
        let row = try XCTUnwrap(button("Test App", in: view))
        let icon = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
        let deadline = ContinuousClock.now + .seconds(1)
        while icon.image == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(icon.frame.size, CGSize(width: 24, height: 24))
        XCTAssertEqual(try XCTUnwrap(icon.image).size, icon.frame.size)
        XCTAssertFalse(icon.image === source)
        for scale in [1, 2] {
            panel.simulatedBackingScale = CGFloat(scale)
            icon.viewDidChangeBackingProperties()
            let bitmap = try XCTUnwrap(icon.image?.representations.first as? NSBitmapImageRep)
            XCTAssertEqual(bitmap.pixelsWide, 38 * scale)
            XCTAssertEqual(bitmap.size, icon.frame.size)
            let center = try XCTUnwrap(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2))
            XCTAssertGreaterThan(center.greenComponent, center.redComponent)
        }
    }

    func testListIconKeepsItsRetinaBitmapAcrossDetachmentAndReattachment() async throws {
        let source = SizeSensitiveIcon(size: CGSize(width: 64, height: 64))
        let fixture = try makeCatalog(names: ["Test App"], readIcon: { _ in source })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.simulatedBackingScale = 2
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        view.appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        panel.contentView = view
        try await waitForButton("Test App", in: view)
        let row = try XCTUnwrap(button("Test App", in: view))
        let icon = try XCTUnwrap(row.subviews.compactMap { $0 as? NSImageView }.first)
        let deadline = ContinuousClock.now + .seconds(1)
        while icon.image == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }

        let retina = try XCTUnwrap(icon.image)
        XCTAssertEqual(retina.representations.first?.pixelsWide, 76)

        panel.contentView = NSView(frame: frame)
        XCTAssertNil(icon.attachedWindow)
        icon.viewDidChangeBackingProperties()
        icon.viewDidChangeEffectiveAppearance()
        XCTAssertTrue(icon.image === retina)

        panel.contentView = view
        XCTAssertTrue(icon.attachedWindow === panel)
        XCTAssertTrue(icon.image === retina)

        panel.simulatedBackingScale = 1
        icon.viewDidChangeBackingProperties()
        let standard = try XCTUnwrap(icon.image)
        XCTAssertFalse(standard === retina)
        XCTAssertEqual(standard.representations.first?.pixelsWide, 38)

        view.appearance = try XCTUnwrap(NSAppearance(named: .aqua))
        icon.viewDidChangeEffectiveAppearance()
        XCTAssertFalse(icon.image === standard)
        XCTAssertEqual(icon.image?.representations.first?.pixelsWide, 38)
    }

    func testPinnedExpansionRelayoutsAllImmediatelyAndFadesOnlyRevealedTiles() async throws {
        let names = (0..<20).map { "Test App " + String(("00" + String($0)).suffix(2)) }
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().prefix(16).forEach(fixture.store.pinboard.pin)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        var reduced = false
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { reduced }) {}
        panel.contentView = view
        try await waitForButton("Test App 00", in: view)
        let first = try XCTUnwrap(fixture.store.installedApplications().first { $0.name == "Test App 00" })
        let all = try XCTUnwrap(catalogButton(first.id, in: view)?.parentView)
        let initial = all.frame.minY

        try XCTUnwrap(button("Show all", in: view)).performClick(nil)
        XCTAssertEqual(all.frame.minY - initial, 84)
        XCTAssertNil(all.layer?.animation(forKey: "apps-catalog-move"))
        let revealed = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
            $0.title == "Test App 12" && $0.identifier?.rawValue.hasPrefix("pin-") == true
        })
        let fade = try XCTUnwrap(revealed.layer?.animation(forKey: "apps-pin-fade"))
        XCTAssertEqual(fade.duration, 0.35, accuracy: 0.001)

        reduced = true
        try XCTUnwrap(button("Show less", in: view)).performClick(nil)
        XCTAssertEqual(all.frame.minY, initial)
        XCTAssertNil(all.layer?.animation(forKey: "apps-catalog-move"))
        XCTAssertNil(revealed.parentView?.parentView)
        XCTAssertFalse(panel.isVisible)
    }

    func testPinAndUnpinFadeOnlyTheChangedTile() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { false }) {}
        panel.contentView = view
        try await waitForButton("Calculator", in: view)
        let row = try XCTUnwrap(button("Calculator", in: view))
        let contextEvent = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                           timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                                                           eventNumber: 1, clickCount: 1, pressure: 1))
        func choose(_ title: String, from button: NSButton) throws {
            let item = try XCTUnwrap(button.menu(for: contextEvent)?.items.first { $0.title == title })
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
        }
        try choose("Pin", from: row)
        let tile = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
            $0.title == "Calculator" && $0.identifier?.rawValue.hasPrefix("pin-") == true
        })
        let pin = try XCTUnwrap(tile.layer?.animation(forKey: "apps-pin-fade"))
        XCTAssertEqual(pin.duration, 0.35, accuracy: 0.001)
        XCTAssertNil(tile.parentView?.layer?.animation(forKey: "apps-catalog-fade"))
        try choose("Unpin", from: tile)
        XCTAssertTrue(fixture.store.pinboard.pins.isEmpty)
        XCTAssertFalse(tile.isEnabled)
        let unpin = try XCTUnwrap(tile.layer?.animation(forKey: "apps-pin-fade"))
        XCTAssertEqual(unpin.duration, 0.13, accuracy: 0.001)
        XCTAssertFalse(panel.isVisible)
    }

    func testCatalogRowsRemainVisibleAfterLayoutRebuild() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let window = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        window.contentView = view
        try await waitForButton("Café Viewer", in: view)
        let original = try XCTUnwrap(button("Café Viewer", in: view))
        window.setContentSize(CGSize(width: 600, height: 676))
        view.layoutSubtreeIfNeeded()

        let replacement = try XCTUnwrap(button("Café Viewer", in: view))
        XCTAssertFalse(original === replacement)
        XCTAssertGreaterThan(replacement.frame.width, 0)
        XCTAssertFalse(window.isVisible)
    }

    func testPreparedAppsMenuUsesModeChangedBeforeFirstPresentation() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        fixture.store.preferences.catalogMode = .list
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        try await waitForButton("Calculator", in: view)
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "List")

        fixture.store.preferences.catalogMode = .grid
        view.prepareForPresentation(size: frame.size)
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "Grid")
    }

    func testNativeViewModeAppliesSynchronouslyAndReusesCatalogRows() async throws {
        var launched: [URL] = []
        let fixture = try makeCatalog(openApplication: { url, _ in launched.append(url) })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("Café Viewer", in: view)
        let originalRow = try XCTUnwrap(button("Café Viewer", in: view))
        let host = try XCTUnwrap(originalRow.parentView)
        let list = try modePopup(in: view)
        XCTAssertFalse(list.pullsDown)
        XCTAssertTrue(list.attachedWindow === panel)
        XCTAssertEqual(list.itemTitles, ["Category", "Grid", "List"])
        XCTAssertEqual(list.itemArray.filter { $0.state == .on }.map(\.title), ["List"])
        XCTAssertEqual(list.titleOfSelectedItem, "List")
        let before = view.catalogClipReconciliationCount
        try selectMode(.grid, in: list)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .grid)
        XCTAssertEqual(fixture.defaults.string(forKey: "deskmote.appsMenu.catalogMode"), "grid")
        XCTAssertEqual(view.catalogClipReconciliationCount - before, 1)
        let grid = try modePopup(in: view)
        XCTAssertEqual(grid.titleOfSelectedItem, "Grid")
        XCTAssertEqual(grid.itemArray.filter { $0.state == .on }.map(\.title), ["Grid"])
        let gridTile = try XCTUnwrap(button("Café Viewer", in: view))
        XCTAssertFalse(originalRow === gridTile)
        XCTAssertTrue(gridTile.parentView === host)

        let beforeSameMode = view.catalogClipReconciliationCount
        try selectMode(.grid, in: grid)
        XCTAssertTrue(try modePopup(in: view) === grid)
        XCTAssertTrue(button("Café Viewer", in: view) === gridTile)
        XCTAssertEqual(view.catalogClipReconciliationCount, beforeSameMode)
        let reopened = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store) {}
        XCTAssertEqual(try modePopup(in: reopened).titleOfSelectedItem, "Grid")
        try selectMode(.list, in: grid)
        XCTAssertTrue(originalRow === button("Café Viewer", in: view))

        fixture.store.pinboard.pin(try XCTUnwrap(fixture.store.installedApplications().first))
        let pins = fixture.store.pinboard.pins
        try selectMode(.grid, in: modePopup(in: view))
        XCTAssertTrue(descendants(of: view, as: NSButton.self).contains {
            $0.identifier?.rawValue.hasPrefix("pin-") == true
        })
        try selectMode(.category, in: modePopup(in: view))
        try XCTUnwrap(button("Other", in: view)).performClick(nil)
        XCTAssertNotNil(viewWithIdentifier("category-back", in: view))
        let beforeCategory = view.catalogClipReconciliationCount
        try selectMode(.category, in: modePopup(in: view))
        XCTAssertNil(viewWithIdentifier("category-back", in: view))
        XCTAssertNotNil(button("Other", in: view))
        XCTAssertEqual(fixture.store.preferences.catalogMode, .category)
        XCTAssertEqual(view.catalogClipReconciliationCount - beforeCategory, 1)
        XCTAssertEqual(fixture.store.pinboard.pins, pins)
        XCTAssertTrue(launched.isEmpty)
    }

    func testNativeViewModeRejectsRetiredActions() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("Calculator", in: view)
        let original = try modePopup(in: view)
        let old = try modeItem(.grid, in: original)
        let previousPreference = fixture.defaults.string(forKey: "deskmote.appsMenu.catalogMode")
        panel.setContentSize(CGSize(width: 600, height: 676))
        view.layoutSubtreeIfNeeded()
        let fresh = try modePopup(in: view)
        let list = try XCTUnwrap(button("Calculator", in: view))
        XCTAssertNil(original.attachedWindow)
        XCTAssertFalse(original === fresh)
        let beforeReplay = view.catalogClipReconciliationCount
        try replayMode(old)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        XCTAssertEqual(fixture.defaults.string(forKey: "deskmote.appsMenu.catalogMode"), previousPreference)
        XCTAssertTrue(button("Calculator", in: view) === list)
        XCTAssertEqual(view.catalogClipReconciliationCount, beforeReplay)
        try selectMode(.grid, in: fresh)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .grid)
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "Grid")
    }

    func testNativeViewModeRestoresSelectorOnWarmReopenAndFolderClose() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        fixture.store.preferences.catalogMode = .grid
        fixture.store.pinboard.pin(try XCTUnwrap(fixture.store.installedApplications().first))
        let folder = try XCTUnwrap(fixture.store.pinboard.createFolder(from: XCTUnwrap(fixture.store.pinboard.pins.first?.id)))
        _ = await fixture.store.loadCatalog()
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        let original = try modePopup(in: view)
        let header = try XCTUnwrap(original.parentView)
        let old = try modeItem(.list, in: original)
        view.stopMenuActions()
        panel.contentView = nil

        let beforeReopen = view.catalogClipReconciliationCount
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        let reopened = try modePopup(in: view)
        XCTAssertTrue(reopened.parentView === header)
        XCTAssertTrue(reopened.attachedWindow === panel)
        XCTAssertEqual(reopened.titleOfSelectedItem, "Grid")
        try replayMode(old)
        XCTAssertEqual(fixture.defaults.string(forKey: "deskmote.appsMenu.catalogMode"), "grid")
        XCTAssertEqual(view.catalogClipReconciliationCount, beforeReopen)

        let beforeFolder = try modeItem(.category, in: reopened)
        try XCTUnwrap(viewWithIdentifier("pin-\(folder)", in: view) as? NSButton).performClick(nil)
        XCTAssertNil(reopened.attachedWindow)
        XCTAssertNil(viewWithIdentifier("mode", in: view))
        let beforeFolderClose = view.catalogClipReconciliationCount
        try closeModeTestFolder(in: view, panel: panel)
        let restored = try modePopup(in: view)
        XCTAssertTrue(restored.parentView === header)
        XCTAssertEqual(restored.titleOfSelectedItem, "Grid")
        try replayMode(beforeFolder)
        XCTAssertEqual(fixture.defaults.string(forKey: "deskmote.appsMenu.catalogMode"), "grid")
        XCTAssertEqual(view.catalogClipReconciliationCount, beforeFolderClose)
        try selectMode(.list, in: restored)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        XCTAssertEqual(try modePopup(in: view).titleOfSelectedItem, "List")
    }

    private final class ModeTrackingMenu: NSMenu {
        var onCancel: (() -> Void)?

        override func cancelTracking() {
            onCancel?()
            super.cancelTracking()
        }
    }

    private func replaceModeMenuWithTrackingFixture(_ popup: NSPopUpButton) throws -> ModeTrackingMenu {
        let selectedIndex = popup.indexOfSelectedItem
        let tracking = ModeTrackingMenu()
        tracking.autoenablesItems = false
        tracking.items = try popup.itemArray.map { try XCTUnwrap($0.copy() as? NSMenuItem) }
        popup.menu = tracking
        popup.selectItem(at: selectedIndex)
        return tracking
    }

    func testNativeViewModeCancelsBeforeChangedSnapshotDetachesHeader() async throws {
        var now = ContinuousClock.now
        let fixture = try makeCatalog(names: ["Sample"], catalogNow: { now })
        defer { fixture.cleanUp() }
        let snapshot = await fixture.store.loadCatalog()
        let app = try XCTUnwrap(snapshot.all?.first)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: frame.size)
        panel.contentView = view
        let original = try modePopup(in: view)
        let tracking = try replaceModeMenuWithTrackingFixture(original)
        let old = try modeItem(.grid, in: original)
        var cancellations = 0
        tracking.onCancel = {
            cancellations += 1
            XCTAssertTrue(original.attachedWindow === panel, "Cancel tracking before detaching the native control")
            do { try self.replayMode(old) } catch { XCTFail("Retired item could not be replayed: \(error)") }
            XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        }
        defer { tracking.onCancel = nil }
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: tracking)
        let renamed = app.url.deletingLastPathComponent().appendingPathComponent("Moved Sample.app", isDirectory: true)
        try FileManager.default.moveItem(at: app.url, to: renamed)
        now += .seconds(6)
        view.presentedOpeningFinished()
        let deadline = ContinuousClock.now + .seconds(3)
        while original.attachedWindow != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(fixture.store.catalogSnapshot?.all?.first?.url, renamed)
        XCTAssertEqual(cancellations, 1)
        XCTAssertNil(original.attachedWindow)
        let fresh = try modePopup(in: view)
        XCTAssertEqual(fresh.titleOfSelectedItem, "List")
        try replayMode(old)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        try selectMode(.grid, in: fresh)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .grid)
    }

    func testNativeViewModeRetiresTrackingForSearchFolderAndCatalogRebuild() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let applications = fixture.store.installedApplications()
        fixture.store.pinboard.pin(try XCTUnwrap(applications.first { $0.name == "Café Viewer" }))
        let folder = try XCTUnwrap(fixture.store.pinboard.createFolder(from: XCTUnwrap(fixture.store.pinboard.pins.first?.id)))
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("Calculator", in: view)
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        view.focusSearch()
        let searchFocus = try XCTUnwrap(search.currentEditor())
        let original = try modePopup(in: view)
        let tracking = try replaceModeMenuWithTrackingFixture(original)
        let old = try modeItem(.grid, in: original)
        var cancellations = 0
        tracking.onCancel = {
            cancellations += 1
            do { try self.replayMode(old) } catch { XCTFail("Retired item could not be replayed: \(error)") }
            XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
            XCTAssertTrue(panel.firstResponder === searchFocus)
        }
        defer { tracking.onCancel = nil }
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: tracking)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        search.stringValue = "cafe"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        XCTAssertEqual(cancellations, 1)
        XCTAssertNil(original.attachedWindow)
        XCTAssertNil(viewWithIdentifier("mode", in: view))
        XCTAssertTrue(panel.firstResponder === searchFocus)
        search.stringValue = ""
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))

        let beforePin = try modePopup(in: view)
        let stale = try modeItem(.category, in: beforePin)
        let another = try XCTUnwrap(applications.first { $0.name == "Calculator" })
        let row = try XCTUnwrap(catalogButton(another.id, in: view))
        let pinItem = try runningMenuItem("Pin", on: row)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(pinItem.action), to: pinItem.target, from: pinItem))
        let deadline = ContinuousClock.now + .seconds(1)
        while !fixture.store.pinboard.pins.contains(where: { $0.applicationIDs == [another.id] }),
              ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(fixture.store.pinboard.pins.contains { $0.applicationIDs == [another.id] })
        XCTAssertNil(beforePin.attachedWindow)

        let beforeFolder = try modePopup(in: view)
        try XCTUnwrap(viewWithIdentifier("pin-\(folder)", in: view) as? NSButton).performClick(nil)
        XCTAssertNotNil(viewWithIdentifier("folder-title", in: view))
        XCTAssertNil(beforeFolder.attachedWindow)
        try closeModeTestFolder(in: view, panel: panel)
        try replayMode(stale)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        let fresh = try modePopup(in: view)
        let freshMenu = try XCTUnwrap(fresh.menu)
        let beforeCancel = view.catalogClipReconciliationCount
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: freshMenu)
        NotificationCenter.default.post(name: NSMenu.didEndTrackingNotification, object: freshMenu)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .list)
        XCTAssertEqual(view.catalogClipReconciliationCount, beforeCancel)
        try selectMode(.grid, in: fresh)
        XCTAssertEqual(fixture.store.preferences.catalogMode, .grid)
    }

    private func closeModeTestFolder(in view: AppsMenuView, panel: NSPanel) throws {
        let surface = try XCTUnwrap(view.contentView)
        let point = CGPoint(x: 16, y: surface.bounds.midY)
        let hit = try XCTUnwrap(surface.hitTest(surface.convert(point, to: surface.parentView)))
        XCTAssertTrue(hit.parentView === surface, "Outside click hit \(hit)")
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown, location: surface.convert(point, to: nil),
            modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            eventNumber: 0, clickCount: 1, pressure: 1))
        hit.mouseDown(with: event)
        XCTAssertNil(viewWithIdentifier("folder-title", in: view))
    }

    private func modePopup(in view: NSView) throws -> NSPopUpButton {
        try XCTUnwrap(viewWithIdentifier("mode", in: view) as? NSPopUpButton, "All must mount a native pop-up button")
    }

    private func modeItem(_ mode: AppsMenuCatalogMode, in popup: NSPopUpButton) throws -> NSMenuItem {
        try XCTUnwrap(popup.itemArray.first { $0.representedObject as? String == mode.rawValue })
    }

    private func selectMode(_ mode: AppsMenuCatalogMode, in popup: NSPopUpButton) throws {
        let menu = try XCTUnwrap(popup.menu)
        let index = popup.index(of: try modeItem(mode, in: popup))
        XCTAssertGreaterThanOrEqual(index, 0)
        menu.performActionForItem(at: index)
    }

    private func replayMode(_ item: NSMenuItem) throws {
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(item.action), to: item.target, from: item))
    }

    private func viewWithIdentifier(_ identifier: String, in view: NSView) -> NSView? {
        if view.identifier?.rawValue == identifier { return view }
        return view.subviews.lazy.compactMap { self.viewWithIdentifier(identifier, in: $0) }.first
    }

    func testModeSwitchReconcilesVisibleCatalogOnlyOnce() async throws {
        let fixture = try makeCatalog(names: (0..<90).map { "Catalog App \($0)" })
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store) {}
        panel.contentView = view
        try await waitForButton("Catalog App 0", in: view)
        let listButton = try modePopup(in: view)
        let scroll = try XCTUnwrap(listButton.enclosingScrollView)
        let clip = scroll.contentView
        clip.scroll(to: CGPoint(x: 0, y: 550))
        scroll.reflectScrolledClipView(clip)

        let transitions: [(String, AppsMenuCatalogMode)] = [("List", .category), ("Category", .grid), ("Grid", .list)]
        for (from, to) in transitions {
            let before = view.catalogClipReconciliationCount
            try selectMode(to, in: modePopup(in: view))
            XCTAssertEqual(fixture.store.preferences.catalogMode, to)
            let current = try modePopup(in: view)
            XCTAssertEqual(current.titleOfSelectedItem, to.rawValue.capitalized)
            XCTAssertTrue(current.convert(current.bounds, to: scroll.documentView).intersects(scroll.documentVisibleRect))
            XCTAssertEqual(view.catalogClipReconciliationCount - before, 1, "\(from) → \(to)")
        }
    }

    private final class SearchEditor: NSTextView {
        var composing = false
        override func hasMarkedText() -> Bool { composing }
    }

    private func withSearch(names: [String] = ["Another", "Sample A", "Sample B", "Sample C"],
                            verify: (AppsMenuView, NSSearchField, SearchEditor, () -> [String]) throws -> Void) async throws {
        var events: [String] = []
        let fixture = try makeCatalog(names: names, openApplication: { url, intent in
            XCTAssertEqual(intent, .foreground)
            events.append(url.lastPathComponent)
        })
        defer { fixture.cleanUp() }
        _ = await fixture.store.loadCatalog()
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) { events.append("dismiss") }
        view.prepareForPresentation(size: frame.size)
        defer { view.stopMenuActions() }
        let field = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        let editor = SearchEditor(frame: field.bounds)
        XCTAssertNil(view.attachedWindow)
        XCTAssertNil(editor.attachedWindow)
        try verify(view, field, editor, { events })
    }

    private func command(_ selector: Selector, in field: NSSearchField, editor: NSTextView) -> Bool {
        field.delegate?.control?(field, textView: editor, doCommandBy: selector) ?? false
    }

    func testNativeSearchFieldEditorRoutesReturnToExactlyOneLaunch() async throws {
        try await withSearch { view, field, _, events in
            let panel = NSPanel(contentRect: view.bounds, styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            defer {
                panel.contentView = nil
                panel.close()
            }
            panel.contentView = view
            XCTAssertTrue(panel.makeFirstResponder(field))
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
            XCTAssertTrue(editor.isFieldEditor)
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
            editor.insertText("sample", replacementRange: editor.selectedRange())
            XCTAssertEqual(editor.string, "sample")
            XCTAssertTrue(events().isEmpty)
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            XCTAssertEqual(events(), ["dismiss", "Sample A.app"])
            XCTAssertFalse(view.acceptsMenuActions)
            XCTAssertFalse(panel.isVisible)
            XCTAssertFalse(panel.isKeyWindow)
        }
    }

    func testReturnOpensFirstFilteredAppOnceAfterDismissing() async throws {
        try await withSearch { view, field, editor, events in
            try editSearch("sample", in: view)
            editor.string = field.stringValue
            XCTAssertEqual(view.searchResults.map(\.name), ["Sample A", "Sample B", "Sample C"])
            XCTAssertTrue(events().isEmpty)
            XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertEqual(events(), ["dismiss", "Sample A.app"])
            XCTAssertFalse(view.acceptsMenuActions)
            _ = command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor)
            XCTAssertEqual(events(), ["dismiss", "Sample A.app"])
        }
    }

    func testReturnUsesLiveEditorTextBeforeTheFieldChangeArrives() async throws {
        try await withSearch { view, field, editor, events in
            try editSearch("sample", in: view)
            editor.string = " another "
            XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertEqual(events(), ["dismiss", "Another.app"])
        }
    }

    func testSearchDoesNotInterceptOtherEditorCommands() async throws {
        try await withSearch { view, field, editor, events in
            try editSearch("sample", in: view)
            editor.string = "another"
            let selectors = [#selector(NSResponder.moveDown(_:)), #selector(NSResponder.moveUp(_:)),
                             #selector(NSResponder.moveLeft(_:)), #selector(NSResponder.moveRight(_:)),
                             #selector(NSResponder.insertTab(_:)), #selector(NSResponder.cancelOperation(_:)),
                             #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:))]
            for selector in selectors {
                XCTAssertFalse(command(selector, in: field, editor: editor))
            }
            XCTAssertEqual(view.searchResults.first?.name, "Sample A")
            XCTAssertTrue(events().isEmpty)
            XCTAssertTrue(view.acceptsMenuActions)
        }
    }

    func testReturnLeavesMarkedTextToAppKitUntilCompositionEnds() async throws {
        try await withSearch(names: ["Café", "Café Viewer"]) { view, field, editor, events in
            try editSearch("cafe\u{301}", in: view)
            editor.string = field.stringValue
            editor.composing = true
            XCTAssertFalse(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertFalse(command(#selector(NSResponder.moveDown(_:)), in: field, editor: editor))
            editor.composing = false
            XCTAssertTrue(view.acceptsMenuActions)
            XCTAssertTrue(events().isEmpty)
            XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertEqual(events(), ["dismiss", "Café.app"])
        }
    }

    func testReturnWithNoResultsNeverOpensThePreviousMatch() async throws {
        try await withSearch { view, field, editor, events in
            try editSearch("another", in: view)
            editor.string = "missing"
            XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertTrue(view.searchResults.isEmpty)
            XCTAssertTrue(view.acceptsMenuActions)
            editor.string = "  "
            XCTAssertFalse(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertTrue(events().isEmpty)
        }
    }

    func testReturnOpensFirstMatchEvenWhenItHasScrolledOutOfTheViewport() async throws {
        let names = (0..<32).map { "Viewer " + String(("0" + String($0)).suffix(2)) }
        try await withSearch(names: names) { view, field, editor, events in
            try editSearch("viewer", in: view)
            editor.string = field.stringValue
            let first = try XCTUnwrap(button("Viewer 00", in: view))
            let scroll = try XCTUnwrap(first.enclosingScrollView)
            scroll.contentView.scroll(to: CGPoint(x: 0, y: 680))
            scroll.reflectScrolledClipView(scroll.contentView)
            XCTAssertNil(button("Viewer 00", in: view))
            XCTAssertNotNil(button("Viewer 24", in: view))
            let position = scroll.contentView.bounds.origin
            XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor))
            XCTAssertEqual(scroll.contentView.bounds.origin, position)
            XCTAssertEqual(events(), ["dismiss", "Viewer 00.app"])
        }
    }

    func testReturnRejectsAnObsoleteSearchResultAfterCatalogRefresh() async throws {
        try await verifyStaleSearch(removingFirst: true)
    }

    func testReturnRejectsAStillInstalledResultThatIsNoLongerFirst() async throws {
        try await verifyStaleSearch(removingFirst: false)
    }

    private func verifyStaleSearch(removingFirst: Bool) async throws {
        var now = ContinuousClock.now
        var opened: [URL] = []
        let fixture = try makeCatalog(names: ["Bear", "Before", "Beyond"], catalogNow: { now },
                                      openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let initial = await fixture.store.loadCatalog()
        let earlier = try XCTUnwrap(initial.all?.first)
        let hidden = earlier.url.appendingPathExtension("disabled")
        try FileManager.default.moveItem(at: earlier.url, to: hidden)
        now += .seconds(6)
        _ = await fixture.store.loadCatalog()
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) { XCTFail("Dismissed stale results") }
        view.prepareForPresentation(size: frame.size)
        defer { view.stopMenuActions() }
        try editSearch("be", in: view)
        let first = try XCTUnwrap(view.searchResults.first)
        XCTAssertEqual(first.name, "Before")
        let field = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        let editor = SearchEditor(frame: field.bounds)
        editor.string = field.stringValue
        if removingFirst {
            try FileManager.default.moveItem(at: first.url, to: first.url.appendingPathExtension("disabled"))
        } else {
            try FileManager.default.moveItem(at: hidden, to: earlier.url)
        }
        now += .seconds(6)
        let current = await fixture.store.loadCatalog()
        XCTAssertEqual(current.all?.map(\.name), removingFirst ? ["Beyond"] : ["Bear", "Before", "Beyond"])
        XCTAssertEqual(current.all?.contains(first), !removingFirst)
        XCTAssertEqual(view.searchResults.first, first)
        _ = command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor)
        XCTAssertTrue(view.acceptsMenuActions)
        XCTAssertTrue(opened.isEmpty)
    }

    func testReturnCannotBypassTheDisabledSearchRow() async throws {
        try await withSearch { view, field, editor, events in
            try editSearch("sample", in: view)
            editor.string = field.stringValue
            let row = try XCTUnwrap(button("Sample A", in: view))
            row.isEnabled = false
            _ = command(#selector(NSResponder.insertNewline(_:)), in: field, editor: editor)
            XCTAssertTrue(events().isEmpty)
            XCTAssertTrue(view.acceptsMenuActions)
            row.isEnabled = true
            row.performClick(nil)
            XCTAssertEqual(events(), ["dismiss", "Sample A.app"])
        }
    }

    func testSearchUsesApplicationRowsAndReclaimsFooterSpace() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        XCTAssertFalse(search.drawsBackground)
        try await waitForButton("Café Viewer", in: view)
        let regularRow = try XCTUnwrap(button("Café Viewer", in: view))
        let regularScroll = try XCTUnwrap(regularRow.enclosingScrollView)
        XCTAssertEqual(regularScroll.frame.maxY, 611)

        search.stringValue = "cafe"
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))

        let searchRow = try XCTUnwrap(button("Café Viewer", in: view))
        XCTAssertEqual(searchRow.frame.width, regularRow.frame.width)
        XCTAssertEqual(searchRow.frame.height, regularRow.frame.height)
        XCTAssertEqual(searchRow.enclosingScrollView?.frame.maxY, 676)
        XCTAssertNil(button("Calculator", in: view))
        XCTAssertEqual(view.frame.size, CGSize(width: 642, height: 676))

        search.stringValue = ""
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        let restoredRow = try XCTUnwrap(button("Calculator", in: view))
        XCTAssertEqual(restoredRow.enclosingScrollView?.frame.maxY, 611)
    }

    func testEquivalentSearchResetsScrollWithoutReplacingRows() async throws {
        let fixture = try makeCatalog(names: (0..<32).map { "Sample App " + String(("00" + String($0)).suffix(2)) })
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Sample App 00", in: view)
        try editSearch("sample", in: view)
        let first = try XCTUnwrap(button("Sample App 00", in: view))
        let scroll = try XCTUnwrap(first.enclosingScrollView)
        scroll.contentView.scroll(to: CGPoint(x: 0, y: 160))
        scroll.reflectScrolledClipView(scroll.contentView)
        XCTAssertGreaterThan(scroll.contentView.bounds.minY, 0)
        try editSearch("SAMPLE", in: view)
        XCTAssertEqual(scroll.contentView.bounds.origin, .zero)
        XCTAssertTrue(button("Sample App 00", in: view) === first)
        let title = try XCTUnwrap(first.subviews.compactMap { $0 as? NSTextField }.first)
        let oldTitleWidth = title.frame.width
        view.setFrameSize(NSSize(width: 520, height: 676))
        view.layoutSubtreeIfNeeded()
        XCTAssertTrue(button("Sample App 00", in: view) === first)
        XCTAssertLessThan(title.frame.width, oldTitleWidth)
    }

    func testOpenFolderRebindsMovedApplicationAndDropsRemovedTile() async throws {
        var now = ContinuousClock.now
        var opened: [URL] = []
        let fixture = try makeCatalog(names: ["Moved", "Removed"], catalogNow: { now },
                                      openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let catalog = await fixture.store.loadCatalog()
        let moved = try XCTUnwrap(catalog.installed.first { $0.name == "Moved" })
        let removed = try XCTUnwrap(catalog.installed.first { $0.name == "Removed" })
        fixture.store.pinboard.pin(moved)
        fixture.store.pinboard.pin(removed)
        let folder = fixture.store.pinboard.pins[0].id
        fixture.store.pinboard.groupPin(fixture.store.pinboard.pins[1].id, into: folder)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: frame.size)
        let pin = try XCTUnwrap(viewWithIdentifier("pin-\(folder)", in: view) as? NSButton)
        pin.performClick(nil)
        func tile(_ app: AppsMenuApplication) -> NSButton? {
            viewWithIdentifier("folder-app-\(app.id)", in: view) as? NSButton
        }
        let oldMoved = try XCTUnwrap(tile(moved))
        let oldRemoved = try XCTUnwrap(tile(removed))
        let destination = moved.url.deletingLastPathComponent().appendingPathComponent("New.app", isDirectory: true)
        try FileManager.default.moveItem(at: moved.url, to: destination)
        try FileManager.default.moveItem(at: removed.url, to: removed.url.appendingPathExtension("disabled"))
        now += .seconds(6)
        view.presentedOpeningFinished()
        let deadline = ContinuousClock.now + .seconds(3)
        while viewWithIdentifier("pin-\(folder)", in: view) === pin, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(fixture.store.catalogSnapshot?.installed.map(\.url), [destination])
        XCTAssertNil(tile(removed))
        oldRemoved.performClick(nil)
        oldMoved.performClick(nil)
        XCTAssertTrue(opened.isEmpty)
        try XCTUnwrap(tile(moved)).performClick(nil)
        XCTAssertEqual(opened, [destination])
    }

    func testFolderTileCannotLaunchAfterSharedStoreLosesItsOnlyApplication() async throws {
        var now = ContinuousClock.now
        var opened: [URL] = []
        let fixture = try makeCatalog(names: ["Removed"], catalogNow: { now },
                                      openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let catalog = await fixture.store.loadCatalog()
        let removed = try XCTUnwrap(catalog.installed.first)
        fixture.store.pinboard.pin(removed)
        let folder = try XCTUnwrap(fixture.store.pinboard.createFolder(from: fixture.store.pinboard.pins[0].id))
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
                                frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.prepareForPresentation(size: frame.size)
        try XCTUnwrap(viewWithIdentifier("pin-\(folder)", in: view) as? NSButton).performClick(nil)
        let old = try XCTUnwrap(viewWithIdentifier("folder-app-\(removed.id)", in: view) as? NSButton)
        try FileManager.default.moveItem(at: removed.url, to: removed.url.appendingPathExtension("disabled"))
        now += .seconds(6)
        let refreshed = await fixture.store.loadCatalog()
        XCTAssertTrue(refreshed.installed.isEmpty)
        old.performClick(nil)
        XCTAssertTrue(opened.isEmpty)
        view.presentedOpeningFinished()
        let deadline = ContinuousClock.now + .seconds(3)
        while viewWithIdentifier("folder-title", in: view) != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertNil(viewWithIdentifier("folder-title", in: view))
        XCTAssertEqual(fixture.store.pinboard.pins.first?.id, folder)
    }

    func testSearchCannotLaunchARemovedApplicationAfterSharedRefresh() async throws {
        var now = ContinuousClock.now
        var opened: [URL] = []
        var dismissed = false
        let fixture = try makeCatalog(names: ["Old"], catalogNow: { now },
                                      openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let catalog = await fixture.store.loadCatalog()
        let old = try XCTUnwrap(catalog.all?.first)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: frame, store: fixture.store, reduceMotion: { true }) { dismissed = true }
        view.prepareForPresentation(size: frame.size)
        try editSearch("old", in: view)
        let target = try XCTUnwrap(button("Old", in: view))
        try FileManager.default.moveItem(at: old.url, to: old.url.appendingPathExtension("disabled"))
        now += .seconds(6)
        let refreshed = await fixture.store.loadCatalog()
        XCTAssertEqual(refreshed.all, [])
        target.performClick(nil)
        XCTAssertTrue(opened.isEmpty)
        XCTAssertFalse(dismissed)
    }

    func testSearchRefreshRebindsSameIdentityWithNewURL() async throws {
        var now = ContinuousClock.now
        var opened: [URL] = []
        let fixture = try makeCatalog(names: ["Sample"], catalogNow: { now },
                                      openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let size = NSSize(width: 642, height: 676)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(origin: .zero, size: size), store: fixture.store) {}
        try await waitForButton("Sample", in: view)
        view.prepareForPresentation(size: size)
        try editSearch("sample", in: view)
        let row = try XCTUnwrap(button("Sample", in: view))
        let old = try XCTUnwrap(view.searchResults.first)
        let newURL = old.url.deletingLastPathComponent().appendingPathComponent("Moved Sample.app", isDirectory: true)
        try FileManager.default.moveItem(at: old.url, to: newURL)
        now += .seconds(6)
        view.presentedOpeningFinished()
        let deadline = ContinuousClock.now + .seconds(3)
        while view.searchResults.first?.url != newURL, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(view.searchResults.first?.url, newURL)
        XCTAssertEqual(view.searchResults.first?.id, old.id)
        row.performClick(nil)
        XCTAssertTrue(opened.isEmpty)
        try XCTUnwrap(button("Sample", in: view)).performClick(nil)
        XCTAssertEqual(opened, [newURL])
    }

    func testSearchRejectsRetainedObsoleteRow() async throws {
        var opened: [URL] = []
        let fixture = try makeCatalog(openApplication: { url, _ in opened.append(url) })
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Café Viewer", in: view)
        try editSearch("cafe", in: view)
        let removed = try XCTUnwrap(button("Café Viewer", in: view))
        try editSearch("calculator", in: view)
        removed.performClick(nil)
        XCTAssertTrue(opened.isEmpty)
        let current = try XCTUnwrap(button("Calculator", in: view))
        let app = try XCTUnwrap(view.searchResults.first)
        current.performClick(nil)
        XCTAssertEqual(opened, [app.url])
        try editSearch("", in: view)
        current.performClick(nil)
        XCTAssertEqual(opened, [app.url])
    }

    func testSearchRejectsRetainedObsoleteContextMenu() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("Café Viewer", in: view)
        try editSearch("cafe", in: view)
        let event = try XCTUnwrap(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
                                                    timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1,
                                                    clickCount: 1, pressure: 1))
        let row = try XCTUnwrap(button("Café Viewer", in: view))
        let menu = try XCTUnwrap(row.menu(for: event))
        let stalePin = try XCTUnwrap(menu.items.first { $0.title == "Pin" })
        try editSearch("calculator", in: view)
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(stalePin.action), to: stalePin.target, from: stalePin))
        XCTAssertTrue(fixture.store.pinboard.pins.isEmpty)
        let current = try XCTUnwrap(button("Calculator", in: view))
        let currentMenu = try XCTUnwrap(current.menu(for: event))
        let currentPin = try XCTUnwrap(currentMenu.items.first { $0.title == "Pin" })
        XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(currentPin.action), to: currentPin.target, from: currentPin))
        XCTAssertEqual(fixture.store.pinboard.pins.flatMap(\.applicationIDs), view.searchResults.map(\.id))
    }

    private func editSearch(_ value: String, in view: AppsMenuView) throws {
        let field = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        field.stringValue = value
        view.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    func testSearchSeparatesPlaceholderAndEditorFromNativeButtons() throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let window = NSPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        window.contentView = view
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        let cell = try XCTUnwrap(search.cell as? NSSearchFieldCell)
        XCTAssertFalse(search.drawsBackground)
        XCTAssertFalse(search.isBezeled)
        XCTAssertTrue(search.isEditable)
        let glyph = cell.searchButtonRect(forBounds: search.bounds)
        XCTAssertGreaterThan(glyph.width, 0)
        XCTAssertGreaterThanOrEqual(cell.searchTextRect(forBounds: search.bounds).minX, glyph.maxX + 5)
        search.stringValue = "Cafe"
        let clear = cell.cancelButtonRect(forBounds: search.bounds)
        XCTAssertGreaterThan(clear.width, 0)
        let text = cell.searchTextRect(forBounds: search.bounds)
        XCTAssertGreaterThanOrEqual(text.minX, glyph.maxX + 5)
        XCTAssertLessThanOrEqual(text.maxX, clear.minX - 5)
        XCTAssertTrue(window.makeFirstResponder(search))
        let editor = try XCTUnwrap(search.currentEditor() as? NSTextView)
        let editorOrigin = editor.convert(editor.textContainerOrigin, to: search)
        XCTAssertGreaterThanOrEqual(editorOrigin.x, glyph.maxX + 5)
        XCTAssertFalse(window.isVisible)
    }

    func testSearchPlaceholderIsVerticallyCenteredBesideTheLoupe() throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        view.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = view
        let search = try XCTUnwrap(descendants(of: view, as: NSSearchField.self).first)
        XCTAssertTrue(panel.makeFirstResponder(search))
        let scale: CGFloat = 2
        let bitmap = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(search.bounds.width * scale),
                                                   pixelsHigh: Int(search.bounds.height * scale), bitsPerSample: 8,
                                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bitmap.size = search.bounds.size
        search.effectiveAppearance.performAsCurrentDrawingAppearance { search.cacheDisplay(in: search.bounds, to: bitmap) }
        func centerY(_ columns: Range<Int>) throws -> CGFloat {
            let rows = (0..<bitmap.pixelsHigh).filter { y in
                columns.contains { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.alphaComponent > 0.4 && color.redComponent > 0.43
                }
            }
            return CGFloat(try XCTUnwrap(rows.first) + XCTUnwrap(rows.last) + 1) / (2 * scale)
        }
        XCTAssertEqual(try centerY(4..<56), try centerY(74..<220), accuracy: 0.75)
    }

    func testAlphabeticalHeadingOpensIndexAndJumpsToAnAvailableLetter() async throws {
        let names = (0..<30).map { "Apple \($0)" } + ["Zebra Browser"]
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("Apple 0", in: view)
        try XCTUnwrap(button("A", in: view)).performClick(nil)
        XCTAssertNotNil(button("Back", in: view))
        XCTAssertEqual(button("B", in: view)?.isEnabled, false)
        try XCTUnwrap(button("Z", in: view)).performClick(nil)
        XCTAssertNil(button("Back", in: view))
        let last = try XCTUnwrap(button("Zebra Browser", in: view))
        let scroll = try XCTUnwrap(last.enclosingScrollView)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
        XCTAssertTrue(last.convert(last.bounds, to: scroll.documentView).intersects(scroll.documentVisibleRect))
    }

    func testAlphabetBackCentersItsChevronAndCaptionWithinTheHoverBounds() async throws {
        let fixture = try makeCatalog(names: ["Apple"])
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = view
        try await waitForButton("Apple", in: view)
        try XCTUnwrap(button("A", in: view)).performClick(nil)
        let back = try XCTUnwrap(button("Back", in: view))

        for scale in [1, 2] {
            let width = Int(back.bounds.width) * scale
            let height = Int(back.bounds.height) * scale
            let bitmap = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = back.bounds.size
            back.layoutSubtreeIfNeeded()
            back.effectiveAppearance.performAsCurrentDrawingAppearance { back.cacheDisplay(in: back.bounds, to: bitmap) }
            let ink = (0..<width).filter { x in
                (0..<height).contains { y in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.alphaComponent > 0.4 && color.redComponent > 0.55
                }
            }
            let leftInset = try XCTUnwrap(ink.first)
            let rightInset = width - 1 - (try XCTUnwrap(ink.last))
            XCTAssertGreaterThanOrEqual(leftInset, 8 * scale)
            XCTAssertEqual(leftInset, rightInset, accuracy: 3 * scale)
            let gap = try XCTUnwrap(zip(ink, ink.dropFirst()).map { $1 - $0 - 1 }.max())
            XCTAssertGreaterThanOrEqual(gap, 7 * scale)
            XCTAssertLessThanOrEqual(gap, 14 * scale)
        }
    }

    func testCategoryBackCentersTheChevronAboveTheHoverGlass() async throws {
        let fixture = try makeCatalog(names: (1...22).map { "App \($0)" })
        defer { fixture.cleanUp() }
        fixture.store.preferences.catalogMode = .category
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        view.appearance = NSAppearance(named: .darkAqua)
        panel.contentView = view
        try await waitForButton("Other", in: view)
        let mode = try modePopup(in: view)
        let scroll = try XCTUnwrap(mode.enclosingScrollView)
        let document = try XCTUnwrap(scroll.documentView)
        let modeAnchor = mode.convert(.zero, to: document).y - 20
        XCTAssertGreaterThan(modeAnchor, 0)
        try XCTUnwrap(button("Other", in: view)).performClick(nil)
        XCTAssertEqual(scroll.contentView.bounds.minY, modeAnchor, accuracy: 0.5)
        let back = try XCTUnwrap(descendants(of: view, as: NSButton.self).first {
            $0.identifier?.rawValue == "category-back"
        })
        let arrow = try XCTUnwrap(back.subviews.compactMap { $0 as? NSImageView }.first)
        let label = try XCTUnwrap(back.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(back.accessibilityLabel(), "Back")
        XCTAssertEqual(back.bounds.height, 26)
        XCTAssertEqual(arrow.frame.midY, back.bounds.midY)
        let caption = label.alignmentRect(forFrame: label.frame)
        XCTAssertEqual(caption.minX - arrow.frame.maxX, 8)
        XCTAssertEqual((arrow.frame.minX + caption.maxX) / 2, back.bounds.midX)

        panel.pointer = back.convert(CGPoint(x: back.bounds.midX, y: back.bounds.midY), to: nil)
        let event = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: panel.pointer, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 1, userData: nil))
        back.mouseEntered(with: event)
        let glass = try XCTUnwrap(hoverGlass(in: back))
        let hover = try XCTUnwrap(glass.parentView)
        XCTAssertEqual(glass.frame, back.bounds)
        let hoverDepth = try XCTUnwrap(back.subviews.firstIndex { $0 === hover })
        XCTAssertLessThan(hoverDepth, try XCTUnwrap(back.subviews.firstIndex { $0 === arrow }))
        XCTAssertLessThan(hoverDepth, try XCTUnwrap(back.subviews.firstIndex { $0 === label }))

        for scale in [1, 2] {
            let width = Int(arrow.bounds.width) * scale
            let height = Int(arrow.bounds.height) * scale
            let bitmap = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            bitmap.size = arrow.bounds.size
            arrow.effectiveAppearance.performAsCurrentDrawingAppearance { arrow.cacheDisplay(in: arrow.bounds, to: bitmap) }
            let inkRows = (0..<height).filter { y in
                (0..<width).contains { x in
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                    return color.alphaComponent > 0.4 && color.redComponent > 0.55
                }
            }
            let top = try XCTUnwrap(inkRows.first)
            let bottom = try XCTUnwrap(inkRows.last)
            XCTAssertEqual(CGFloat(top + bottom + 1) / 2, CGFloat(height) / 2, accuracy: 1)
        }
    }

    func testPinnedHeadingAndAllFollowVisiblePinRows() async throws {
        let names = (1...16).map { "Test App \($0)" }
        let fixture = try makeCatalog(names: names)
        defer { fixture.cleanUp() }
        let apps = fixture.store.installedApplications()
        XCTAssertEqual(apps.count, 16)
        let cases: [(pins: Int, expanded: Bool, allY: CGFloat, toggle: String?)] = [
            (0, false, 103, nil), (3, false, 187, nil),
            (16, false, 271, "Show all"), (16, true, 355, "Show less"),
        ]
        for entry in cases {
            apps.prefix(entry.pins).forEach(fixture.store.pinboard.pin)
            fixture.store.preferences.expanded = entry.expanded
            let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
            try await waitForButton("Test App 1", in: view)
            let labels = descendants(of: view, as: NSTextField.self)
            let pinned = try XCTUnwrap(labels.first { $0.stringValue == "Pinned" })
            let all = try XCTUnwrap(labels.first { $0.stringValue == "All" })
            XCTAssertEqual(pinned.frame.minY, 31)
            let scroller = try XCTUnwrap(all.enclosingScrollView)
            let allHeader = try XCTUnwrap(all.parentView)
            XCTAssertEqual(allHeader.convert(allHeader.bounds, to: scroller.documentView).minY, entry.allY)
            XCTAssertEqual(all.frame.minY, 2)
            let toggle = ["Show all", "Show less"].first { button($0, in: view) != nil }
            XCTAssertEqual(toggle, entry.toggle)
        }
    }

    func testPinnedTileUsesExpansionTooltipOnlyWhenItsTitleIsClipped() async throws {
        let fixture = try makeCatalog(names: ["TV"])
        defer { fixture.cleanUp() }
        fixture.store.installedApplications().forEach(fixture.store.pinboard.pin)
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: fixture.store) {}
        try await waitForButton("TV", in: view)
        let tile = try XCTUnwrap(button("TV", in: view))
        let label = try XCTUnwrap(tile.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(label.stringValue, "TV")
        XCTAssertNil(tile.toolTip)
        XCTAssertTrue(label.allowsExpansionToolTips)
    }

    func testAlphabetHeadingUsesWindowsInsetsAndTheSameHoverAsAppRows() async throws {
        let fixture = try makeCatalog(names: ["Apple"])
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { true }) {}
        panel.contentView = view
        try await waitForButton("A", in: view)
        let heading = try XCTUnwrap(button("A", in: view))
        let label = try XCTUnwrap(heading.subviews.compactMap { $0 as? NSTextField }.first)
        XCTAssertEqual(heading.frame.minX, 53)
        XCTAssertEqual(heading.frame.width, 536)
        XCTAssertEqual(heading.frame.height, 40)
        XCTAssertEqual(label.frame.minX, 12)
        panel.pointer = heading.convert(CGPoint(x: heading.bounds.midX, y: heading.bounds.midY), to: nil)
        let event = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: panel.pointer, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 1, userData: nil))
        heading.mouseEntered(with: event)
        let glass = try XCTUnwrap(hoverGlass(in: heading))
        XCTAssertEqual(glass.frame, heading.bounds)
        XCTAssertEqual(glass.style, view.style)
    }

    func testHoverFadesInWhenMotionIsEnabled() async throws {
        let fixture = try makeCatalog(names: ["Apple"])
        defer { fixture.cleanUp() }
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let panel = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store, reduceMotion: { false }) {}
        panel.contentView = view
        try await waitForButton("Apple", in: view)
        let row = try XCTUnwrap(button("Apple", in: view))
        panel.pointer = row.convert(CGPoint(x: row.bounds.midX, y: row.bounds.midY), to: nil)
        let event = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: panel.pointer, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 1, userData: nil))
        row.mouseEntered(with: event)
        let glass = try XCTUnwrap(hoverGlass(in: row))
        XCTAssertEqual(glass.frame, row.bounds)
        XCTAssertEqual(glass.style, view.style)
        let fade = try XCTUnwrap(glass.parentView?.layer?.animation(forKey: "apps-hover-opacity") as? CABasicAnimation)
        XCTAssertEqual((fade.fromValue as? NSNumber)?.doubleValue, 0)
        XCTAssertEqual((fade.toValue as? NSNumber)?.doubleValue, 1)
        XCTAssertGreaterThan(fade.duration, 0)
    }

    func testPinnedHoverStaysInsideTileWithoutMovingItsIcon() async throws {
        let fixture = try makeCatalog()
        defer { fixture.cleanUp() }
        let app = try XCTUnwrap(fixture.store.installedApplications().first)
        fixture.store.pinboard.pin(app)
        let frame = CGRect(x: 0, y: 0, width: 642, height: 676)
        let window = PointerPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem, frame: frame, store: fixture.store) {}
        window.contentView = view
        try await waitForButton(app.name, in: view)
        let pin = try XCTUnwrap(button(app.name, in: view))
        let selection = try XCTUnwrap(pin.subviews.compactMap { $0 as? NSBox }.first)
        let icon = try XCTUnwrap(pin.subviews.compactMap { $0 as? NSImageView }.first)
        XCTAssertEqual(pin.frame, CGRect(x: 33, y: 64, width: 96, height: 84))
        XCTAssertEqual(selection.cornerRadius, 4)
        XCTAssertEqual(icon.convert(icon.bounds, to: pin.parentView).midX, 81)
        XCTAssertEqual(icon.convert(icon.bounds, to: pin.parentView).minY, 73)
        window.pointer = pin.convert(CGPoint(x: pin.bounds.midX, y: pin.bounds.midY), to: nil)
        let event = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: window.pointer, modifierFlags: [],
                                                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                                                        eventNumber: 1, trackingNumber: 1, userData: nil))
        pin.mouseEntered(with: event)
        let glass = try XCTUnwrap(hoverGlass(in: pin))
        let decoration = try XCTUnwrap(glass.parentView)
        XCTAssertTrue(decoration.parentView === pin)
        XCTAssertEqual(decoration.frame, pin.bounds)
        XCTAssertEqual(glass.frame, decoration.bounds)
        XCTAssertEqual(glass.cornerRadius, 4)
        XCTAssertEqual(glass.style, view.style)
        XCTAssertEqual(selection.fillColor.alphaComponent, 0)
    }

    private func hoverGlass(in button: NSButton) -> NSGlassEffectView? {
        descendants(of: button, as: NSGlassEffectView.self).first
    }

    private func makeCatalog(names: [String] = ["Café Viewer", "Calculator"],
                             runningApplications: [NSRunningApplication] = [],
                             readIcon: (@MainActor (URL) async -> NSImage)? = nil,
                             catalogNow: @escaping () -> ContinuousClock.Instant = { .now },
                             openApplication: (@MainActor (URL, AppsLauncher.OpenIntent) -> Void)? = nil)
        throws -> (store: AppsMenuStore, defaults: UserDefaults, cleanUp: () -> Void) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let suite = "DeskMote.AppsMenuViewTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        for (id, name) in names.enumerated() {
            let contents = directory.appendingPathComponent("\(name).app/Contents", isDirectory: true)
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            let properties = ["CFBundleIdentifier": "test.apps.\(id)", "CFBundleName": name, "CFBundlePackageType": "APPL"]
            let data = try PropertyListSerialization.data(fromPropertyList: properties, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
        }
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory],
                                  runningApplicationSnapshot: { runningApplications }, readIcon: readIcon,
                                  catalogNow: catalogNow, openApplication: openApplication)
        return (store, defaults, {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        })
    }

    private func waitForButton(_ name: String, in view: NSView) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while button(name, in: view) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(button(name, in: view))
    }

    private func button(_ name: String, in view: NSView) -> NSButton? {
        descendants(of: view, as: NSButton.self).first { $0.title == name }
    }

    private func descendants<T: NSView>(of view: NSView, as type: T.Type) -> [T] {
        view.subviews.flatMap { child in
            (child as? T).map { [$0] } ?? descendants(of: child, as: type)
        }
    }
}
