import AppKit
import Combine
import Foundation
import XCTest

func makeFixtureDefaults(suiteName: String, file: StaticString = #filePath, line: UInt = #line) -> UserDefaults {
    guard let defaults = UserDefaults(suiteName: suiteName) else {
        XCTFail("Could not create isolated defaults", file: file, line: line)
        return TaskbarMemoryDefaults()
    }
    return defaults
}

final class TaskbarMemoryDefaults: UserDefaults {
    private enum Value {
        case session(String)
        case number(Int)
        case order([String])
        case applications([String: String])
        case elapsed([String: TimeInterval])
        case dates([String: Date])
    }

    private var memory: [String: Value] = [:]

    override func object(forKey key: String) -> Any? {
        switch memory[key] {
        case .session(let id): id
        case .number(let value): value
        case .order(let ids): ids
        case .applications(let apps): apps
        case .elapsed(let times): times
        case .dates(let dates): dates
        case nil: nil
        }
    }

    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? {
        switch memory[key] {
        case .applications(let apps): apps
        case .elapsed(let times): times
        case .dates(let dates): dates
        default: nil
        }
    }

    override func set(_ value: Any?, forKey key: String) {
        switch value {
        case nil: memory[key] = nil
        case let id as String: memory[key] = .session(id)
        case let number as Int: memory[key] = .number(number)
        case let ids as [String]: memory[key] = .order(ids)
        case let apps as [String: String]: memory[key] = .applications(apps)
        case let times as [String: TimeInterval]: memory[key] = .elapsed(times)
        case let dates as [String: Date]: memory[key] = .dates(dates)
        default: XCTFail("Unexpected ordering value for \(key)")
        }
    }
}

@MainActor
private final class CrossDisplayInventory: WindowInventoryTracking {
    let values: CurrentValueSubject<DockSnapshot, Never>
    var snapshots: AnyPublisher<DockSnapshot, Never> { values.eraseToAnyPublisher() }

    init(_ snapshot: DockSnapshot) { values = CurrentValueSubject(snapshot) }
    func start() {}
    func stop() {}
}

@MainActor
private final class CrossDisplayPopup: TaskbarPopupPresenting {
    var panel: NSPanel? { nil }
    var isPresented: Bool { false }
    var onDismiss: (() -> Void)?

    func present(content: NSView, frame: CGRect, anchorWindow: NSWindow?) {}
    func makeKey() {}
    func dismiss() { onDismiss?() }
}

@MainActor
private final class CrossDisplayContextMenu: TaskbarContextMenuPresenting {
    var visibilityChanged: ((Bool) -> Void)?
    func present(entries: [TaskbarMenuEntry], event: NSEvent, view: NSView) {}
    func dismiss() {}
}

@MainActor
final class PresenterCrossDisplayRegressionTests: XCTestCase {
    func testHiddenPanelCoalescesProjectionAndIconsOnShow() async throws {
        let id = WindowID(rawValue: "window-0")
        let initial = try XCTUnwrap(makeSnapshot(remoteTitleVersion: 0).windows[id])
        func snapshot(title: String) -> DockSnapshot {
            var record = initial
            record.title = title
            return DockSnapshot(windows: [id: record], orderedWindowIDs: [id])
        }

        let inventory = CrossDisplayInventory(snapshot(title: "Initial taskbar document"))
        let runtime = AppRuntime(tracker: inventory)
        let ordering = StripOrderStore(defaults: TaskbarMemoryDefaults())
        let spaces = TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter())
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32),
                               popup: CrossDisplayPopup(), contextMenu: CrossDisplayContextMenu())
        let icons = AppIconResolver(notifications: NotificationCenter())
        var nameRequests = 0
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: ordering,
            topology: DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
                identifiedDisplayUUIDs: [], attributionTable: .empty)), spaces: spaces, displayUUID: nil,
            backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in }, icons: icons,
            applicationName: { _ in nameRequests += 1; return "Fixture" })
        let content = view.taskbarContent
        var iconRequests = 0
        content.iconProvider = { _ in iconRequests += 1; return nil }
        runtime.start()
        defer { presenter.setPanelVisible(false); runtime.stop() }
        await waitUntil { content.buttonViews.count == 1 }
        await flushPresenterQueue()
        let original = content.layoutResult
        nameRequests = 0
        iconRequests = 0

        presenter.setPanelVisible(false)
        for title in ["Intermediate title", "Newest taskbar document"] {
            inventory.values.send(snapshot(title: title))
            icons.changes.send()
            await waitUntil { runtime.snapshot.windows[id]?.title == title }
        }
        view.setFrameSize(CGSize(width: 100, height: 32))
        view.layoutSubtreeIfNeeded()
        await flushPresenterQueue()
        XCTAssertEqual(nameRequests, 0)
        XCTAssertEqual(iconRequests, 0)
        XCTAssertEqual(content.layoutResult, original)

        presenter.setPanelVisible(true)
        XCTAssertEqual(content.buttonViews.values.first?.title, "Newest taskbar document")
        XCTAssertEqual(content.bounds.width, 100)
        XCTAssertNotEqual(content.layoutResult, original)
        XCTAssertLessThanOrEqual(try XCTUnwrap(content.layoutResult.buttons.first).frame.maxX, content.bounds.maxX)
        XCTAssertEqual(nameRequests, 1)
        XCTAssertEqual(iconRequests, 1)

        nameRequests = 0
        iconRequests = 0
        icons.changes.send()
        presenter.setPanelVisible(false)
        presenter.setPanelVisible(true)
        XCTAssertEqual(nameRequests, 1)
        XCTAssertEqual(iconRequests, 1)
        await flushPresenterQueue()
        XCTAssertEqual(nameRequests, 1)
        XCTAssertEqual(iconRequests, 1)
    }

    func testHiddenPresenterDoesNotReloadButtonsForAnotherDisplaysTitleChanges() async {
        let inventory = CrossDisplayInventory(makeSnapshot(remoteTitleVersion: 0))
        let runtime = AppRuntime(tracker: inventory)
        let ordering = StripOrderStore(defaults: TaskbarMemoryDefaults(), bootTimeProvider: { 1 })
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 2,
            identifiedDisplayUUIDs: ["fixture", "remote"], attributionTable: .init(displays: [
                .init(uuid: "fixture", cgFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                .init(uuid: "remote", cgFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
            ], primaryUUID: "fixture")))
        let spaces = TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter())
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 1920, height: 32),
            popup: CrossDisplayPopup(), contextMenu: CrossDisplayContextMenu())
        let icons = AppIconResolver(notifications: NotificationCenter(), applicationURL: { _ in nil },
            fallbackImage: { NSImage(size: NSSize(width: 32, height: 32)) })
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: ordering,
            topology: topology, spaces: spaces, displayUUID: "fixture", backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in }, icons: icons)
        var iconRequests = 0
        view.taskbarContent.iconProvider = { _ in iconRequests += 1; return nil }
        runtime.start()
        defer {
            view.taskbarContent.prepareForHiding()
            runtime.stop()
            withExtendedLifetime(presenter) {}
        }
        await waitUntil { view.taskbarContent.buttonViews.count == 10 }
        XCTAssertNil(view.attachedWindow)
        let originalGroups = view.taskbarContent.groups
        let originalLayout = view.taskbarContent.layoutResult
        let originalLabels = view.taskbarContent.buttonViews.mapValues(\.title)
        view.isHidden = true
        view.taskbarContent.prepareForHiding()
        await Task.yield()
        iconRequests = 0
        for version in 1...5 {
            inventory.values.send(makeSnapshot(remoteTitleVersion: version))
            await waitUntil {
                runtime.snapshot.windows[WindowID(rawValue: "remote-window")]?.title == "Remote progress \(version)"
            }
            await flushPresenterQueue()
            XCTAssertEqual(view.taskbarContent.groups, originalGroups)
            XCTAssertEqual(view.taskbarContent.layoutResult, originalLayout)
            XCTAssertEqual(view.taskbarContent.buttonViews.mapValues(\.title), originalLabels)
        }
        XCTAssertTrue(view.isHidden)
        XCTAssertNil(view.attachedWindow)
        print("Presenter churn repro: remote-title-only snapshots=5, local metadata unchanged=true, buttons=10, hidden=true, window=nil, iconProvider calls=\(iconRequests)")
        XCTAssertEqual(iconRequests, 0, "Five remote-display title snapshots reconfigured all ten hidden local buttons despite identical local groups, labels and layout")
    }

    private func flushPresenterQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private func waitUntil(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    private func makeSnapshot(remoteTitleVersion: Int) -> DockSnapshot {
        var records = (0..<10).map { index in
            WindowRecord(id: WindowID(rawValue: "window-\(index)"), appID: AppID(rawValue: "fixture"),
                pid: 2_000_000_000, bundleIdentifier: nil, title: "Document \(index)",
                bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                status: index == 0 ? .active : .inactive, cgWindowID: UInt32(index + 1),
                groupID: "window-\(index)", displayUUID: "fixture")
        }
        records.append(WindowRecord(id: WindowID(rawValue: "remote-window"),
            appID: AppID(rawValue: "remote-app"), pid: 2_000_000_001, bundleIdentifier: nil,
            title: "Remote progress \(remoteTitleVersion)",
            bounds: CGRect(x: 1920, y: 0, width: 800, height: 600), status: .inactive,
            cgWindowID: 100, groupID: "remote-window", displayUUID: "remote"))
        return DockSnapshot(windows: Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }),
            orderedWindowIDs: records.map(\.id))
    }
}

extension PresenterCrossDisplayRegressionTests {
    private final class CaptionCell: NSTextFieldCell {
        var writes = 0
        weak var observedLabel: NSTextField?
        private(set) var labelRightEdgeAtLastWrite: CGFloat?

        override var stringValue: String {
            get { super.stringValue }
            set {
                recordWrite()
                super.stringValue = newValue
            }
        }

        override var objectValue: Any? {
            get { super.objectValue }
            set {
                recordWrite()
                super.objectValue = newValue
            }
        }

        private func recordWrite() {
            writes += 1
            if let observedLabel {
                labelRightEdgeAtLastWrite = observedLabel.alignmentRect(forFrame: observedLabel.frame).maxX
            }
        }
    }

    func testCaptionWaitsForTheUpdatedLabelFrame() {
        _ = NSApplication.shared
        let button = TaskbarButtonView(frame: CGRect(x: 0, y: 0, width: 140, height: TaskbarMetrics.buttonHeight))
        button.title = "Original window"
        button.layoutSubtreeIfNeeded()
        let cell = CaptionCell(textCell: button.titleLabel.stringValue)
        button.titleLabel.cell = cell
        cell.observedLabel = button.titleLabel

        button.title = "A different window title"
        button.frame.size.width = 74

        XCTAssertEqual(button.titleLabel.stringValue, "Original window")
        button.layoutSubtreeIfNeeded()

        XCTAssertEqual(button.titleLabel.stringValue, "A different window title")
        XCTAssertEqual(cell.labelRightEdgeAtLastWrite, button.bounds.maxX - TaskbarMetrics.labelTrailingInset)
    }

    func testUnchangedCaptionIsNotRewrittenDuringAnotherWindowsRelayout() throws {
        _ = NSApplication.shared
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32),
                               popup: CrossDisplayPopup(), contextMenu: CrossDisplayContextMenu())
        let content = view.taskbarContent
        let stable = "Stationary"
        let composed = "Caf\u{E9}"
        let decomposed = "Cafe\u{301}"
        let oldImage = NSImage(size: NSSize(width: 20, height: 20))
        let newImage = NSImage(size: NSSize(width: 24, height: 24))
        content.iconProvider = { _ in oldImage }
        content.update(groups: buttonUpdateGroups([stable, composed, "Initial"]))
        let stationary = try XCTUnwrap(content.buttonViews["window:button-update-0"])
        let unicode = try XCTUnwrap(content.buttonViews["window:button-update-1"])
        let changed = try XCTUnwrap(content.buttonViews["window:button-update-2"])
        let stableCell = CaptionCell(textCell: stable)
        let changedCell = CaptionCell(textCell: "Initial")
        stationary.titleLabel.cell = stableCell
        changed.titleLabel.cell = changedCell
        stableCell.writes = 0
        changedCell.writes = 0
        XCTAssertTrue(stationary.iconView.image === oldImage)
        XCTAssertEqual(composed, decomposed)
        XCTAssertFalse(composed.utf8.elementsEqual(decomposed.utf8))
        let rawTitle = "Changed\ncaption"
        content.iconProvider = { _ in newImage }

        content.update(groups: buttonUpdateGroups([stable, decomposed, rawTitle]), refreshIcons: true)

        XCTAssertNil(view.attachedWindow)
        XCTAssertTrue(content.buttonViews["window:button-update-0"] === stationary)
        XCTAssertTrue(content.buttonViews["window:button-update-1"] === unicode)
        XCTAssertTrue(content.buttonViews["window:button-update-2"] === changed)
        XCTAssertEqual(stableCell.writes, 0, "An unchanged caption rewrote its AppKit text cell")
        XCTAssertGreaterThan(changedCell.writes, 0)
        XCTAssertEqual(stationary.titleLabel.stringValue, stable)
        XCTAssertEqual(stationary.accessibilityLabel(), stable)
        XCTAssertTrue(stationary.iconView.image === newImage)
        XCTAssertEqual(Array(unicode.title.utf8), Array(decomposed.utf8))
        XCTAssertEqual(Array(unicode.titleLabel.stringValue.utf8), Array(decomposed.utf8))
        XCTAssertEqual(Array((unicode.accessibilityLabel() ?? "").utf8), Array(decomposed.utf8))
        XCTAssertEqual(changed.title, rawTitle)
        XCTAssertEqual(changed.titleLabel.stringValue, "Changed caption")
        XCTAssertEqual(changed.accessibilityLabel(), rawTitle)
    }

    func testOverflowKeepsItsSymbolUntilTheButtonIsRecreated() throws {
        _ = NSApplication.shared
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 1920, height: 32),
                               popup: CrossDisplayPopup(), contextMenu: CrossDisplayContextMenu())
        let content = view.taskbarContent
        var titles = (0..<30).map { "Document \($0)" }
        content.update(groups: buttonUpdateGroups(titles))
        let overflow = try XCTUnwrap(content.overflowButton)
        let symbol = try XCTUnwrap(overflow.iconView.image)
        let sameSymbol = try XCTUnwrap(symbol.copy() as? NSImage)
        overflow.image = sameSymbol
        XCTAssertFalse(symbol === sameSymbol)
        XCTAssertTrue(overflow.iconView.image === sameSymbol)
        titles[0] = "Renamed document"

        content.update(groups: buttonUpdateGroups(titles))

        XCTAssertTrue(content.overflowButton === overflow)
        XCTAssertTrue(overflow.iconView.image === sameSymbol, "Relayout replaced the existing overflow symbol")
        XCTAssertTrue(overflow.titleLabel.isHidden)
        XCTAssertEqual(overflow.accessibilityLabel(), String(localized: "More windows"))
        view.setFrameSize(CGSize(width: 5000, height: 32))
        view.layoutSubtreeIfNeeded()
        XCTAssertNil(content.overflowButton)
        view.setFrameSize(CGSize(width: 1920, height: 32))
        view.layoutSubtreeIfNeeded()
        let recreated = try XCTUnwrap(content.overflowButton)
        XCTAssertFalse(recreated === overflow)
        XCTAssertNotNil(recreated.iconView.image)
        XCTAssertTrue(recreated.titleLabel.isHidden)
        XCTAssertEqual(recreated.accessibilityLabel(), String(localized: "More windows"))
        XCTAssertNil(view.attachedWindow)
    }

    private func buttonUpdateGroups(_ titles: [String]) -> [TaskbarGroupPresentation] {
        titles.enumerated().map { index, title in
            let id = "button-update-\(index)"
            let record = WindowRecord(id: WindowID(rawValue: id), appID: AppID(rawValue: id),
                pid: pid_t(2_000_000 + index), bundleIdentifier: "fixture.\(id)", title: title,
                bounds: nil, status: .inactive, cgWindowID: UInt32(index + 1), groupID: id)
            let window = TaskbarWindowPresentation(item: StripItem(record: record), title: title, isActive: false)
            return TaskbarGroupPresentation(id: id, name: "Fixture", windows: [window])
        }
    }
}

extension PresenterCrossDisplayRegressionTests {
    func testLayoutMeasuresOnlyGroupCaptionsThatCanBeCombined() throws {
        _ = NSApplication.shared
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 146, height: 32),
                               popup: CrossDisplayPopup(), contextMenu: CrossDisplayContextMenu())
        let content = view.taskbarContent
        let name = "Editor"
        let titles = ["First document", "Second document"]
        let groupID = "width-regression-app"
        let windows = titles.enumerated().map { index, title in
            let id = "width-regression-\(index)"
            let record = WindowRecord(id: WindowID(rawValue: id), appID: AppID(rawValue: groupID),
                pid: 2_000_000, bundleIdentifier: "fixture.\(groupID)", title: title,
                bounds: nil, status: .inactive, cgWindowID: UInt32(index + 1), groupID: id)
            return TaskbarWindowPresentation(item: StripItem(record: record), title: title, isActive: false)
        }
        let single = TaskbarGroupPresentation(id: groupID, name: name, windows: [windows[0]])
        let pair = TaskbarGroupPresentation(id: groupID, name: name, windows: windows)
        let firstID = "window:\(windows[0].id)"
        let combinedID = "group:\(groupID)"
        let font = NSFont.systemFont(ofSize: TaskbarMetrics.fontSize)

        func expectedWidth(_ caption: String) -> CGFloat {
            let visible = WindowDisplayTitle.singleLine(caption) as NSString
            return TaskbarMetrics.buttonWidth(textWidth: visible.size(withAttributes: [.font: font]).width)
        }

        func checkButton(_ id: String, title: String) throws {
            let button = try XCTUnwrap(content.buttonViews[id])
            XCTAssertEqual(button.frame.width, expectedWidth(title), title)
            XCTAssertEqual(button.title, title)
            XCTAssertEqual(button.titleLabel.stringValue, WindowDisplayTitle.singleLine(title))
            XCTAssertEqual(button.accessibilityLabel(), title)
        }

        XCTAssertNotEqual(expectedWidth(name), TaskbarMetrics.minimumCompressedButtonWidth)
        content.update(groups: [single])
        try checkButton(firstID, title: titles[0])

        content.update(groups: [pair])
        XCTAssertEqual(content.layoutResult.combinedGroups, [groupID])
        try checkButton(combinedID, title: name)

        view.setFrameSize(CGSize(width: 800, height: 32))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.layoutResult.buttons.map(\.windowIDs), windows.map { [$0.id] })
        XCTAssertTrue(content.layoutResult.combinedGroups.isEmpty)
        for (window, title) in zip(windows, titles) {
            try checkButton("window:\(window.id)", title: title)
        }

        view.setFrameSize(CGSize(width: 146, height: 32))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(content.layoutResult.combinedGroups, [groupID])
        try checkButton(combinedID, title: name)

        content.update(groups: [single])
        XCTAssertTrue(content.layoutResult.combinedGroups.isEmpty)
        try checkButton(firstID, title: titles[0])
        XCTAssertNil(view.attachedWindow)
    }
}
