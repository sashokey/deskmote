import AppKit
import ApplicationServices
import Combine
import CoreGraphics
import Synchronization
import XCTest

@MainActor
final class AppTrackerDisplayAttributionTests: XCTestCase {
    private let pid: pid_t = 5151
    private let cgWindow: CGWindowID = 91

    private let frameOnA = CGRect(x: 100, y: 100, width: 500, height: 400)
    private let frameOnAMoved = CGRect(x: 300, y: 150, width: 500, height: 400)
    private let frameOnB = CGRect(x: 1200, y: 100, width: 500, height: 400)

    private let tableAB = WindowDisplayAttribution.Table(
        displays: [
            .init(uuid: "A", cgFrame: CGRect(x: 0, y: 0, width: 1000, height: 800)),
            .init(uuid: "B", cgFrame: CGRect(x: 1000, y: 0, width: 1000, height: 800)),
        ],
        primaryUUID: "A"
    )

    func testSameElementMovesOnlyWhenTheSourceHasLeftTheScreen() {
        var app = makeApp(displayUUID: "A")
        let changed = makeSnapshot(bounds: frameOnB, isMinimized: false, cgWindowID: 92)
        app.windowsByID[cgWindow]?.actionTarget = WindowActionTarget(element: AXElementKey(e: changed.element))
        let batch = WindowObservationBatch(app: app, eligible: [changed], rawWindows: [changed])
        for visible: Set<CGWindowID> in [[91, 92], [92]] {
            let capture = AppTrackerCGWindowSnapshot(allWindowIDs: [91, 92], onScreenWindowIDs: visible,
                windowIDsByPID: [pid: [91, 92]], alphaByWindowID: [:], parentWindowIDs: [91: 0, 92: 0])
            let result = WindowBindingResolver.resolve(app: app, batch: batch, capture: capture)
            let waiting = visible.contains(91)
            XCTAssertEqual(result.rebindings, waiting ? [:] : [91: 92])
            XCTAssertEqual(result.pendingSources, waiting ? [91] : [])
            XCTAssertEqual(result.ordered.compactMap(\.cgWindowID), waiting ? [] : [92])
            XCTAssertEqual(app.windowOrder, [91])
        }
    }

    func testStaleRebindingProtectsSourceAndSuppressesDestination() {
        var app = makeApp(displayUUID: "A")
        let changed = makeSnapshot(bounds: frameOnB, isMinimized: false, cgWindowID: 92)
        app.windowsByID[cgWindow]?.actionTarget = WindowActionTarget(element: AXElementKey(e: changed.element))
        let now = ContinuousClock.now
        app.windowsByID[cgWindow]?.lastExactCGFrame = ExactWindowFrame(bounds: frameOnA, capturedAt: now,
            topologyRevision: 1, display: "A")
        let batch = WindowObservationBatch(app: app, eligible: [changed], rawWindows: [changed],
                                           startedAt: now - .seconds(1))
        let capture = AppTrackerCGWindowSnapshot(allWindowIDs: [92], onScreenWindowIDs: [92],
            windowIDsByPID: [pid: [92]], alphaByWindowID: [:], parentWindowIDs: [92: 0], capturedAt: now)
        let result = WindowBindingResolver.resolve(app: app, batch: batch, capture: capture)
        XCTAssertTrue(result.rebindings.isEmpty)
        XCTAssertTrue(result.ordered.isEmpty)
        XCTAssertEqual(result.protectedIDs, [91])
    }

    func testReconciliationPlansOnlyOneSubscriptionWithoutChangingTheInput() throws {
        let app = makeApp(displayUUID: "A", token: "stable")
        let row = makeSnapshot(bounds: frameOnB, isMinimized: false)
        let batch = WindowObservationBatch(app: app, eligible: [row, row], rawWindows: [row, row])
        let capture = cgSnapshot(bounds: [cgWindow: frameOnB])
        let bindings = WindowBindingResolver.resolve(app: app, batch: batch, capture: capture)
        let context = WindowSeatContext(capture: capture, liveIDs: [cgWindow], destroyedIDs: [],
            displayTable: tableAB, observedAt: Date(timeIntervalSince1970: 1), uptime: 1)
        let tokens = WindowSeatTokens(serial: 10)
        let plan = WindowSeatPlan(app: app, batch: batch, bindings: bindings, context: context, tokens: tokens)
        XCTAssertEqual(app.windowsByID[cgWindow]?.displayUUID, "A")
        XCTAssertNil(app.windowsByID[cgWindow]?.actionTarget)
        let result = try XCTUnwrap(plan.windows[cgWindow])
        XCTAssertTrue(result.matchesAXElement(row.element))
        XCTAssertEqual(result.displayUUID, "B")
        XCTAssertEqual(result.token, "stable")
        XCTAssertEqual(plan.subscriptions.map(\.id), [cgWindow])
        XCTAssertEqual(tokens.serial, 10)
    }

    func testPollingMovesTheButtonWhileATitleReadIsBlocked() async throws {
        let gate = DisplayCaptureGate()
        let fixture = try await makePollingFixture(bulkGate: gate)
        defer { gate.open(); fixture.tracker.stop() }
        let actions = DisplayMovementActions()
        let runtime = AppRuntime(tracker: DisplayMovementInventory(tracker: fixture.tracker), actionExecutor: actions)
        let layouts = ["A": SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
                       "B": SpaceLayoutSnapshot(orderedSpaceIDs: [10], fullscreenSpaceIDs: [], currentSpaceID: 10)]
        let spaces = TaskbarSpaceStore(read: { requests in
            WindowSpaceSnapshot(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.displayUUID == "B" ? Set([10]) : Set([1]))
            }))
        }, notifications: NotificationCenter())
        let topology = DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
            physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"], attributionTable: tableAB))
        let domain = "DeskMote.QueuedMovement.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let ordering = StripOrderStore(defaults: defaults)
        let a = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let b = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenters = [("A", a), ("B", b)].map { display, view in
            TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: spaces,
                             displayUUID: display, backgroundMenu: { _, _ in },
                             contextMenuVisibilityChanged: { _ in })
        }
        func ids(_ view: TaskbarView) -> [String] { view.taskbarContent.groups.flatMap(\.windows).map(\.item.actionWindowID) }
        runtime.start()
        spaces.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer {
            spaces.stop()
            runtime.stop()
            defaults.removePersistentDomain(forName: domain)
            withExtendedLifetime(presenters) {}
        }
        await waitForMovement { ids(a) == [fixture.id.rawValue] && ids(b).isEmpty }
        let target = try XCTUnwrap(runtime.snapshot.windows[fixture.id]?.actionIdentity)
        let spaceIdentity = try XCTUnwrap(StripItem.openWindows(from: runtime.snapshot).first?.spaceIdentity)

        let readTitle = fixture.observer.onTitleChanged
        var titleEvents = 0
        fixture.observer.onTitleChanged = { pid, windowID in
            readTitle?(pid, windowID)
            titleEvents += 1
        }
        gate.arm()
        fixture.receive(fixture.reader.element, kAXTitleChangedNotification)
        await waitForMovement { gate.isBlocked }

        fixture.cg.bounds.withLock { $0 = frameOnB }
        poll(fixture.tracker, frame: frameOnB)
        poll(fixture.tracker, frame: frameOnB)
        fixture.reader.title.withLock { $0 = "Latest title" }
        fixture.receive(fixture.reader.element, kAXTitleChangedNotification)
        await waitForMovement { titleEvents == 2 }
        await waitForMovement { fixture.tracker.snapshot.windows[fixture.id]?.displayUUID == "B" }
        await waitForMovement { ids(a).isEmpty && ids(b) == [fixture.id.rawValue] }

        gate.open()
        await drainMovementWork(fixture.tracker)
        XCTAssertTrue(fixture.cg.overlapReads.withLock { $0.isEmpty })
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.title, "Latest title")
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "B")
        await waitForMovement { ids(a).isEmpty && ids(b) == [fixture.id.rawValue] }
        XCTAssertEqual(spaces.snapshot.memberships[spaceIdentity], [10])
        a.taskbarContent.actions.close(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertTrue(actions.ids.withLock { $0.isEmpty })
        b.taskbarContent.actions.close(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(actions.ids.withLock { $0 }, [fixture.id])
        XCTAssertFalse(gate.timedOut)
    }

    func testOutOfOrderSnapshotsCannotReturnTheButtonToItsPreviousMonitor() async throws {
        let fixture = try await makePollingFixture(priorTabID: cgWindow + 1)
        defer { fixture.tracker.stop() }
        let target = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity)
        let start = ContinuousClock.now

        poll(fixture.tracker, frame: frameOnB, at: start + .milliseconds(400))
        poll(fixture.tracker, frame: frameOnB, at: start + .milliseconds(600))
        poll(fixture.tracker, frame: frameOnA, at: start)
        poll(fixture.tracker, frame: frameOnA, at: start + .milliseconds(200))

        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "B")
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity, target)
        XCTAssertEqual(fixture.reader.reads.withLock { $0 }, 1)
    }

    func testReturningToTheSourceBetweenPollsRequiresTwoNewDestinationSamples() async throws {
        let fixture = try await makePollingFixture(priorTabID: cgWindow + 1)
        defer { fixture.tracker.stop() }
        let start = ContinuousClock.now

        poll(fixture.tracker, frame: frameOnB, at: start)
        poll(fixture.tracker, frame: frameOnAMoved, at: start + .milliseconds(200))
        poll(fixture.tracker, frame: frameOnB, at: start + .milliseconds(400))
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "A")
        poll(fixture.tracker, frame: frameOnB, at: start + .milliseconds(600))
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "B")
    }

    func testPollingInvalidatesChangedGeometryOnlyOnceWithoutReadingAccessibility() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        var invalidated: [CGWindowID] = []
        let subscription = fixture.tracker.windowSpaceInvalidations.sink { invalidated.append($0) }
        defer { subscription.cancel() }
        let time = ContinuousClock.now

        poll(fixture.tracker, frame: frameOnA, at: time)
        poll(fixture.tracker, frame: frameOnAMoved, at: time + .milliseconds(200))
        poll(fixture.tracker, frame: frameOnAMoved, at: time + .milliseconds(400))

        XCTAssertEqual(invalidated, [cgWindow])
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "A")
        XCTAssertEqual(fixture.reader.reads.withLock { $0 }, 1)
    }

    func testPollingConfirmsAMonitorChangeDuringAccessibilityInventoryBackoff() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        fixture.reader.unread.withLock { $0 = true }
        fixture.tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
        await drainMovementWork(fixture.tracker)
        XCTAssertEqual(fixture.reader.reads.withLock { $0 }, 2)

        poll(fixture.tracker, frame: frameOnB)
        poll(fixture.tracker, frame: frameOnB)

        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "B")
        XCTAssertEqual(fixture.reader.reads.withLock { $0 }, 2)
    }

    func testPollingReconcilesAWindowThatBecomesANativeChild() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        let parent = cgWindow + 2
        poll(fixture.tracker, frame: frameOnB)
        fixture.cg.parent.withLock { $0 = parent }
        poll(fixture.tracker, frame: frameOnB, parent: parent)
        await drainMovementWork(fixture.tracker)

        XCTAssertNil(fixture.tracker.snapshot.windows[fixture.id])
        XCTAssertEqual(fixture.reader.reads.withLock { $0 }, 2)
    }

    private struct PollingFixture {
        let tracker: AppTracker
        let observer: AppWindowObserver
        let reader: DisplayMovementReader
        let receive: @Sendable (AXElementKey, String) -> Void
        let cg: CGState
        let id: WindowID
    }

    private final class CGState: Sendable {
        let bounds: Mutex<CGRect>
        let overlapReads = Mutex<[CGWindowID]>([])
        let fullCaptures = Mutex(0)
        let parent = Mutex<CGWindowID>(0)

        init(bounds: CGRect) { self.bounds = Mutex(bounds) }
    }

    private func makePollingFixture(
        bulkGate: DisplayCaptureGate? = nil, firstOverlapGate: DisplayCaptureGate? = nil,
        secondOverlapGate: DisplayCaptureGate? = nil, overlapVisibility: [Bool] = [],
        priorTabID: CGWindowID? = nil,
        notifications: NotificationCenter = NotificationCenter()
    ) async throws -> PollingFixture {
        let (pid, cgWindow, table) = (pid, cgWindow, tableAB)
        let reader = DisplayMovementReader(pid: pid, windowID: cgWindow, bounds: frameOnA)
        let cg = CGState(bounds: frameOnA)
        let allIDs = Set([cgWindow] + (priorTabID.map { [$0] } ?? []))
        let session = ObservationFixture()
        let callback = Mutex<(@Sendable (AXElementKey, String) -> Void)?>(nil)
        let observer = AppWindowObserver(pid: pid, makeSession: { _, receive in
            callback.withLock { $0 = receive }
            return session
        })
        let tracker = AppTracker(reader: reader, processProvider: DisplayAttributionFixedProcessProvider(),
            cgSnapshotProvider: {
                cg.fullCaptures.withLock { $0 += 1 }
                let bounds = cg.bounds.withLock { $0 }
                bulkGate?.waitIfArmed()
                return .init(allWindowIDs: allIDs, onScreenWindowIDs: [cgWindow], windowIDsByPID: [pid: allIDs],
                             alphaByWindowID: [:], boundsByWindowID: [cgWindow: bounds],
                             parentWindowIDs: [cgWindow: cg.parent.withLock { $0 }])
            }, captureOverlapSnapshot: { id in
                let attempt = cg.overlapReads.withLock { $0.append(id); return $0.count }
                let bounds = cg.bounds.withLock { $0 }
                let visible = !overlapVisibility.indices.contains(attempt - 1) || overlapVisibility[attempt - 1]
                let parent = cg.parent.withLock { $0 }
                if attempt == 1 { firstOverlapGate?.waitIfArmed() }
                if attempt == 2 { secondOverlapGate?.waitIfArmed() }
                return .init(allWindowIDs: [cgWindow], onScreenWindowIDs: visible ? [cgWindow] : [], windowIDsByPID: [pid: [cgWindow]],
                             alphaByWindowID: [:], boundsByWindowID: [cgWindow: bounds],
                             parentWindowIDs: [cgWindow: parent])
            }, onScreenWindowIDsProvider: { [cgWindow] }, cgSnapshotReuseEnabled: false,
            uptimeProvider: { 100 }, frontmostPIDProvider: { pid }, displayTableProvider: { table },
            workspaceNotifications: notifications)
        let id = WindowID(rawValue: "cgw-\(cgWindow)")
        var app = makeApp(displayUUID: "A")
        if let priorTabID { app.windowsByID[cgWindow]?.priorTabWindowNumbers = [priorTabID] }
        tracker.installFixtureForTesting(app)
        tracker.observeWindows(observer)
        for task in observer.pendingWorkForTesting { await task.value }
        tracker.scheduleEventReadForTesting(pid: pid, source: .initialEnumeration)
        await drainMovementWork(tracker)
        for task in observer.pendingWorkForTesting { await task.value }
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        XCTAssertEqual(tracker.snapshot.windows[id]?.displayUUID, "A")
        XCTAssertEqual(observer.windows.subscribedElement(cgWindowID: cgWindow).map { AXElementKey(e: $0.element) }, reader.element)
        return PollingFixture(tracker: tracker, observer: observer, reader: reader, receive: try XCTUnwrap(callback.withLock { $0 }),
                               cg: cg, id: id)
    }

    private func drainMovementWork(_ tracker: AppTracker) async {
        while !tracker.pendingInventoryWorkForTesting.isEmpty {
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
        }
    }

    private func waitForMovement(file: StaticString = #filePath, line: UInt = #line, _ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testMovingAcrossDisplaysChangesTheSignatureAndPublishes() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindow)")]?.displayUUID, "A")

        let changed = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnB, isMinimized: false)],
            readOutcome: .success
        )

        XCTAssertTrue(changed, "A cross-display move must publish the new seat location")
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindow)")]?.displayUUID, "B")
    }

    func testMovingWithinOneDisplayIsNotAChange() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        tracker.rebuildSnapshotForTesting()
        let before = tracker.snapshot

        let changed = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnAMoved, isMinimized: false)],
            readOutcome: .success
        )

        XCTAssertFalse(changed, "Movement within a display must avoid an inventory rebuild")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
        XCTAssertEqual(tracker.snapshot, before)
    }

    func testTwoTitleChangesPublishWhenTheirContentsCollideWithSignatureDelimiters() async {
        let (pid, firstID, initialBounds, secondBounds, table) = (pid, cgWindow, frameOnA, frameOnAMoved, tableAB)
        let secondID: CGWindowID = 92
        let secondToken = "tabgrp-5151-s2"
        let delimiters = ":0:0:A|\(secondID):\(secondToken):"
        var app = makeApp(displayUUID: "A")
        let firstElement = AXElementKey(e: AXUIElementCreateApplication(pid))
        let secondElement = AXElementKey(e: AXUIElementCreateApplication(pid + 1))
        app.windowsByID[cgWindow]?.title = "Alpha\(delimiters)Beta"
        app.windowsByID[cgWindow]?.actionTarget = WindowActionTarget(element: firstElement)
        app.windowsByID[secondID] = WindowEntry(cgWindowID: secondID, token: secondToken, title: "Gamma",
            bounds: frameOnAMoved, isMinimized: false, isFocused: false, everSeenVisible: true,
            displayUUID: "A", actionTarget: WindowActionTarget(element: secondElement))
        app.windowOrder.append(secondID)
        let titles = ["Alpha", "Beta\(delimiters)Gamma"]
        let reader = DisplayAttributionReader {
            .success([
                AXWindowSnapshot(pid: pid, cgWindowID: firstID, titleRead: .value(titles[0]), bounds: initialBounds,
                    role: kAXWindowRole as String, subrole: kAXStandardWindowSubrole as String, isMinimized: false,
                    isFocusedWindow: false, element: firstElement.e),
                AXWindowSnapshot(pid: pid, cgWindowID: secondID, titleRead: .value(titles[1]), bounds: secondBounds,
                    role: kAXWindowRole as String, subrole: kAXStandardWindowSubrole as String, isMinimized: false,
                    isFocusedWindow: false, element: secondElement.e)
            ])
        }
        let ids: Set<CGWindowID> = [firstID, secondID]
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids,
            windowIDsByPID: [pid: ids], alphaByWindowID: [:])
        let tracker = AppTracker(reader: reader, processProvider: DisplayAttributionFixedProcessProvider(),
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { ids }, frontmostPIDProvider: { nil },
            displayTableProvider: { table })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(app)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: ids)
        let initialTitles = ["Alpha\(delimiters)Beta", "Gamma"]
        var publications: [[String]] = []
        let subscription = tracker.snapshots.sink { snapshot in
            publications.append(snapshot.orderedWindowIDs.compactMap { snapshot.windows[$0]?.title })
        }
        defer { subscription.cancel() }
        tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
        await drainMovementWork(tracker)
        XCTAssertEqual(publications, [initialTitles, titles])
    }

    func testMinimizedSeatKeepsItsLastVisibleDisplay() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A", isMinimized: true))

        let changed = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnB, isMinimized: true)],
            readOutcome: .success
        )
        XCTAssertFalse(changed)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")

        let cgChanged = tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: frameOnB])
        )
        XCTAssertFalse(cgChanged)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
    }

    func testHiddenAppKeepsItsLastVisibleDisplay() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A", isHidden: true))

        let changed = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnB, isMinimized: false)],
            readOutcome: .success
        )
        XCTAssertFalse(changed)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
    }

    func testPeriodicCGPassMovesVisibleSeatsWithoutAnAXRead() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))

        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: frameOnAMoved])
        ))
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: frameOnB])
        ))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: frameOnB])
        ))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "B")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, frameOnA)
    }

    func testOnScreenPollPublishesTheNewMonitorWithoutAnAccessibilityNotification() throws {
        let tracker = makeTracker()
        defer { tracker.stop() }
        let id = WindowID(rawValue: "cgw-\(cgWindow)")
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        let windows = OnScreenWindowSnapshot(windows: [
            OnScreenWindow(windowID: cgWindow, pid: pid, layer: 0, bounds: frameOnB)
        ])
        let start = ContinuousClock.now

        for elapsed in [200, 400] {
            let time = start + .milliseconds(elapsed)
            let snapshot = windows.inventory(capturedAt: time, parents: { _ in [cgWindow: 0] })
            tracker.acceptOnScreenInventory(snapshot, capturedAt: time)
            XCTAssertEqual(tracker.snapshot.windows[id]?.displayUUID, elapsed == 200 ? "A" : "B")
        }
    }

    func testPeriodicFullscreenEvidenceWorksForAnArbitraryApplication() throws {
        let tracker = makeTracker()
        var game = makeApp(displayUUID: "A")
        game.windowsByID[cgWindow]?.confirmedCGDisplayBounds = frameOnA
        tracker.installFixtureForTesting(game)
        let fullFrame = try XCTUnwrap(tableAB.displays.first?.cgFrame)
        func sample(_ frame: CGRect, onScreen: Bool = true) -> AppTrackerCGWindowSnapshot {
            .init(allWindowIDs: [cgWindow], onScreenWindowIDs: onScreen ? [cgWindow] : [],
                  windowIDsByPID: [pid: [cgWindow]], alphaByWindowID: [cgWindow: 1],
                  boundsByWindowID: [cgWindow: frame], parentWindowIDs: [cgWindow: 0])
        }

        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: sample(fullFrame)))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        let id = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[id]?.borderlessFullscreenFrame, fullFrame)
        XCTAssertEqual(tracker.snapshot.windows[id]?.bounds, frameOnA)
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: sample(fullFrame)))
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: .failed))

        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: sample(frameOnA)))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        XCTAssertNil(tracker.snapshot.windows[id]?.borderlessFullscreenFrame)

        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: sample(fullFrame)))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: sample(fullFrame, onScreen: false)))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [])
        XCTAssertNil(tracker.snapshot.windows[id]?.borderlessFullscreenFrame)
    }

    func testEmptyOnScreenListRevokesCoverageButFailedCaptureDoesNot() throws {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let frame = try XCTUnwrap(tableAB.displays.first?.cgFrame)
        let root = AppTrackerCGWindowSnapshot(allWindowIDs: [cgWindow], onScreenWindowIDs: [cgWindow],
            windowIDsByPID: [pid: [cgWindow]], alphaByWindowID: [cgWindow: 1],
            boundsByWindowID: [cgWindow: frame], parentWindowIDs: [cgWindow: 0])
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: root))
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: .failed))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame, frame)
        let empty = AppTrackerCGWindowSnapshot(allWindowIDs: [], onScreenWindowIDs: [],
            windowIDsByPID: [:], alphaByWindowID: [:])
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: empty))
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame)
    }

    func testRearrangingDisplaysRejectsFullscreenEvidenceCapturedBeforeTheSwap() throws {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let a = tableAB.displays[0].cgFrame
        let b = tableAB.displays[1].cgFrame
        func capture(_ frame: CGRect) -> AppTrackerCGWindowSnapshot {
            CGWindowCapture.timedCapture {
                .init(allWindowIDs: [cgWindow], onScreenWindowIDs: [cgWindow],
                      windowIDsByPID: [pid: [cgWindow]], alphaByWindowID: [cgWindow: 1],
                      boundsByWindowID: [cgWindow: frame], parentWindowIDs: [cgWindow: 0])
            }
        }
        let old = capture(a)
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: old))
        tracker.updateDisplayTopology(WindowDisplayAttribution.Table(displays: [
            .init(uuid: "A", cgFrame: b), .init(uuid: "B", cgFrame: a)
        ], primaryUUID: "B"))
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame)
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: old, now: Date(),
            eligible: [makeSnapshot(bounds: a, isMinimized: false)], readOutcome: .success)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame)
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: capture(b)))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame, b)
        tracker.minimizeForTesting(pid: pid, cgWindowID: cgWindow)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.borderlessFullscreenFrame)
    }

    func testCrossDisplayMoveCanContinueWhileTheWindowSizeStabilizes() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let resized = CGRect(x: 1250, y: 120, width: 420, height: 300)
        let moved = resized.offsetBy(dx: 100, dy: 20)
        for frame in [frameOnB, resized] {
            XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
                cgSnapshot: cgSnapshot(bounds: [cgWindow: frame])))
        }
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: moved])))
        let window = tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]
        XCTAssertEqual(window?.displayUUID, "B")
        XCTAssertEqual(window?.confirmedCGDisplayBounds, moved)
    }

    func testATickDuringTheMinimizeAnimationDoesNotMoveTheSeat() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let midAnimation = CGRect(x: 1400, y: 500, width: 120, height: 90)

        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: midAnimation])
        ))
        _ = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnA, isMinimized: true)],
            readOutcome: .success
        )
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")

        _ = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnA, isMinimized: false)],
            readOutcome: .success
        )
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: midAnimation])
        ))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
    }

    func testUnusableCGTickBreaksTheSequenceOfDisplayEvidence() {
        for unusable in [cgSnapshot(), .failed] {
            let tracker = makeTracker()
            tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
            let moved = cgSnapshot(bounds: [cgWindow: frameOnB])
            XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
            XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: unusable))
            XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
            XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        }
    }

    func testUnknownCGBoundsLeaveTheKeyAlone() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: cgSnapshot()))
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(
            cgSnapshot: cgSnapshot(bounds: [cgWindow: CGRect(x: 9000, y: 9000, width: 10, height: 10)])
        ))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "A")
    }

    func testScreenParametersChangeReattributesFromStoredBounds() {
        let box = TableBox(tableAB)
        let tracker = makeTracker(tableProvider: { box.table })
        tracker.installFixtureForTesting(makeApp(bounds: frameOnB, displayUUID: "A"))
        tracker.rebuildSnapshotForTesting()

        box.table = WindowDisplayAttribution.Table(
            displays: [
                .init(uuid: "A", cgFrame: CGRect(x: 0, y: 0, width: 1000, height: 800)),
                .init(uuid: "C", cgFrame: CGRect(x: 1000, y: 0, width: 1000, height: 800)),
            ],
            primaryUUID: "A"
        )
        tracker.screenParametersChangedForTesting()

        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "C")
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindow)")]?.displayUUID, "C")
    }

    func testTopologyChangeRetainsAConfirmedCGDisplayMoveWithOldAXBounds() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let moved = cgSnapshot(bounds: [cgWindow: frameOnB])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        tracker.rebuildSnapshotForTesting()

        tracker.updateDisplayTopology(.init(displays: tableAB.displays + [
            .init(uuid: "C", cgFrame: CGRect(x: 2000, y: 0, width: 1000, height: 800))
        ], primaryUUID: "A"))

        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "B")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, frameOnA)

        tracker.updateDisplayTopology(.init(displays: [
            tableAB.displays[0],
            .init(uuid: "B-Reidentified", cgFrame: tableAB.displays[1].cgFrame)
        ], primaryUUID: "A"))
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "B-Reidentified")
    }

    func testStaleAXReadRetainsAConfirmedCGDisplayMoveForTheSameWindow() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let oldAX = makeSnapshot(bounds: frameOnA, isMinimized: false)
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [oldAX], readOutcome: .success)
        let moved = cgSnapshot(bounds: [cgWindow: frameOnB])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        tracker.rebuildSnapshotForTesting()

        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: moved, now: Date(),
            eligible: [oldAX], readOutcome: .success)
        tracker.updateDisplayTopology(.init(displays: [
            tableAB.displays[0],
            .init(uuid: "B-Reidentified", cgFrame: tableAB.displays[1].cgFrame)
        ], primaryUUID: "A"))

        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "B-Reidentified")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, frameOnA)
    }

    func testCGMovementWithinTheConfirmedDisplayUpdatesBoundsUsedByLaterTopology() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let moved = cgSnapshot(bounds: [cgWindow: frameOnB])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        tracker.rebuildSnapshotForTesting()

        let later = cgSnapshot(bounds: [cgWindow: CGRect(x: 1750, y: 100, width: 200, height: 400)])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: later))
        tracker.updateDisplayTopology(.init(displays: [
            tableAB.displays[0],
            .init(uuid: "B", cgFrame: CGRect(x: 1000, y: 0, width: 600, height: 800)),
            .init(uuid: "C", cgFrame: CGRect(x: 1600, y: 0, width: 400, height: 800))
        ], primaryUUID: "A"))

        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "C")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, frameOnA)
    }

    func testSameDisplayAXLocationDoesNotDiscardDifferentConfirmedCGBounds() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnA, isMinimized: false)], readOutcome: .success)
        let confirmed = cgSnapshot(bounds: [cgWindow: CGRect(x: 1750, y: 100, width: 200, height: 400)])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: confirmed))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: confirmed))
        tracker.rebuildSnapshotForTesting()
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: confirmed, now: Date(),
            eligible: [makeSnapshot(bounds: frameOnB, isMinimized: false)], readOutcome: .success)

        tracker.updateDisplayTopology(.init(displays: [
            tableAB.displays[0],
            .init(uuid: "B", cgFrame: CGRect(x: 1000, y: 0, width: 600, height: 800)),
            .init(uuid: "C", cgFrame: CGRect(x: 1600, y: 0, width: 400, height: 800))
        ], primaryUUID: "A"))

        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "C")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, frameOnB)
    }

    func testChangedAXLocationCanAdvanceBeyondConfirmedCGDisplayWhenCGIsUnavailable() {
        let table = WindowDisplayAttribution.Table(displays: tableAB.displays + [
            .init(uuid: "C", cgFrame: CGRect(x: 2000, y: 0, width: 1000, height: 800))
        ], primaryUUID: "A")
        let tracker = makeTracker(tableProvider: { table })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let oldAX = makeSnapshot(bounds: frameOnA, isMinimized: false)
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [oldAX], readOutcome: .success)
        let moved = cgSnapshot(bounds: [cgWindow: frameOnB])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))

        XCTAssertFalse(tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: .failed, now: Date(),
            eligible: [oldAX], readOutcome: .success))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "B")

        let newAX = makeSnapshot(bounds: CGRect(x: 2200, y: 100, width: 500, height: 400), isMinimized: false)
        XCTAssertTrue(tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: .failed, now: Date(),
            eligible: [newAX], readOutcome: .success))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "C")
    }

    func testNearMatchingAXFrameOnAdjacentDisplayDoesNotOverrideConfirmedCGMove() {
        let tracker = makeTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(displayUUID: "A"))
        let oldBounds = CGRect(x: 742, y: 100, width: 500, height: 400)
        let newBounds = oldBounds.offsetBy(dx: 16, dy: 0)
        let oldAX = makeSnapshot(bounds: oldBounds, isMinimized: false)
        tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [oldAX], readOutcome: .success)
        let moved = cgSnapshot(bounds: [cgWindow: newBounds])
        XCTAssertFalse(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        XCTAssertTrue(tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: moved))
        tracker.rebuildSnapshotForTesting()

        XCTAssertFalse(tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: moved, now: Date(),
            eligible: [oldAX], readOutcome: .success))
        tracker.rebuildSnapshotForTesting()

        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "B")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.bounds, oldBounds)
    }

    func testDisplayUUIDRetryReattributesExistingInventoryWithoutAnotherSystemNotification() {
        let incomplete = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A"],
            attributionTable: .init(displays: [tableAB.displays[0]], primaryUUID: "A"))
        let complete = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"],
            attributionTable: tableAB)
        let store = DisplayTopologyStore(initialSnapshot: incomplete)
        let tracker = makeTracker(tableProvider: { store.table })
        tracker.installFixtureForTesting(makeApp(bounds: frameOnB, displayUUID: nil))
        tracker.rebuildSnapshotForTesting()
        let windowID = WindowID(rawValue: "cgw-\(cgWindow)")
        let snapshot = MainActorFixture(incomplete)
        var retryCallbacks: [() -> Void] = []
        let orchestrator = TaskbarScreenOrchestrator(runtime: AppRuntime(tracker: tracker),
            stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()), displayTopologyStore: store,
            spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter()),
            topologySnapshotProvider: { snapshot.value }, startCoordinator: { _ in true },
            topologyRetryScheduler: { _, action in
                retryCallbacks.append(action)
                return DispatchWorkItem(block: action)
            }, windowAdjustmentEnabled: false)
        defer { orchestrator.stop() }
        orchestrator.start()
        XCTAssertNil(tracker.snapshot.windows[windowID]?.displayUUID)

        snapshot.value = complete
        XCTAssertEqual(retryCallbacks.count, 2)
        retryCallbacks.first?()

        XCTAssertEqual(orchestrator.units.map(\.key), ["A", "B"])
        XCTAssertEqual(tracker.snapshot.windows[windowID]?.displayUUID, "B")
    }

    func testNewSeatTakesItsDisplayFromTheAXFrame() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(AppEntry(
            pid: pid,
            bundleIdentifier: "com.example.fixture",
            appName: "Fixture",
            activationPolicy: .regular,
            executablePath: "/Applications/Fixture.app",
            windowsByID: [:],
            windowOrder: [],
            isHidden: false
        ))
        let changed = tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: cgSnapshot(), now: Date(),
            eligible: [makeSnapshot(bounds: frameOnB, isMinimized: false)],
            readOutcome: .success
        )
        XCTAssertTrue(changed)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.displayUUID, "B")
    }

    func testClosingLastWindowLeavesNoCardAndRetainsProcessObservation() {
        let tracker = makeTracker()
        tracker.installFixtureForTesting(makeApp(bounds: frameOnB, displayUUID: "B"))
        tracker.rebuildSnapshotForTesting()

        let empty = AppTrackerCGWindowSnapshot(allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:])
        XCTAssertTrue(tracker.reconcileFixtureForTesting(
            pid: pid, cgSnapshot: empty, now: Date(), eligible: [], readOutcome: .success
        ))
        tracker.rebuildSnapshotForTesting()
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertTrue(tracker.snapshot.orderedWindowIDs.isEmpty)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pid))


    }


    private final class TableBox {
        var table: WindowDisplayAttribution.Table
        init(_ table: WindowDisplayAttribution.Table) { self.table = table }
    }

    private func makeTracker(
        tableProvider: (@MainActor () -> WindowDisplayAttribution.Table)? = nil
    ) -> AppTracker {
        let table = tableAB
        return AppTracker(
            reader: DisplayAttributionReader(),
            processProvider: DisplayAttributionFixedProcessProvider(),
            displayTableProvider: tableProvider ?? { table }
        )
    }

    private func cgSnapshot(bounds: [CGWindowID: CGRect] = [:]) -> AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindow],
            onScreenWindowIDs: [cgWindow],
            windowIDsByPID: [pid: [cgWindow]],
            alphaByWindowID: [:],
            boundsByWindowID: bounds
        )
    }

    private func makeApp(
        bounds: CGRect? = nil,
        displayUUID: String?,
        isMinimized: Bool = false,
        isHidden: Bool = false,
        token: String? = nil,
        bundleIdentifier: String = "com.example.fixture"
    ) -> AppEntry {
        let seat = WindowEntry(
            cgWindowID: cgWindow,
            token: token ?? "tabgrp-\(pid)-s1",
            title: "Window",
            bounds: bounds ?? frameOnA,
            isMinimized: isMinimized,
            isFocused: false,
            everSeenVisible: true,
            displayUUID: displayUUID
        )
        return AppEntry(
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: "Fixture",
            activationPolicy: .regular,
            executablePath: "/Applications/Fixture.app",
            windowsByID: [cgWindow: seat],
            windowOrder: [cgWindow],
            isHidden: isHidden
        )
    }

    private func makeSnapshot(bounds: CGRect, isMinimized: Bool, cgWindowID: CGWindowID? = nil) -> AXWindowSnapshot {
        AXWindowSnapshot(
            pid: pid,
            cgWindowID: cgWindowID ?? cgWindow,
            titleRead: .value("Window"),
            bounds: bounds,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isMinimized: isMinimized,
            isFocusedWindow: false,
            element: AXUIElementCreateApplication(pid),
            isMinimizedRead: isMinimized
        )
    }
}

@MainActor
private final class DisplayMovementInventory: WindowInventoryTracking, DisplayTopologyUpdating {
    let tracker: AppTracker

    init(tracker: AppTracker) { self.tracker = tracker }
    var snapshots: AnyPublisher<DockSnapshot, Never> { tracker.snapshots }
    func start() {}
    func stop() {}
    func updateDisplayTopology(_ snapshot: ScreenTopologySnapshot) { tracker.updateDisplayTopology(snapshot) }
}

private final class DisplayMovementActions: WindowActionExecuting {
    let ids = Mutex<[WindowID]>([])

    func execute(_ request: PlatformActionRequest, snapshot: DockSnapshot, forcedMinimizedPrior: Bool,
                 cancellation: OperationCancellation, onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> Bool {
        if let id = request.windowID { ids.withLock { $0.append(id) } }
        return false
    }
}

private struct DisplayAttributionReader: AppTrackerWindowReading {
    var read: @Sendable () -> AXWindowReadResult = { .success([]) }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { read().windowsOrEmpty }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { read() }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult { read() }
}

private final class DisplayMovementReader: AppTrackerWindowReading, Sendable {
    let currentElement: Mutex<AXElementKey>
    var element: AXElementKey { currentElement.withLock { $0 } }
    let bounds: Mutex<CGRect>
    let title = Mutex("Window")
    let unread = Mutex(false)
    let reads = Mutex(0)
    let windowID: CGWindowID

    init(pid: pid_t, windowID: CGWindowID, bounds: CGRect) {
        currentElement = Mutex(AXElementKey(e: AXUIElementCreateApplication(pid)))
        self.windowID = windowID
        self.bounds = Mutex(bounds)
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { windowReadResult(forPID: pid).windowsOrEmpty }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult {
        reads.withLock { $0 += 1 }
        if unread.withLock({ $0 }) { return .unread(.cannotComplete) }
        return .success([.init(pid: pid, cgWindowID: windowID, titleRead: .value(title.withLock { $0 }), bounds: bounds.withLock { $0 },
                              role: kAXWindowRole, subrole: kAXStandardWindowSubrole, isMinimized: false,
                              isFocusedWindow: false, element: element.e, isMinimizedRead: false)])
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        windowReadResult(forPID: pid)
    }
}

private final class DisplayCaptureGate: Sendable {
    private let armed = Mutex(false)
    private let blocked = Mutex(false)
    private let timeout = Mutex(false)
    private let semaphore = DispatchSemaphore(value: 0)

    var isBlocked: Bool { blocked.withLock { $0 } }
    var timedOut: Bool { timeout.withLock { $0 } }

    func arm() { armed.withLock { $0 = true } }
    func open() { semaphore.signal() }

    func waitIfArmed() {
        guard armed.withLock({ armed in
            let wasArmed = armed
            armed = false
            return wasArmed
        }) else { return }
        blocked.withLock { $0 = true }
        if semaphore.wait(timeout: .now() + 8) == .timedOut { timeout.withLock { $0 = true } }
    }
}

private struct DisplayAttributionFixedProcessProvider: AppTrackerProcessProviding {
    func isAlive(pid: pid_t) -> Bool { true }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        ScanAdmissionDecision.ProcessIdentity(pid: pid, startTimeSec: 1, startTimeUsec: 2, bundleID: bundleID)
    }
}

extension AppTrackerDisplayAttributionTests {
    func testSettledMinimizeRestoreKeepsOneButtonWithoutTargetReads() async throws {
        try await exerciseMinimizeRestore(deliverOldPoll: false)
    }

    func testMinimizeRestoreInvalidatesAnEarlierPoll() async throws {
        try await exerciseMinimizeRestore(deliverOldPoll: true)
    }

    func testMinimizeAnimationCrossingToTheDockOnAnotherDisplayKeepsTheOriginalButton() async throws {
        try await exerciseMinimizeRestore(deliverOldPoll: false, animationFrames: [
            CGRect(x: 1080, y: 220, width: 500, height: 320),
            CGRect(x: 1720, y: 460, width: 250, height: 60)
        ])
    }

    private func exerciseMinimizeRestore(deliverOldPoll: Bool, animationFrames: [CGRect] = []) async throws {
        let fixture = try await makePollingFixture()
        let actions = DisplayMovementActions()
        let runtime = AppRuntime(tracker: DisplayMovementInventory(tracker: fixture.tracker), actionExecutor: actions)
        let layouts = [
            "A": SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
            "B": SpaceLayoutSnapshot(orderedSpaceIDs: [10], fullscreenSpaceIDs: [], currentSpaceID: 10)
        ]
        let membership = Mutex(1)
        let destinationReads = Mutex(0)
        let spaces = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.displayUUID == "B" }) { destinationReads.withLock { $0 += 1 } }
                let value = membership.withLock { $0 }
                let rows = Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([value])) })
                return .success(.init(memberships: rows, failures: []))
            })
        let screens = ScreenTopologySnapshot(
            physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"], attributionTable: tableAB)
        let topology = DisplayTopologyStore(initialSnapshot: screens)
        spaces.updateTopology(screens)
        let domain = "DeskMote.EarlyGeometry.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let ordering = StripOrderStore(defaults: defaults)
        let left = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let right = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenters = [("A", left), ("B", right)].map { display, view in
            TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: spaces,
                             displayUUID: display, backgroundMenu: { _, _ in },
                             contextMenuVisibilityChanged: { _ in })
        }
        let orderObservation = ordering.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                                       spaceSnapshots: spaces.$snapshot.eraseToAnyPublisher())
        runtime.start()
        spaces.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                     windowInvalidations: fixture.tracker.windowSpaceInvalidations)
        defer {
            spaces.stop()
            runtime.stop()
            fixture.tracker.stop()
            defaults.removePersistentDomain(forName: domain)
            orderObservation.cancel()
            withExtendedLifetime(presenters) {}
        }
        func leftHasButton() -> Bool { !left.taskbarContent.buttonViews.isEmpty }
        func rightHasButton() -> Bool { !right.taskbarContent.buttonViews.isEmpty }
        await waitForMovement { leftHasButton() && !rightHasButton() }
        let identity = try XCTUnwrap(StripItem.openWindows(from: runtime.snapshot).first?.spaceIdentity)

        let action = try XCTUnwrap(runtime.snapshot.windows[fixture.id]?.actionIdentity)
        for frame in animationFrames {
            poll(fixture.tracker, frame: frame)
            XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "A")
        }
        let beforeMinimizing = ContinuousClock.now
        if deliverOldPoll { poll(fixture.tracker, frame: frameOnB, at: beforeMinimizing) }
        let oldSnapshotTime = ContinuousClock.now
        fixture.receive(fixture.reader.element, kAXWindowMiniaturizedNotification)
        await waitForMovement {
            runtime.snapshot.windows[fixture.id]?.status == .minimized && leftHasButton() && !rightHasButton()
        }
        fixture.cg.bounds.withLock { $0 = frameOnA }
        fixture.receive(fixture.reader.element, kAXWindowDeminiaturizedNotification)
        await waitForMovement {
            runtime.snapshot.windows[fixture.id]?.status != .minimized && leftHasButton() && !rightHasButton()
        }
        if deliverOldPoll { poll(fixture.tracker, frame: frameOnB, at: oldSnapshotTime) }
        await drainMovementWork(fixture.tracker)
        for task in spaces.pendingWorkForTesting { await task.value }
        XCTAssertEqual(runtime.snapshot.windows[fixture.id]?.displayUUID, "A")
        XCTAssertEqual(runtime.snapshot.windows[fixture.id]?.actionIdentity, action)
        XCTAssertEqual(spaces.snapshot.memberships[identity], [1])
        XCTAssertEqual(destinationReads.withLock { $0 }, 0)
        XCTAssertTrue(fixture.cg.overlapReads.withLock { $0.isEmpty })
        right.taskbarContent.actions.close(action)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertTrue(actions.ids.withLock { $0.isEmpty })
        left.taskbarContent.actions.close(action)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(actions.ids.withLock { $0 }, [fixture.id])
        XCTAssertNil(left.attachedWindow)
        XCTAssertNil(right.attachedWindow)
    }
}

extension AppTrackerDisplayAttributionTests {
    func testPollingKeepsAlternateButtonButRejectsActionsUntilTheCrossingIsConfirmed() async throws {
        let overlap = CGRect(x: 650, y: 150, width: 500, height: 400)
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        fixture.cg.bounds.withLock { $0 = overlap }
        let initial = CGWindowCapture.timedCapture { self.rootFrame(overlap) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: initial) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        let projection = OverlapProjection(fixture: fixture, table: tableAB)
        defer { projection.stop() }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        let button = try XCTUnwrap(projection.views[1].taskbarContent.buttonViews.values.first)
        let target = try XCTUnwrap(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity)
        let identity = try XCTUnwrap(WindowSpaceIdentity(target))
        let priorReads = projection.membershipReads.count.withLock { $0 }

        fixture.cg.bounds.withLock { $0 = frameOnB }
        poll(fixture.tracker, frame: frameOnB)
        XCTAssertNil(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        await waitForMovement { projection.membershipReads.count.withLock { $0 } > priorReads }
        while !projection.spaces.pendingWorkForTesting.isEmpty {
            for task in projection.spaces.pendingWorkForTesting { await task.value }
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }

        XCTAssertEqual(projection.buttonIDs, [[], [fixture.id.rawValue]])
        XCTAssertTrue(projection.views[1].taskbarContent.buttonViews.values.first === button)
        await projection.close(target, on: 1)
        XCTAssertTrue(projection.actions.ids.withLock { $0.isEmpty })

        poll(fixture.tracker, frame: frameOnB)
        await drainMovementWork(fixture.tracker)
        await waitForMovement {
            projection.runtime.snapshot.windows[fixture.id]?.displayUUID == "B"
                && projection.spaces.snapshot.matchesExternalDisplay(identity, displayUUID: "B")
                && projection.spaces.snapshot.memberships[identity] == [10]
                && projection.buttonIDs == [[], [fixture.id.rawValue]]
        }
        XCTAssertTrue(projection.views[1].taskbarContent.buttonViews.values.first === button)
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])
    }

    func testPollingRemovesRetainedButtonWhenGeometryNoLongerOverlaps() async throws {
        let overlap = CGRect(x: 650, y: 150, width: 500, height: 400)
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        poll(fixture.tracker, frame: overlap)
        let projection = OverlapProjection(fixture: fixture, table: tableAB)
        defer { projection.stop() }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }

        projection.membershipReads.returnsRows.withLock { $0 = false }
        poll(fixture.tracker, frame: frameOnAMoved)
        await waitForMovement { projection.buttonIDs == [[], []] }
        XCTAssertEqual(projection.runtime.snapshot.windows[fixture.id]?.displayUUID, "A")
    }

    func testPollingTheNativeTabReturnRoutesTheButtonAndRejectsFormerPanelActions() async throws {
        let overlap = CGRect(x: 650, y: 150, width: 500, height: 400)
        let fixture = try await makePollingFixture(priorTabID: cgWindow + 1)
        let projection = OverlapProjection(fixture: fixture, table: tableAB)
        defer { projection.stop(); fixture.tracker.stop() }
        await waitForMovement { projection.hasInitialMembership }
        XCTAssertEqual(projection.buttonIDs, [[], []])
        let target = try XCTUnwrap(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity)
        let before = projection.membershipReads.count.withLock { $0 }

        poll(fixture.tracker, frame: frameOnB)
        poll(fixture.tracker, frame: overlap)
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        XCTAssertTrue(fixture.cg.overlapReads.withLock { $0.isEmpty })
        XCTAssertEqual(projection.runtime.snapshot.windows[fixture.id]?.displayUUID, "A")
        XCTAssertEqual(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity, target)
        XCTAssertGreaterThan(projection.membershipReads.count.withLock { $0 }, before)
        await projection.close(target, on: 0)
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])

        let clear = CGWindowCapture.timedCapture { self.rootFrame(self.frameOnAMoved) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: clear) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        await waitForMovement { projection.buttonIDs == [[], []] }
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])
        XCTAssertTrue(projection.views.allSatisfy { $0.attachedWindow == nil })
    }

    func testRestoreRequiresFreshOverlapAfterDelayedVisibilityAndAnotherMinimize() async throws {
        let secondRead = DisplayCaptureGate()
        let overlap = CGRect(x: 650, y: 150, width: 500, height: 400)
        let fixture = try await makePollingFixture(secondOverlapGate: secondRead, overlapVisibility: [false, true])
        defer { secondRead.open(); fixture.tracker.stop() }
        fixture.cg.bounds.withLock { $0 = overlap }
        let seed = CGWindowCapture.timedCapture { self.rootFrame(overlap) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: seed) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        let projection = OverlapProjection(fixture: fixture, table: tableAB)
        defer { projection.stop() }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        let target = try XCTUnwrap(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity)
        fixture.receive(fixture.reader.element, kAXWindowMiniaturizedNotification)
        await waitForMovement { projection.runtime.snapshot.windows[fixture.id]?.status == .minimized }

        secondRead.arm()
        fixture.receive(fixture.reader.element, kAXWindowDeminiaturizedNotification)
        await waitForMovement { secondRead.isBlocked && projection.buttonIDs == [[], []] }
        await projection.close(target, on: 1)
        XCTAssertTrue(projection.actions.ids.withLock { $0.isEmpty })
        fixture.receive(fixture.reader.element, kAXWindowMiniaturizedNotification)
        await waitForMovement { projection.runtime.snapshot.windows[fixture.id]?.status == .minimized }
        secondRead.open()
        await drainMovementWork(fixture.tracker)

        XCTAssertNil(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        fixture.receive(fixture.reader.element, kAXWindowDeminiaturizedNotification)
        await waitForMovement {
            projection.runtime.snapshot.windows[fixture.id]?.status != .minimized
                && fixture.cg.overlapReads.withLock { $0.count == 3 }
                && projection.buttonIDs == [[], [fixture.id.rawValue]]
        }
        await drainMovementWork(fixture.tracker)
        let identity = try XCTUnwrap(WindowSpaceIdentity(target))
        await waitForMovement {
            guard let overlap = projection.runtime.snapshot.windows[fixture.id]?.displayOverlap else { return false }
            return projection.spaces.snapshot.alternateDisplay(for: identity, owner: "A", overlap: overlap,
                                                               attachedDisplays: ["A", "B"]) == "B"
        }
        XCTAssertEqual(fixture.cg.overlapReads.withLock { $0 }, [cgWindow, cgWindow, cgWindow])
        XCTAssertEqual(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity, target)
        await projection.close(target, on: 0)
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])
        XCTAssertFalse(secondRead.timedOut)
    }

    private func rootFrame(_ bounds: CGRect) -> AppTrackerCGWindowSnapshot {
        .init(allWindowIDs: [cgWindow], onScreenWindowIDs: [cgWindow], windowIDsByPID: [pid: [cgWindow]],
              alphaByWindowID: [:], boundsByWindowID: [cgWindow: bounds], parentWindowIDs: [cgWindow: 0])
    }

    private func poll(_ tracker: AppTracker, frame: CGRect, at capturedAt: ContinuousClock.Instant = .now,
                      parent: CGWindowID = 0) {
        let windows = OnScreenWindowSnapshot(windows: [
            OnScreenWindow(windowID: cgWindow, pid: pid, layer: 0, bounds: frame)
        ])
        let snapshot = windows.inventory(capturedAt: capturedAt, parents: { _ in [cgWindow: parent] })
        tracker.acceptOnScreenInventory(snapshot, capturedAt: capturedAt)
    }

    private final class ProjectionMembershipReads: Sendable {
        let count = Mutex(0)
        let rightSpace = Mutex(10)
        let returnsRows = Mutex(true)
    }

    @MainActor
    private final class OverlapProjection {
        let runtime: AppRuntime
        let actions = DisplayMovementActions()
        let membershipReads = ProjectionMembershipReads()
        let spaces: TaskbarSpaceStore
        let topology: DisplayTopologyStore
        let views = (0..<2).map { _ in TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32)) }
        let presenters: [TaskbarPresenter]

        init(fixture: PollingFixture, table: WindowDisplayAttribution.Table,
             notifications: NotificationCenter = NotificationCenter()) {
            let membershipReads = membershipReads
            runtime = AppRuntime(tracker: DisplayMovementInventory(tracker: fixture.tracker), actionExecutor: actions)
            spaces = TaskbarSpaceStore(notifications: notifications, readLayouts: {
                .success([
                    "A": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
                    "B": .init(orderedSpaceIDs: [10, 11], fullscreenSpaceIDs: [],
                               currentSpaceID: membershipReads.rightSpace.withLock { $0 })
                ])
            }, readMemberships: { requests, _, _ in
                membershipReads.count.withLock { $0 += requests.count }
                guard membershipReads.returnsRows.withLock({ $0 }) else {
                    return .success(.init(memberships: [:], failures: []))
                }
                let right = membershipReads.rightSpace.withLock { $0 }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [right]) }),
                                      failures: []))
            })
            let screens = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"],
                                                 attributionTable: table)
            spaces.updateTopology(screens)
            topology = DisplayTopologyStore(initialSnapshot: screens)
            let ordering = StripOrderStore(defaults: TaskbarMemoryDefaults())
            presenters = zip(["A", "B"], views).map { [runtime, spaces, topology] display, view in
                TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: spaces,
                                 displayUUID: display, backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in })
            }
            runtime.start()
            spaces.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                         windowInvalidations: fixture.tracker.windowSpaceInvalidations)
        }

        var hasInitialMembership: Bool { spaces.snapshot.memberships.values.contains([10]) }
        var buttonIDs: [[String]] {
            views.map { $0.taskbarContent.groups.flatMap(\.windows).map(\.item.actionWindowID) }
        }

        func close(_ target: WindowActionIdentity, on index: Int) async {
            views[index].taskbarContent.actions.close(target)
            for task in runtime.pendingActionsForTesting { await task.value }
        }

        func stop() {
            spaces.stop()
            runtime.stop()
        }
    }
}

extension AppTrackerDisplayAttributionTests {
    func testEarlierNativeChildEvidenceCannotRetireARootConfirmedByPolling() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        let target = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity)
        let child = CGWindowCapture.timedCapture {
            .init(allWindowIDs: [cgWindow], onScreenWindowIDs: [cgWindow], windowIDsByPID: [pid: [cgWindow]],
                  alphaByWindowID: [:], boundsByWindowID: [cgWindow: frameOnAMoved],
                  parentWindowIDs: [cgWindow: cgWindow + 1])
        }
        let later = ContinuousClock.now
        poll(fixture.tracker, frame: frameOnAMoved, at: later)
        XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.lastExactCGFrame?.capturedAt,
                       later)
        XCTAssertFalse(fixture.tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: child, now: Date(), eligible: [],
                                                                 readOutcome: .unread))
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity, target)
    }

    func testEarlierEmptyInventoryCannotRetireARootConfirmedByPolling() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        let target = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity)
        let stale = CGWindowCapture.timedCapture {
            .init(allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:])
        }

        poll(fixture.tracker, frame: frameOnAMoved)
        _ = fixture.tracker.reconcileFixtureForTesting(pid: pid, cgSnapshot: stale, now: Date(), eligible: [],
                                                             readOutcome: .success, rawAXCgIDs: [])

        XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: pid)?.windowOrder, [cgWindow])
        XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.actionTarget?.id,
                       target.targetID)
    }

    func testStationaryOverlapRevalidatesAfterSpaceAndTopologyChangesAndStaysQuietOnTitles() async throws {
        let notifications = NotificationCenter()
        let currentCapture = DisplayCaptureGate()
        let frame = CGRect(x: 650, y: 150, width: 500, height: 400)
        let fixture = try await makePollingFixture(firstOverlapGate: currentCapture, notifications: notifications)
        fixture.tracker.subscribeWorkspaceNotifications()
        defer { currentCapture.open(); fixture.tracker.stop() }
        fixture.cg.bounds.withLock { $0 = frame }
        let seed = CGWindowCapture.timedCapture { self.rootFrame(frame) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: seed) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        let projection = OverlapProjection(fixture: fixture, table: tableAB, notifications: notifications)
        defer { projection.stop() }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        let initialProof = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        let target = try XCTUnwrap(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity)
        let membershipReads = projection.membershipReads.count.withLock { $0 }
        let fullCaptures = fixture.cg.fullCaptures.withLock { $0 }
        let repeated = CGWindowCapture.timedCapture { self.rootFrame(frame) }
        XCTAssertFalse(fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: repeated))
        fixture.reader.title.withLock { $0 = "New title" }
        fixture.receive(fixture.reader.element, kAXTitleChangedNotification)
        await waitForMovement { projection.runtime.snapshot.windows[fixture.id]?.title == "New title" }
        await drainMovementWork(fixture.tracker)
        XCTAssertEqual(projection.membershipReads.count.withLock { $0 }, membershipReads)
        XCTAssertEqual(fixture.cg.fullCaptures.withLock { $0 }, fullCaptures + 1)
        XCTAssertTrue(fixture.cg.overlapReads.withLock { $0.isEmpty })
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap, initialProof)
        XCTAssertEqual(projection.buttonIDs, [[], [fixture.id.rawValue]])

        let heldOldFull = CGWindowCapture.timedCapture { self.rootFrame(frame) }
        currentCapture.arm()
        projection.membershipReads.rightSpace.withLock { $0 = 11 }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitForMovement { currentCapture.isBlocked && projection.buttonIDs == [[], []] }
        XCTAssertFalse(fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: heldOldFull))
        XCTAssertNil(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        await projection.close(target, on: 1)
        XCTAssertTrue(projection.actions.ids.withLock { $0.isEmpty })

        currentCapture.open()
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        let spaceProof = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        XCTAssertNotEqual(spaceProof, initialProof)
        XCTAssertEqual(fixture.cg.overlapReads.withLock { $0 }, [cgWindow])

        let changedTable = WindowDisplayAttribution.Table(displays: [
            tableAB.displays[0],
            .init(uuid: "B", cgFrame: CGRect(x: 1010, y: 0, width: 1000, height: 800))
        ], primaryUUID: "A")
        fixture.tracker.updateDisplayTopology(changedTable)
        projection.spaces.updateTopology(.init(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["A", "B"],
                                               attributionTable: changedTable))
        XCTAssertNil(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        await waitForMovement {
            fixture.cg.overlapReads.withLock { $0.count == 2 } && projection.buttonIDs == [[], [fixture.id.rawValue]]
        }
        await drainMovementWork(fixture.tracker)
        XCTAssertNotEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap, spaceProof)
        await projection.close(target, on: 0)
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])
        XCTAssertFalse(currentCapture.timedOut)
    }
}

extension AppTrackerDisplayAttributionTests {
    func testPollingConfirmsNativeTabTransferWhileAnUnrelatedSiblingMinimizes() async throws {
        let sibling = cgWindow + 2
        let fixture = try await makePollingFixture(priorTabID: cgWindow + 1)
        defer { fixture.tracker.stop() }
        let target = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity)
        poll(fixture.tracker, frame: frameOnB)

        var app = try XCTUnwrap(fixture.tracker.fixtureAppForTesting(pid: pid))
        app.windowOrder.append(sibling)
        app.windowsByID[sibling] = WindowEntry(cgWindowID: sibling, token: "sibling", title: "Sibling",
            bounds: frameOnA, isMinimized: false, isFocused: false, displayUUID: "A")
        fixture.tracker.installFixtureForTesting(app)
        fixture.tracker.minimizeForTesting(pid: pid, cgWindowID: sibling)
        poll(fixture.tracker, frame: frameOnB)
        await drainMovementWork(fixture.tracker)

        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayUUID, "B")
        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity, target)
        XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: pid)?.windowsByID[sibling]?.isMinimized, true)
        XCTAssertTrue(fixture.cg.overlapReads.withLock { $0.isEmpty })
    }
}

extension AppTrackerDisplayAttributionTests {
    func testHeldOlderAXBindingCannotDisplaceANewerExactRoot() async throws {
        let bulk = DisplayCaptureGate()
        let fixture = try await makePollingFixture(bulkGate: bulk)
        defer { bulk.open(); fixture.tracker.stop() }
        let currentElement = fixture.reader.element
        let current = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity)
        let olderElement = AXElementKey(e: AXUIElementCreateApplication(pid + 3))
        fixture.reader.currentElement.withLock { $0 = olderElement }
        bulk.arm()
        fixture.receive(currentElement, kAXTitleChangedNotification)
        await waitForMovement { bulk.isBlocked }

        let later = ContinuousClock.now
        poll(fixture.tracker, frame: frameOnAMoved, at: later)
        XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: pid)?.windowsByID[cgWindow]?.lastExactCGFrame?.capturedAt,
                       later)
        bulk.open()
        await drainMovementWork(fixture.tracker)

        XCTAssertEqual(fixture.tracker.snapshot.windows[fixture.id]?.actionIdentity, current)
        let subscribed = fixture.observer.windows.subscribedElement(cgWindowID: cgWindow).map { AXElementKey(e: $0.element) }
        XCTAssertEqual(subscribed, currentElement)
        XCTAssertFalse(bulk.timedOut)
    }
}

extension AppTrackerDisplayAttributionTests {
    func testStationaryAlternateRouteReturnsWhenAnUnidentifiedDisplayDisconnects() async throws {
        let fixture = try await makePollingFixture()
        defer { fixture.tracker.stop() }
        let frame = CGRect(x: 650, y: 150, width: 500, height: 400)
        fixture.cg.bounds.withLock { $0 = frame }
        let projection = OverlapProjection(fixture: fixture, table: tableAB)
        defer { projection.stop() }

        func applyTopology(physicalDisplays: Int) {
            let snapshot = ScreenTopologySnapshot(physicalDisplayCount: physicalDisplays, identifiedDisplayUUIDs: ["A", "B"],
                                                   attributionTable: tableAB)
            projection.spaces.updateTopology(snapshot)
            projection.topology.apply(snapshot)
            projection.runtime.updateDisplayTopology(snapshot)
        }

        applyTopology(physicalDisplays: 2)
        let seed = CGWindowCapture.timedCapture { self.rootFrame(frame) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: seed) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        let initialProof = try XCTUnwrap(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap)
        let target = try XCTUnwrap(projection.runtime.snapshot.windows[fixture.id]?.actionIdentity)

        applyTopology(physicalDisplays: 3)
        await waitForMovement { projection.buttonIDs == [[], []] }
        await projection.close(target, on: 1)
        XCTAssertTrue(projection.actions.ids.withLock { $0.isEmpty })

        applyTopology(physicalDisplays: 2)
        await drainMovementWork(fixture.tracker)
        let identical = CGWindowCapture.timedCapture { self.rootFrame(frame) }
        if fixture.tracker.refreshDisplayAttributionFromCGForTesting(cgSnapshot: identical) {
            fixture.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [cgWindow])
        }
        await waitForMovement { projection.buttonIDs == [[], [fixture.id.rawValue]] }
        XCTAssertNotEqual(fixture.tracker.snapshot.windows[fixture.id]?.displayOverlap, initialProof)
        await projection.close(target, on: 0)
        await projection.close(target, on: 1)
        XCTAssertEqual(projection.actions.ids.withLock { $0 }, [fixture.id])
    }
}
