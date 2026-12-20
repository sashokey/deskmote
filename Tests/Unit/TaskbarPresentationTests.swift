import XCTest

final class TaskbarPresentationTests: XCTestCase {
    func testContextMenuKeepsGroupOrderForPartialAndRepeatedIDs() {
        let group = groups([item("a"), item("b"), item("c")], order: ["a", "b", "c"])[0]
        let button = TaskbarButtonLayout(id: "group:editor", groupID: group.id,
                                         windowIDs: ["c", "missing", "a", "a"], isCombined: true, frame: .zero)
        let menu = TaskbarContextMenuModel(button: button, group: group)
        XCTAssertEqual(menu.representedWindows.map(\.id), ["a", "c"])
        XCTAssertEqual(menu.actions, [.closeWindows(["a", "c"]), .quitApplication])
    }

    func testOverflowKeepsLiveOrderWhenThePreviewOrderChanges() {
        let windows = groups([item("a"), item("b"), item("c")], order: ["a", "b", "c"])[0].windows
        let live = [
            TaskbarGroupPresentation(id: "first", name: "First", windows: Array(windows.prefix(2))),
            TaskbarGroupPresentation(id: "last", name: "Last", windows: Array(windows.suffix(1)))
        ]
        let result = TaskbarPresentation.overflowWindows(in: live, groupIDs: ["last", "missing", "first", "last"])
        XCTAssertEqual(result.map(\.id), ["a", "b", "c"])
        XCTAssertTrue(TaskbarPresentation.overflowWindows(in: live, groupIDs: []).isEmpty)
    }

    func testWindowStatusSurvivesPresentationWithoutLosingItsType() {
        let cases: [WindowStatus] = [.active, .inactive, .minimized, .hidden, .closedPending, .disappeared]
        for status in cases {
            let window = item("window", status: status)
            XCTAssertEqual(window.status, status)
            XCTAssertEqual(window.status.isParked, [.minimized, .hidden].contains(status))
        }
    }

    private func item(_ id: String, app: String = "editor", display: String? = "left",
                      status: WindowStatus = .inactive, title: String? = nil) -> StripItem {
        StripItem(record: WindowRecord(id: WindowID(rawValue: id), appID: AppID(rawValue: app), pid: 100,
                                       bundleIdentifier: "test." + app, title: title ?? id,
                                       bounds: CGRect(x: 0, y: 0, width: 1000, height: 600), status: status,
                                       cgWindowID: UInt32(abs(id.hashValue % 10000) + 1),
                                       groupID: id, displayUUID: display))
    }

    private func groups(_ items: [StripItem], order: [String], scope: String? = "left",
                        active: String? = nil) -> [TaskbarGroupPresentation] {
        TaskbarPresentation.groups(items: items, order: order,
                                    filter: StripDisplayFilter(scope: scope, connectedUUIDs: ["left", "right"], primaryUUID: "left"),
                                    activeItemID: active, appName: { $0.appID })
    }

    func testCollidingBundleIdentifiersFromDifferentBundlesStaySeparate() {
        let records = ["One", "Two"].enumerated().map { index, name in
            WindowRecord(id: WindowID(rawValue: name), appID: AppID(rawValue: "same"), pid: Int32(index + 10),
                bundleIdentifier: "test.collision", title: name, bounds: nil, status: .inactive,
                applicationOrigin: ApplicationOrigin(bundleURL: URL(fileURLWithPath: "/Applications/\(name).app")))
        }
        let items = records.map(StripItem.init(record:))
        XCTAssertEqual(groups(items, order: items.map(\.id)).count, 2)
    }

    func testUnknownOriginsDoNotCombineDifferentProcesses() {
        let records = [10, 20].map { pid in
            WindowRecord(id: WindowID(rawValue: "\(pid)"), appID: AppID(rawValue: "same"), pid: Int32(pid),
                bundleIdentifier: "test.collision", title: "Window", bounds: nil, status: .inactive)
        }
        let items = records.map(StripItem.init(record:))
        XCTAssertEqual(groups(items, order: items.map(\.id)).count, 2)
    }

    func testInstancesOfOneCanonicalApplicationStillCombine() {
        let records = [10, 20].map { pid in
            WindowRecord(id: WindowID(rawValue: "\(pid)"), appID: AppID(rawValue: "editor"), pid: Int32(pid),
                bundleIdentifier: "test.editor", title: "Window", bounds: nil, status: .inactive,
                applicationOrigin: ApplicationOrigin(bundleURL: URL(fileURLWithPath: "/Applications/Editor.app")))
        }
        let items = records.map(StripItem.init(record:))
        XCTAssertEqual(groups(items, order: items.map(\.id)).count, 1)
    }

    func testOnlyTheDisplayContainingEachWindowContributesToItsGroup() {
        let items = [item("a", display: "left"), item("b", display: "right"), item("c", display: "left")]
        XCTAssertEqual(groups(items, order: ["a", "b", "c"]).flatMap(\.windows).map(\.id), ["a", "c"])
        XCTAssertEqual(groups(items, order: ["a", "b", "c"], scope: "right").flatMap(\.windows).map(\.id), ["b"])
    }

    func testUnknownOrDisconnectedDisplayFallsBackToPrimaryExactlyOnce() {
        let items = [item("unknown", display: nil), item("disconnected", display: "removed")]
        XCTAssertEqual(groups(items, order: items.map(\.id)).flatMap(\.windows).count, 2)
        XCTAssertTrue(groups(items, order: items.map(\.id), scope: "right").isEmpty)
    }

    func testParkedWindowWithoutDisplayUsesItsConfirmedSpaceDisplay() throws {
        let parked = item("parked", display: nil, status: .minimized)
        let identity = try XCTUnwrap(parked.spaceIdentity)
        let layouts = [
            "left": SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
            "right": SpaceLayoutSnapshot(orderedSpaceIDs: [2, 3], fullscreenSpaceIDs: [], currentSpaceID: 2)
        ]
        let left = StripDisplayFilter(scope: "left", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        let right = StripDisplayFilter(scope: "right", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        let spaces = WindowSpaceSnapshot(layouts: layouts, memberships: [identity: [2]])
        XCTAssertTrue(TaskbarPresentation.visibleItems([parked], filter: left, spaces: spaces).isEmpty)
        XCTAssertEqual(TaskbarPresentation.visibleItems([parked], filter: right, spaces: spaces), [parked.id: parked])
        let hidden = WindowSpaceSnapshot(layouts: layouts, memberships: [identity: [3]])
        XCTAssertTrue(TaskbarPresentation.visibleItems([parked], filter: right, spaces: hidden).isEmpty)
    }

    func testKnownSpaceRoutesAParkedWindowAcrossDisplaysDespiteAnOlderFrame() throws {
        let parked = item("parked", display: "left", status: .minimized)
        let identity = try XCTUnwrap(parked.spaceIdentity)
        let spaces = WindowSpaceSnapshot(layouts: [
            "left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
            "right": .init(orderedSpaceIDs: [2], fullscreenSpaceIDs: [], currentSpaceID: 2)
        ], memberships: [identity: [2]])
        let left = StripDisplayFilter(scope: "left", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        let right = StripDisplayFilter(scope: "right", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        XCTAssertTrue(TaskbarPresentation.visibleItems([parked], filter: left, spaces: spaces).isEmpty)
        XCTAssertEqual(TaskbarPresentation.visibleItems([parked], filter: right, spaces: spaces), [parked.id: parked])
    }

    func testActivationAndMinimizationDoNotReorderSiblings() {
        let base = [item("first"), item("second", status: .active), item("third", status: .minimized)]
        let order = ["first", "second", "third"]
        let before = groups(base, order: order, active: "second")
        let after = groups(base, order: order, active: "third")
        XCTAssertEqual(before[0].windows.map(\.id), after[0].windows.map(\.id))
        XCTAssertEqual(after.flatMap(\.windows).filter(\.isActive).map(\.id), ["third"])
    }

    func testExternalWindowNamedDeskMotePreservesItsTitle() {
        let result = groups([item("external-document", title: "DeskMote")], order: ["external-document"])
        XCTAssertEqual(result[0].windows[0].title, "DeskMote")
    }

    func testWindowTitlesStayCompleteEvenForOneWindowPerApplication() {
        let result = groups([item("a", title: "Project — Editor")], order: ["a"])
        XCTAssertEqual(result[0].windows[0].title, "Project — Editor")
    }

    func testSeparateButtonClosesOnlyItsWindowThenOffersQuit() {
        let group = groups([item("a"), item("b")], order: ["a", "b"])[0]
        let layout = TaskbarButtonLayout(id: "window:b", groupID: group.id, windowIDs: ["b"], isCombined: false, frame: .zero)
        XCTAssertEqual(TaskbarContextMenuModel(button: layout, group: group).actions, [.closeWindow("b"), .quitApplication])
    }

    func testCombinedButtonClosesItsRepresentedWindowsThenOffersQuit() {
        let group = groups([item("a"), item("b")], order: ["a", "b"])[0]
        let layout = TaskbarButtonLayout(id: "group:editor", groupID: group.id, windowIDs: ["a", "b"], isCombined: true, frame: .zero)
        XCTAssertEqual(TaskbarContextMenuModel(button: layout, group: group).actions, [.closeWindows(["a", "b"]), .quitApplication])
    }

    func testCombinedMenuDoesNotCloseAWindowRepresentedOnAnotherDisplay() {
        let items = [item("a"), item("b"), item("remote", display: "right")]
        let group = groups(items, order: items.map(\.id))[0]
        let layout = TaskbarButtonLayout(id: "group:editor", groupID: group.id, windowIDs: ["a", "b"], isCombined: true, frame: .zero)
        XCTAssertEqual(TaskbarContextMenuModel(button: layout, group: group).actions, [.closeWindows(["a", "b"]), .quitApplication])
    }

    func testWindowsOnOtherSpacesAreExcludedFromCombinedGroupsAndCloseActions() throws {
        let items = [item("a"), item("b", status: .minimized), item("fullscreen")]
        let spaces = WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2], currentSpaceID: 1)],
            memberships: Dictionary(uniqueKeysWithValues: try items.map { (try XCTUnwrap($0.spaceIdentity), Set([$0.id == "fullscreen" ? 2 : 1])) }))
        let result = TaskbarPresentation.groups(items: items, order: items.map(\.id),
            filter: StripDisplayFilter(scope: "left", connectedUUIDs: ["left"], primaryUUID: "left"),
            activeItemID: nil, spaces: spaces, appName: { $0.appID })
        XCTAssertEqual(result[0].windows.map(\.id), ["a", "b"])
        let button = TaskbarButtonLayout(id: "group:editor", groupID: result[0].id, windowIDs: result[0].windows.map(\.id), isCombined: true, frame: .zero)
        XCTAssertEqual(TaskbarContextMenuModel(button: button, group: result[0]).actions, [.closeWindows(["a", "b"]), .quitApplication])
    }

    func testMinimizedWindowKeepsItsSpaceAndDisplayDuringAPartialRead() throws {
        let items = [("first", "left", UInt32(410)), ("second", "right", UInt32(420))].map { id, display, number in
            StripItem(record: WindowRecord(id: WindowID(rawValue: id), appID: AppID(rawValue: "local"), pid: 100,
                bundleIdentifier: "test.local", title: id, bounds: nil, status: id == "first" ? .minimized : .inactive,
                cgWindowID: number, displayUUID: display))
        }
        let first = try XCTUnwrap(items[0].spaceIdentity)
        let second = try XCTUnwrap(items[1].spaceIdentity)
        let requests = [WindowSpaceRequest(identity: first, isParked: true, isOnDesktop: false, displayUUID: "left"),
                        WindowSpaceRequest(identity: second, isParked: false, isOnDesktop: true, displayUUID: "right")]
        let firstDesktop = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let otherDesktop = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2)
        let rightDesktop = SpaceLayoutSnapshot(orderedSpaceIDs: [3], fullscreenSpaceIDs: [], currentSpaceID: 3)
        let original = WindowSpaceSnapshot(layouts: ["left": firstDesktop, "right": rightDesktop],
                                           memberships: [first: [1], second: [3]])
        let switched = original.updating(with: WindowSpaceSnapshot(layouts: ["left": otherDesktop, "right": rightDesktop],
            memberships: [second: [3]]), requests: requests, afterSpaceChange: true)
        let returned = switched.updating(with: WindowSpaceSnapshot(layouts: original.layouts, memberships: [second: [3]]),
                                          requests: requests, afterSpaceChange: true)

        let left = StripDisplayFilter(scope: "left", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        let right = StripDisplayFilter(scope: "right", connectedUUIDs: ["left", "right"], primaryUUID: "left")
        XCTAssertTrue(TaskbarPresentation.visibleItems(items, filter: left, spaces: switched).isEmpty)
        XCTAssertEqual(Set(TaskbarPresentation.visibleItems(items, filter: right, spaces: switched).keys), ["second"])
        XCTAssertEqual(Set(TaskbarPresentation.visibleItems(items, filter: left, spaces: returned).keys), ["first"])
    }
}

extension TaskbarPresentationTests {
    func testOnlyAnUnambiguousConfirmedOverlapRoutesToAThirdPanel() throws {
        let proof = WindowDisplayOverlap(displays: ["left", "right", "upper"], revision: 1)
        let record = WindowRecord(id: .init(rawValue: "crossing"), appID: .init(rawValue: "editor"),
            pid: 100, bundleIdentifier: nil, title: "Window", bounds: nil, status: .inactive,
            cgWindowID: 301, displayUUID: "left", displayOverlap: proof)
        let item = StripItem(record: record)
        let identity = try XCTUnwrap(item.spaceIdentity)
        let request = WindowSpaceRequest(identity: identity, isParked: false, isOnDesktop: true,
                                         displayUUID: "left", displayOverlap: proof)
        let layouts = [
            "left": SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
            "right": SpaceLayoutSnapshot(orderedSpaceIDs: [2], fullscreenSpaceIDs: [], currentSpaceID: 2),
            "upper": SpaceLayoutSnapshot(orderedSpaceIDs: [3, 4], fullscreenSpaceIDs: [], currentSpaceID: 3)
        ]
        func panels(for row: Set<Int>, layouts: [String: SpaceLayoutSnapshot],
                    window: StripItem = item, attached: Set<String> = ["left", "right", "upper"]) -> [String] {
            var observation = WindowSpaceSnapshot(layouts: layouts, memberships: [identity: row])
            observation.recordOverlapMembership(for: request, spaces: row)
            return attached.sorted().filter { panel in
                let filter = StripDisplayFilter(scope: panel, connectedUUIDs: attached, primaryUUID: "left",
                                                physicalDisplayCount: attached.count)
                return !TaskbarPresentation.visibleItems([window], filter: filter, spaces: observation).isEmpty
            }
        }
        XCTAssertEqual(panels(for: [3], layouts: layouts), ["upper"])
        XCTAssertEqual(panels(for: [1, 3], layouts: layouts), ["left"])
        XCTAssertTrue(panels(for: [3, 4], layouts: layouts).isEmpty)
        XCTAssertTrue(panels(for: [4], layouts: layouts).isEmpty)
        XCTAssertTrue(panels(for: [], layouts: layouts).isEmpty)
        XCTAssertTrue(panels(for: [3], layouts: layouts.filter { $0.key != "right" }).isEmpty)
        XCTAssertTrue(panels(for: [3], layouts: layouts, attached: ["left", "right"]).isEmpty)
        var fullscreen = layouts
        fullscreen["upper"] = .init(orderedSpaceIDs: [3, 4], fullscreenSpaceIDs: [3], currentSpaceID: 3)
        XCTAssertTrue(panels(for: [3], layouts: fullscreen).isEmpty)
        var changed = record
        changed.displayOverlap = WindowDisplayOverlap(displays: ["left", "upper"], revision: 2)
        XCTAssertTrue(panels(for: [3], layouts: layouts, window: StripItem(record: changed)).isEmpty)
    }
}
