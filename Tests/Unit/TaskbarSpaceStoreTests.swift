import AppKit
import ApplicationServices
import Combine
import Synchronization
import XCTest

@MainActor
private final class SpaceInventory: WindowInventoryTracking {
    let values: CurrentValueSubject<DockSnapshot, Never>
    var snapshots: AnyPublisher<DockSnapshot, Never> { values.eraseToAnyPublisher() }
    init(_ snapshot: DockSnapshot) { values = CurrentValueSubject(snapshot) }
    func start() {}
    func stop() {}
}

private final class SpaceActionRecorder: WindowActionExecuting {
    let calls = Mutex<[WindowID]>([])

    func execute(_ request: PlatformActionRequest, snapshot: DockSnapshot, forcedMinimizedPrior: Bool,
                 cancellation: OperationCancellation, onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> Bool {
        if let id = request.windowID { calls.withLock { $0.append(id) } }
        return false
    }
}

private final class SpaceBlockedAction: WindowActionExecuting {
    let token = Mutex<OperationCancellation?>(nil)
    let release = DispatchSemaphore(value: 0)

    func execute(_ request: PlatformActionRequest, snapshot: DockSnapshot, forcedMinimizedPrior: Bool,
                 cancellation: OperationCancellation, onHandoffTarget: (@Sendable (WindowID) -> Void)?) -> Bool {
        token.withLock { $0 = cancellation }
        _ = release.wait(timeout: .now() + 3)
        return !cancellation.isCancelled
    }
}

@MainActor
private final class VisibleUtilitySpaceWindow: NSWindow {
    var activeSpace = true
    var minimized = false

    override var isVisible: Bool { !minimized }
    override var isMiniaturized: Bool { minimized }
    override var isOnActiveSpace: Bool { activeSpace }
    override var screen: NSScreen? { nil }
    override var windowNumber: Int { 749 }
}

private final class HeldStampMembership: Sendable {
    let window: CGWindowID
    let membership: Set<Int>
    let entered = Mutex(false)
    let timedOut = Mutex(false)
    let release = DispatchSemaphore(value: 0)

    init(window: CGWindowID, membership: Set<Int>) {
        self.window = window
        self.membership = membership
    }

    func wait() {
        entered.withLock { $0 = true }
        if release.wait(timeout: .now() + 4) == .timedOut {
            timedOut.withLock { $0 = true }
        }
    }
}

private final class StampMembershipReader: Sendable {
    let next = Mutex<HeldStampMembership?>(nil)

    func sample(_ requests: [WindowSpaceRequest]) -> SpaceMembershipRead {
        let reading = next.withLock { pending -> HeldStampMembership? in
            guard let read = pending, requests.contains(where: { $0.identity.windowID == read.window }) else {
                return nil
            }
            pending = nil
            return read
        }
        reading?.wait()
        let memberships = requests.map { request in
            let spaces: Set<Int>
            if let reading, request.identity.windowID == reading.window { spaces = reading.membership }
            else { spaces = request.displayUUID == "right" ? [10] : [1] }
            return (request.identity, spaces)
        }
        return SpaceMembershipRead(memberships: Dictionary(uniqueKeysWithValues: memberships), failures: [])
    }
}

@MainActor
private final class StampPanelFixture {
    final class Clock {
        var reads = 0
        var now: TimeInterval = 1
    }

    let clock: Clock
    let ordering: StripOrderStore
    private let orderObservation: AnyCancellable
    let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
    private let presenter: TaskbarPresenter
    private let domain: String
    private let defaults: UserDefaults

    init(runtime: AppRuntime, store: TaskbarSpaceStore, topology: DisplayTopologyStore, display: String?,
         applicationName: @escaping @MainActor (StripItem) -> String) throws {
        let domain = "DeskMote.StampPanelTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        self.domain = domain
        self.defaults = defaults
        let clock = Clock()
        self.clock = clock
        ordering = StripOrderStore(defaults: defaults, elapsed: {
            clock.reads += 1
            return clock.now
        })
        orderObservation = ordering.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                                   spaceSnapshots: store.$snapshot.eraseToAnyPublisher())
        presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: store,
                                     displayUUID: display, backgroundMenu: { _, _ in },
                                     contextMenuVisibilityChanged: { _ in }, applicationName: applicationName)
    }

    var windows: [TaskbarWindowPresentation] { view.taskbarContent.groups.flatMap(\.windows) }

    func stop() {
        orderObservation.cancel()
        defaults.removePersistentDomain(forName: domain)
    }
}

@MainActor
private final class StampRefreshFixture {
    let inventory: SpaceInventory
    let runtime: AppRuntime
    let store: TaskbarSpaceStore
    let panels: [StampPanelFixture]
    private let invalidations = PassthroughSubject<CGWindowID, Never>()
    private let membershipReader = StampMembershipReader()
    private var outstandingRead: HeldStampMembership?
    private(set) var snapshotBeforeInvalidation = WindowSpaceSnapshot()

    init(snapshot: DockSnapshot, twoDisplays: Bool = false,
         applicationName: @escaping @MainActor (StripItem) -> String = { _ in "Resolved fixture" }) throws {
        inventory = SpaceInventory(snapshot)
        runtime = AppRuntime(tracker: inventory, actionExecutor: SpaceActionRecorder())
        let left = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let right = SpaceLayoutSnapshot(orderedSpaceIDs: [10, 11], fullscreenSpaceIDs: [], currentSpaceID: 10)
        let layouts = twoDisplays ? ["left": left, "right": right] : ["left": left]
        let reader = membershipReader
        store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
                                 readMemberships: { requests, _, _ in .success(reader.sample(requests)) })
        let leftDisplay = WindowDisplayAttribution.Display(uuid: "left",
            cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let rightDisplay = WindowDisplayAttribution.Display(uuid: "right",
            cgFrame: CGRect(x: 800, y: 0, width: 800, height: 600))
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: layouts.count,
            identifiedDisplayUUIDs: layouts.keys.sorted(), attributionTable: .init(
                displays: twoDisplays ? [leftDisplay, rightDisplay] : [leftDisplay], primaryUUID: "left")))
        let displays: [String?] = twoDisplays ? ["left", "right"] : [nil]
        let runtime = self.runtime
        let store = self.store
        panels = try displays.map {
            try StampPanelFixture(runtime: runtime, store: store, topology: topology, display: $0,
                                  applicationName: applicationName)
        }
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                    utilityOnActiveSpace: { [weak runtime] id in runtime?.utilityWindowOnActiveSpace(id) },
                    windowInvalidations: invalidations.eraseToAnyPublisher())
    }

    func invalidate(_ identity: WindowSpaceIdentity, membership: Set<Int> = [1]) -> HeldStampMembership {
        let read = HeldStampMembership(window: identity.windowID, membership: membership)
        snapshotBeforeInvalidation = store.snapshot
        outstandingRead = read
        membershipReader.next.withLock { $0 = read }
        invalidations.send(identity.windowID)
        return read
    }

    func stop() {
        outstandingRead?.release.signal()
        for panel in panels { panel.stop() }
        store.stop()
        runtime.stop()
    }
}

@MainActor
final class TaskbarSpaceStoreTests: XCTestCase {
    func testHeightStampChangesDoNotPrepareEitherTaskbar() async throws {
        let (snapshot, identity) = try stampInventory()
        let fixture = try StampRefreshFixture(snapshot: snapshot, twoDisplays: true)
        defer { fixture.stop() }
        await settleStampFixture(fixture, identity: identity)
        let id = identity.itemID
        XCTAssertTrue(fixture.panels[0].windows.contains { $0.id == id })
        XCTAssertFalse(fixture.panels[1].windows.contains { $0.id == id })
        let initialReads = fixture.panels.map { $0.clock.reads }
        let same = fixture.invalidate(identity)
        await assertOnlyStampRemoved(fixture, identity: identity, read: same)
        XCTAssertEqual(fixture.panels.map { $0.clock.reads }, initialReads, "Removing a stamp prepared the panels")
        await finishStampRead(fixture, read: same)
        XCTAssertEqual(fixture.store.confirmedDesktopMembership(for: identity, on: "left"), true)
        XCTAssertEqual(fixture.panels.map { $0.clock.reads }, initialReads, "Renewing a stamp prepared the panels")

        let changed = fixture.invalidate(identity, membership: [2])
        await assertOnlyStampRemoved(fixture, identity: identity, read: changed)
        await finishStampRead(fixture, read: changed)
        XCTAssertEqual(fixture.store.confirmedDesktopMembership(for: identity, on: "left"), false)
        for (panel, initial) in zip(fixture.panels, initialReads) {
            XCTAssertGreaterThan(panel.clock.reads, initial)
            XCTAssertFalse(panel.windows.contains { $0.id == id })
        }
    }

    func testLateUtilityVisibilityRefreshesOnAnExternalHeightStampChange() async throws {
        let (snapshot, identity) = try stampInventory()
        let fixture = try StampRefreshFixture(snapshot: snapshot)
        defer { fixture.stop() }
        let window = VisibleUtilitySpaceWindow(contentRect: CGRect(x: 10, y: 10, width: 200, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Utility"
        fixture.runtime.registerUtilityWindow(window)
        await waitUntil { fixture.panels[0].windows.contains { $0.title == "Utility" } }
        await settleStampFixture(fixture, identity: identity)

        window.activeSpace = false
        let read = fixture.invalidate(identity)
        await assertOnlyStampRemoved(fixture, identity: identity, read: read)
        XCTAssertFalse(fixture.panels[0].windows.contains { $0.title == "Utility" })
        await finishStampRead(fixture, read: read)
    }

    func testExternalNameRecoveryRefreshesOnAnExternalHeightStampChange() async throws {
        var (snapshot, identity) = try stampInventory()
        let target = identity.actionIdentity.windowID
        snapshot.windows[target]?.title = ""
        let bundleID = try XCTUnwrap(snapshot.windows[target]?.bundleIdentifier)
        let name = Mutex(bundleID)
        let fixture = try StampRefreshFixture(snapshot: snapshot, applicationName: { item in
            item.id == identity.itemID ? name.withLock { $0 } : "Resolved other fixture"
        })
        defer { fixture.stop() }
        await settleStampFixture(fixture, identity: identity)
        func title() -> String? { fixture.panels[0].windows.first { $0.id == identity.itemID }?.title }
        XCTAssertEqual(title(), bundleID)

        name.withLock { $0 = "Recovered" }
        let recovery = fixture.invalidate(identity)
        await assertOnlyStampRemoved(fixture, identity: identity, read: recovery)
        XCTAssertEqual(title(), "Recovered")
        await finishStampRead(fixture, read: recovery)
        XCTAssertEqual(fixture.store.confirmedDesktopMembership(for: identity, on: "left"), true)

        name.withLock { $0 = "Renamed" }
        AppDisplayNameResolver.invalidateDisplayName(for: bundleID)
        let rename = fixture.invalidate(identity)
        await assertOnlyStampRemoved(fixture, identity: identity, read: rename)
        XCTAssertEqual(title(), "Renamed")
        await finishStampRead(fixture, read: rename)
    }

    func testExpiredOrderRankIsRemovedOnAnExternalHeightStampChange() async throws {
        var (snapshot, identity) = try stampInventory()
        let retired = try XCTUnwrap(snapshot.orderedWindowIDs.last)
        let fixture = try StampRefreshFixture(snapshot: snapshot)
        defer { fixture.stop() }
        let panel = fixture.panels[0]
        await settleStampFixture(fixture, identity: identity)
        XCTAssertTrue(panel.windows.contains { $0.id == retired.rawValue })
        snapshot.windows.removeValue(forKey: retired)
        snapshot.orderedWindowIDs.removeAll { $0 == retired }
        fixture.inventory.values.send(snapshot)
        await waitUntil { !panel.windows.contains { $0.id == retired.rawValue } }
        await settleStampFixture(fixture, identity: identity)
        XCTAssertTrue(panel.ordering.liveOrder.contains(retired.rawValue))

        panel.clock.now += 6
        let read = fixture.invalidate(identity)
        await assertOnlyStampRemoved(fixture, identity: identity, read: read)
        XCTAssertFalse(panel.ordering.liveOrder.contains(retired.rawValue))
        await finishStampRead(fixture, read: read)
    }

    private func stampInventory() throws -> (DockSnapshot, WindowSpaceIdentity) {
        var snapshot = inventory()
        let first = try XCTUnwrap(snapshot.orderedWindowIDs.first)
        snapshot.windows[first]?.isOnDesktop = true
        let record = try XCTUnwrap(snapshot.windows[first])
        return (snapshot, try XCTUnwrap(WindowSpaceIdentity(record.actionIdentity)))
    }

    private func settleStampFixture(_ fixture: StampRefreshFixture, identity: WindowSpaceIdentity) async {
        await waitUntil { fixture.store.confirmedDesktopMembership(for: identity, on: "left") == true }
        for task in fixture.store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        await flushSnapshotDelivery()
    }

    private func assertOnlyStampRemoved(_ fixture: StampRefreshFixture, identity: WindowSpaceIdentity,
                                        read: HeldStampMembership) async {
        var before = fixture.snapshotBeforeInvalidation
        XCTAssertNotNil(before.heightMembershipStamps[identity])
        await waitUntil { read.entered.withLock { $0 } }
        await flushSnapshotDelivery()
        var invalidated = fixture.store.snapshot
        XCTAssertNil(invalidated.heightMembershipStamps[identity])
        XCTAssertNil(fixture.store.confirmedDesktopMembership(for: identity, on: "left"))
        before.heightMembershipStamps = [:]
        invalidated.heightMembershipStamps = [:]
        XCTAssertEqual(before, invalidated)
    }

    private func finishStampRead(_ fixture: StampRefreshFixture, read: HeldStampMembership) async {
        read.release.signal()
        for task in fixture.store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        await flushSnapshotDelivery()
        XCTAssertFalse(read.timedOut.withLock { $0 })
    }

    func testCompatibilityNoticeIncludesAPIEventAndRevisionAndRecoversOnNextEvent() async {
        let center = NotificationCenter()
        let future = Mutex(true)
        let attempts = Mutex(0)
        let store = TaskbarSpaceStore(notifications: center, readLayouts: {
            attempts.withLock { $0 += 1 }
            if future.withLock({ $0 }) { return ManagedSpaceLayoutReader.read(majorVersion: 28) }
            return .success(["left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)])
        }, readMemberships: { _, _, _ in .success(.init(memberships: [:], failures: [])) })
        var notices: [(String, String)] = []
        store.onCompatibilityFailure = { notices.append(($0, $1)) }
        store.start(snapshots: Just(.empty).eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { notices.count == 1 }
        XCTAssertEqual(notices.first?.0, "SLSCopyManagedDisplaySpaces.untestedSystemVersion")
        XCTAssertTrue(notices.first?.1.contains("macOS.majorVersion") == true)
        XCTAssertTrue(notices.first?.1.contains("start, revision=0") == true)
        XCTAssertTrue(store.activeLayouts.isEmpty)

        let previous = attempts.withLock { $0 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { attempts.withLock { $0 } > previous }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(notices.count, 1)

        future.withLock { $0 = false }
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        await waitUntil { store.activeLayouts["left"]?.currentSpaceID == 1 && store.confirmedSpaceRevision == 1 }
        XCTAssertEqual(notices.count, 1)
    }

    func testWindowEventRefreshesOnlyItsMembershipWithoutAnIdlePoll() async {
        let inventory = SpaceInventory(inventory())
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let layoutReads = Mutex(0)
        let reads = Mutex<[[UInt32]]>([])
        let layout = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), pollInterval: 0.01, readLayouts: {
            layoutReads.withLock { $0 += 1 }
            return .success(["left": layout])
        }, readMemberships: { requests, _, _ in
            reads.withLock { $0.append(requests.map(\.identity.windowID)) }
            return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }), failures: []))
        })
        store.start(snapshots: inventory.snapshots, windowInvalidations: invalidations.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        for task in store.pendingWorkForTesting { await task.value }
        let initialLayoutReads = layoutReads.withLock { $0 }
        let initialReads = reads.withLock { $0.count }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(initialLayoutReads, layoutReads.withLock { $0 })
        XCTAssertEqual(initialReads, reads.withLock { $0.count })

        invalidations.send(2)
        await waitUntil { reads.withLock { $0.count == initialReads + 1 } }
        XCTAssertEqual(reads.withLock { $0.last }, [2])
        XCTAssertEqual(initialLayoutReads, layoutReads.withLock { $0 })
        XCTAssertEqual(store.snapshot.memberships.count, 2)
    }

    func testSplitReadWaitsForConfirmedMembershipAndWithholdsAnUnknownWindow() async throws {
        let inventory = SpaceInventory(inventory())
        let executor = SpaceActionRecorder()
        let runtime = AppRuntime(tracker: inventory, actionExecutor: executor)
        let entered = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let layout = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(["left": layout]) },
            readMemberships: { requests, _, _ in
                if !requests.isEmpty, entered.withLock({ started in
                    let first = !started
                    started = true
                    return first
                }) {
                    _ = release.wait(timeout: .now() + 5)
                }
                let confirmed = requests.filter { $0.identity.windowID == 1 }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: confirmed.map { ($0.identity, [1]) }),
                                      failures: []))
            })
        let domain = "DeskMote.SplitSpaceStartup.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .init(displays: [
                .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
            ], primaryUUID: "left")))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: store, displayUUID: "left", backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in })
        defer {
            release.signal()
            store.stop()
            runtime.stop()
            withExtendedLifetime(presenter) {}
        }
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        await waitUntil { entered.withLock { $0 } }
        await flushSnapshotDelivery()
        let first = WindowID(rawValue: "window-1")
        let unknown = WindowID(rawValue: "window-2")
        let firstTarget = try XCTUnwrap(runtime.snapshot.windows[first]?.actionIdentity)
        let unknownTarget = try XCTUnwrap(runtime.snapshot.windows[unknown]?.actionIdentity)
        XCTAssertEqual(store.activeLayouts["left"], layout)
        XCTAssertFalse(view.taskbarContent.canUseWindowActions())
        XCTAssertTrue(view.taskbarContent.groups.isEmpty)
        view.taskbarContent.actions.close(firstTarget)
        XCTAssertTrue(runtime.pendingActionsForTesting.isEmpty)

        release.signal()
        await waitUntil { view.taskbarContent.groups.flatMap(\.windows).map(\.id) == [first.rawValue] }
        XCTAssertTrue(view.taskbarContent.canUseWindowActions())
        view.taskbarContent.actions.close(unknownTarget)
        view.taskbarContent.actions.close(firstTarget)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [first])
    }

    func testConfirmedLayoutKeepsAnUnchangedDisplayActionableWhileChangedMembershipIsBlocked() async {
        var initial = inventory()
        initial.windows[WindowID(rawValue: "window-2")]?.displayUUID = "right"
        let identities = StripItem.openWindows(from: initial).compactMap(\.spaceIdentity)
        let left = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let right = SpaceLayoutSnapshot(orderedSpaceIDs: [3, 4], fullscreenSpaceIDs: [], currentSpaceID: 3)
        let layouts = Mutex(["left": left, "right": right])
        let notifications = NotificationCenter()
        let release = DispatchSemaphore(value: 0)
        let waiting = Mutex(false)
        let store = TaskbarSpaceStore(notifications: notifications, readLayouts: {
            .success(layouts.withLock { $0 })
        }, readMemberships: { requests, active, _ in
            if active["left"]?.currentSpaceID == 2 {
                waiting.withLock { $0 = true }
                _ = release.wait(timeout: .now() + 3)
            }
            return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, [$0.identity == identities.first ? 1 : 3])
            }), failures: []))
        })
        store.start(snapshots: Just(initial).eraseToAnyPublisher())
        defer { release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        let originalRevision = store.confirmedSpaceRevision
        XCTAssertTrue(store.canUseProjection(on: "right", renderedSpaceRevision: originalRevision))
        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2) }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { waiting.withLock { $0 } }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: originalRevision))
        XCTAssertTrue(store.canUseProjection(on: "right", renderedSpaceRevision: originalRevision))
        XCTAssertEqual(store.confirmedSpaceRevision, originalRevision)
    }

    func testReturningFrontmostWindowProducesAButtonWhenItsDesktopMembershipIsConfirmed() async throws {
        let inventory = SpaceInventory(.empty)
        let runtime = AppRuntime(tracker: inventory)
        let notifications = NotificationCenter()
        let desktop = Mutex(false)
        let store = TaskbarSpaceStore(read: { requests in
            let returned = desktop.withLock { $0 }
            return .init(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [2],
                                                 currentSpaceID: returned ? 1 : 2)],
                         memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }))
        }, notifications: notifications, pollInterval: 0)
        let domain = "DeskMote.DesktopReturn.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .empty))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: store, displayUUID: nil, backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in })
        let window = WindowRecord(id: WindowID(rawValue: "returned"), appID: AppID(rawValue: "test.editor"), pid: 42,
            bundleIdentifier: nil, title: "Returned document", bounds: CGRect(x: 20, y: 20, width: 500, height: 400),
            status: .active, cgWindowID: 912, isOnDesktop: true, displayUUID: "left")
        let returnSubscription = store.desktopReturns.sink { displays in
            guard displays == ["left"] else { return }
            inventory.values.send(.init(windows: [window.id: window], orderedWindowIDs: [window.id]))
        }
        defer {
            returnSubscription.cancel()
            store.stop()
            runtime.stop()
            withExtendedLifetime(presenter) {}
        }
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        XCTAssertTrue(view.taskbarContent.buttonViews.isEmpty)

        desktop.withLock { $0 = true }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { view.taskbarContent.buttonViews.values.contains { $0.title == "Returned document" } }
        XCTAssertTrue(view.taskbarContent.buttonViews.values.contains { $0.title == "Returned document" })
    }

    func testRegisteredWindowAdoptsNewSpaceWhenMinimizedBeforeLayoutCatchesUp() async throws {
        try await verifyRegisteredWindowAdoptsNewSpace(firstPostChangeMembership: 2)
    }

    func testRegisteredWindowKeepsAwaitingLayoutAfterAnInitiallyUnchangedCapture() async throws {
        try await verifyRegisteredWindowAdoptsNewSpace(firstPostChangeMembership: 1)
    }

    private func verifyRegisteredWindowAdoptsNewSpace(firstPostChangeMembership: Int) async throws {
        var record = WindowRecord(id: WindowID(rawValue: "utility"), appID: AppID(rawValue: "desk"), pid: 42,
            bundleIdentifier: nil, title: "Utility", bounds: nil, status: .active, isOnDesktop: true,
            displayUUID: "left", source: .utility(spaceWindowNumber: 749))
        let inventory = SpaceInventory(.init(windows: [record.id: record], orderedWindowIDs: [record.id]))
        let identity = try XCTUnwrap(StripItem(record: record).spaceIdentity)
        let notifications = NotificationCenter()
        let observation = Mutex((layout: 1, membership: 1))
        let layoutReads = Mutex(0)
        let store = TaskbarSpaceStore(notifications: notifications, readLayouts: {
            layoutReads.withLock { $0 += 1 }
            let layout = observation.withLock { $0.layout }
            return .success(["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: layout)])
        }, readMemberships: { requests, _, _ in
            let membership = observation.withLock { $0.membership }
            return .success(.init(
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [membership]) }),
                failures: []))
        })
        var activeSpace: Bool? = true
        store.start(snapshots: inventory.snapshots, utilityOnActiveSpace: { _ in activeSpace })
        defer { store.stop() }
        let filter = StripDisplayFilter(scope: "left", connectedUUIDs: ["left"], primaryUUID: "left")
        func visibleIDs() -> Set<String> {
            Set(TaskbarPresentation.visibleItems(StripItem.openWindows(from: inventory.values.value),
                filter: filter, spaces: store.snapshot, utilityOnPanelDisplay: { _ in true },
                utilityOnActiveSpace: { _ in activeSpace }).keys)
        }

        await waitUntil { store.snapshot.memberships[identity] == [1] }
        for task in store.pendingWorkForTesting { await task.value }
        let priorReads = layoutReads.withLock { $0 }
        observation.withLock { $0.membership = firstPostChangeMembership }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { layoutReads.withLock { $0 } > priorReads }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: 0))
        XCTAssertEqual(visibleIDs(), [identity.itemID])

        notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        await waitUntil { store.confirmedSpaceRevision == 1 }
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 1)
        XCTAssertEqual(store.snapshot.memberships[identity], [firstPostChangeMembership])
        XCTAssertEqual(visibleIDs(), [identity.itemID])

        if firstPostChangeMembership != 2 {
            observation.withLock { $0.membership = 2 }
            store.refresh()
            await waitUntil { store.snapshot.memberships[identity] == [2] }
            XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 1)
            XCTAssertEqual(visibleIDs(), [identity.itemID])
        }
        activeSpace = nil
        record.status = .minimized
        record.isOnDesktop = false
        inventory.values.send(.init(windows: [record.id: record], orderedWindowIDs: [record.id]))
        await flushSnapshotDelivery()
        for task in store.pendingWorkForTesting { await task.value }

        observation.withLock { $0.layout = 2 }
        store.refresh()
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        XCTAssertEqual(store.snapshot.memberships[identity], [2])
        XCTAssertEqual(visibleIDs(), [identity.itemID])
    }

    func testRegisteredWindowUsesLiveSpaceWhileWindowServerCatchesUp() async throws {
        let inventory = SpaceInventory(.empty)
        let runtime = AppRuntime(tracker: inventory)
        let notifications = NotificationCenter()
        let current = Mutex(1)
        let membership = Mutex(Set<Int>())
        let allowFirstMembership = DispatchSemaphore(value: 0)
        let firstMembership = Mutex(true)
        let allowSpaceChangeRead = DispatchSemaphore(value: 0)
        let delaySpaceChangeRead = Mutex(false)
        let store = TaskbarSpaceStore(read: { requests in
            if !requests.isEmpty && firstMembership.withLock({ pending in
                defer { pending = false }
                return pending
            }) {
                _ = allowFirstMembership.wait(timeout: .now() + 3)
            }
            if delaySpaceChangeRead.withLock({ delay in
                defer { delay = false }
                return delay
            }) {
                _ = allowSpaceChangeRead.wait(timeout: .now() + 3)
            }
            return WindowSpaceSnapshot(
                layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: current.withLock { $0 })],
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, membership.withLock { $0 }) })
            )
        }, notifications: notifications, pollInterval: 0)
        let domain = "DeskMote.UtilitySpaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .empty))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: store, displayUUID: nil, backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in })
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(), utilityOnActiveSpace: { [weak runtime] id in
            runtime?.utilityWindowOnActiveSpace(id)
        })
        defer { store.stop(); runtime.stop(); withExtendedLifetime(presenter) {} }
        await waitUntil { !store.snapshot.layouts.isEmpty }

        let window = VisibleUtilitySpaceWindow(contentRect: CGRect(x: 10, y: 10, width: 200, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Utility"
        runtime.registerUtilityWindow(window)
        await waitUntil { view.taskbarContent.groups.count == 1 }
        let item = try XCTUnwrap(StripItem.openWindows(from: runtime.snapshot).first)
        let identity = try XCTUnwrap(item.spaceIdentity)
        allowFirstMembership.signal()
        await waitUntil { store.snapshot.memberships[identity] == [] }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [item.id],
                       "An empty first membership read must keep the visible local button")

        window.minimized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        await waitUntil { runtime.snapshot.windows[item.actionIdentity.windowID]?.status == .minimized }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [item.id],
                       "A quick minimize must preserve the Space AppKit reported before an empty membership read")

        membership.withLock { $0 = [2] }
        store.refresh()
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [item.id],
                       "A stale read while parked must preserve the last observed Space")
        window.minimized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        await waitUntil { runtime.snapshot.windows[item.actionIdentity.windowID]?.status != .minimized }
        store.refresh()
        await waitUntil { store.snapshot.memberships[identity] == [2] }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [item.id],
                       "A stale membership must not hide a window AppKit sees on the active Space")

        window.activeSpace = false
        membership.withLock { $0 = [1] }
        current.withLock { $0 = 2 }
        delaySpaceChangeRead.withLock { $0 = true }
        notifications.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { view.taskbarContent.groups.isEmpty }
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 1,
                       "The AppKit projection must update before the WindowServer read returns")
        allowSpaceChangeRead.signal()
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        await flushSnapshotDelivery()
        XCTAssertTrue(view.taskbarContent.groups.isEmpty, "A visible window on another Space must be excluded")

        store.refresh()
        for task in store.pendingWorkForTesting { await task.value }
        window.minimized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        await waitUntil { runtime.snapshot.windows[item.actionIdentity.windowID]?.status == .minimized }
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertTrue(view.taskbarContent.groups.isEmpty)
        XCTAssertEqual(store.snapshot.memberships[identity], [1])
    }

    func testIconRecoveryRefreshesExistingButtonsWithoutAnInventoryChange() async throws {
        let fixture = SpaceInventory(inventory())
        let runtime = AppRuntime(tracker: fixture)
        let center = NotificationCenter()
        var resolved = false
        var rendered = false
        let icons = AppIconResolver(notifications: center, applicationURL: { _ in
            resolved ? URL(fileURLWithPath: "/fixture/Icon.app") : nil
        }, imageForFile: { _ in rendered = true; return NSImage(size: .init(width: 32, height: 32)) },
            fallbackImage: { NSImage(size: .init(width: 32, height: 32)) })
        let store = TaskbarSpaceStore(read: { requests in
            .init(layouts: ["left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)],
                  memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([1])) }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        let domain = "DeskMote.IconRecovery.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .empty))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: store, displayUUID: nil, backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in }, icons: icons)
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer { store.stop(); runtime.stop(); withExtendedLifetime(presenter) {} }
        await waitUntil { view.taskbarContent.buttonViews.count == 2 && store.snapshot.memberships.count == 2 }
        let button = try XCTUnwrap(view.taskbarContent.buttonViews.values.first)
        let originalImage = button.image
        let originalSnapshot = runtime.snapshot
        resolved = true
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        await waitUntil { rendered && button.image !== originalImage }
        XCTAssertEqual(runtime.snapshot, originalSnapshot)
        XCTAssertNil(view.window)
    }

    private func waitUntil(_ predicate: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(predicate())
    }

    private func reorderSecondBeforeFirst(_ ordering: StripOrderStore) {
        let items = StripItem.openWindows(from: inventory())
        ordering.reorderGroup(items[1].applicationKey, relativeTo: items[0].applicationKey,
                              after: false, current: items.map(\.id))
    }

    private func inventory() -> DockSnapshot {
        let records = (1...2).map { index in
            WindowRecord(id: WindowID(rawValue: "window-\(index)"), appID: AppID(rawValue: "app-\(index)"), pid: Int32(40 + index),
                bundleIdentifier: "test.space.\(index)", title: "Window \(index)", bounds: nil,
                status: .inactive, cgWindowID: UInt32(index), groupID: "window-\(index)", displayUUID: "left")
        }
        return DockSnapshot(windows: Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }), orderedWindowIDs: records.map(\.id))
    }

    func testSpaceNotificationsRefreshPresentationWithoutLosingInventoryOrManualOrder() async {
        let fixture = SpaceInventory(inventory())
        let runtime = AppRuntime(tracker: fixture)
        let center = NotificationCenter()
        let current = Mutex(1)
        let store = TaskbarSpaceStore(read: { requests in
            WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: current.withLock { $0 })],
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([Int($0.identity.windowID)])) }))
        }, notifications: center, pollInterval: 0)
        let domain = "DeskMote.SpaceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let ordering = StripOrderStore(defaults: defaults)
        let orderObservation = ordering.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                                       spaceSnapshots: store.$snapshot.eraseToAnyPublisher())
        defer { orderObservation.cancel() }
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let topology = DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .empty))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: ordering,
            topology: topology, spaces: store, displayUUID: nil,
            backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in })
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer { store.stop(); runtime.stop(); withExtendedLifetime(presenter) {} }
        await waitUntil { store.snapshot.memberships.count == 2 && view.taskbarContent.groups.flatMap(\.windows).map(\.id) == ["window-1"] }
        reorderSecondBeforeFirst(ordering)
        await waitUntil { ordering.liveOrder == ["window-2", "window-1"] }
        current.withLock { $0 = 2 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { view.taskbarContent.groups.flatMap(\.windows).map(\.id) == ["window-2"] }
        XCTAssertEqual(runtime.snapshot.windows.count, 2)
        XCTAssertEqual(ordering.liveOrder, ["window-2", "window-1"])
        current.withLock { $0 = 1 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { view.taskbarContent.groups.flatMap(\.windows).map(\.id) == ["window-1"] }
        XCTAssertEqual(ordering.liveOrder, ["window-2", "window-1"])
        XCTAssertNil(view.window)
    }

    func testSpaceChangeInvalidatesProjectionBeforeTheFirstKnownLayout() async throws {
        let initial = inventory()
        let item = try XCTUnwrap(StripItem.openWindows(from: initial).first)
        let identity = try XCTUnwrap(item.spaceIdentity)
        let center = NotificationCenter()
        let response = Mutex<WindowSpaceSnapshot?>(nil)
        let reads = Mutex(0)
        let store = TaskbarSpaceStore(read: { _ in
            reads.withLock { $0 += 1 }
            return response.withLock { $0 }
        }, notifications: center, pollInterval: 0)
        store.start(snapshots: Just(initial).eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { reads.withLock { $0 > 0 } }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertTrue(store.canUseProjection(on: "left", renderedSpaceRevision: 0))
        response.withLock { $0 = .init(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2)]) }
        store.refresh()
        await waitUntil { store.confirmedSpaceRevision == 1 }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: 0))
        XCTAssertFalse(store.snapshot.shows(identity, on: "left"))
    }

    func testPartialLayoutCannotAuthorizeActionsOnAPreviouslyKnownMissingDisplay() async throws {
        let initial = inventory()
        let identity = try XCTUnwrap(StripItem.openWindows(from: initial).first?.spaceIdentity)
        let left = SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)
        let right = SpaceLayoutSnapshot(orderedSpaceIDs: [10, 11], fullscreenSpaceIDs: [], currentSpaceID: 10)
        let response = Mutex(WindowSpaceSnapshot(layouts: ["left": left, "right": right], memberships: [identity: [11]]))
        let center = NotificationCenter()
        let store = TaskbarSpaceStore(read: { _ in response.withLock { $0 } }, notifications: center, pollInterval: 0)
        store.start(snapshots: Just(initial).eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships[identity] == [11] }
        XCTAssertFalse(store.snapshot.shows(identity, on: "right"))
        XCTAssertFalse(store.snapshot.shows(identity, on: "new-display"))
        XCTAssertFalse(store.canUseProjection(on: "new-display", renderedSpaceRevision: store.confirmedSpaceRevision))
        response.withLock { $0 = .init(layouts: ["left": left], memberships: [identity: [11]]) }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { store.confirmedSpaceRevision == 1 }
        XCTAssertFalse(store.snapshot.shows(identity, on: "right"))
        XCTAssertFalse(store.canUseProjection(on: "right", renderedSpaceRevision: store.confirmedSpaceRevision))
        XCTAssertTrue(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))
        let updatedRight = SpaceLayoutSnapshot(orderedSpaceIDs: [10, 11], fullscreenSpaceIDs: [], currentSpaceID: 11)
        response.withLock { $0 = .init(layouts: ["left": left, "right": updatedRight], memberships: [identity: [11]]) }
        store.refresh()
        await waitUntil { store.snapshot.shows(identity, on: "right") }
        XCTAssertTrue(store.canUseProjection(on: "right", renderedSpaceRevision: store.confirmedSpaceRevision))
    }

    func testFirstUnchangedLayoutAfterSpaceChangeCannotAuthoriseAStaleAction() async {
        let layouts = [
            WindowSpaceSnapshot(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)]),
            WindowSpaceSnapshot(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2)])
        ]
        let center = NotificationCenter()
        let index = Mutex(0)
        let reads = Mutex(0)
        let store = TaskbarSpaceStore(read: { _ in
            reads.withLock { $0 += 1 }
            return layouts[index.withLock { $0 }]
        }, notifications: center, pollInterval: 0)
        store.start(snapshots: Just(DockSnapshot.empty).eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 1 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        await waitUntil { reads.withLock { $0 >= 2 } }
        store.refresh()
        await waitUntil { reads.withLock { $0 >= 3 } }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: 0))
        index.withLock { $0 = 1 }
        store.refresh()
        await waitUntil { store.confirmedSpaceRevision == 1 }
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 2)
    }

    func testSpaceChangeCancelsAnAdmittedActionBeforeReadingUtilityVisibility() async throws {
        var source = inventory()
        let external = WindowID(rawValue: "window-1")
        let utility = WindowID(rawValue: "space-utility")
        source.windows[utility] = WindowRecord(id: utility, appID: AppID(rawValue: "utility"), pid: -51230,
            bundleIdentifier: nil, title: "Utility", bounds: nil, status: .inactive, cgWindowID: 3,
            displayUUID: "left", source: .utility(spaceWindowNumber: 3))
        source.orderedWindowIDs.append(utility)
        let target = try XCTUnwrap(source.windows[external]?.actionIdentity)
        let center = NotificationCenter()
        let executor = SpaceBlockedAction()
        let runtime = AppRuntime(tracker: SpaceInventory(source), actionExecutor: executor)
        let store = TaskbarSpaceStore(read: { requests in
            WindowSpaceSnapshot(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)],
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }))
        }, notifications: center, pollInterval: 0)
        var cancellationAtVisibility: Bool?
        var projectionAtVisibility: Bool?
        var checkingNotification = false
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(), utilityOnActiveSpace: { _ in
            if checkingNotification {
                cancellationAtVisibility = executor.token.withLock { $0?.isCancelled }
                projectionAtVisibility = store.canUseProjection(on: "left", renderedSpaceRevision: 0)
                executor.release.signal()
            }
            return true
        })
        defer { executor.release.signal(); store.stop(); runtime.stop() }
        await waitUntil { store.snapshot.memberships.count == 3 }
        runtime.trigger(.activate(external), expected: target, projectionInvalidations: store.activeSpaceChanges) {
            store.canUseProjection(on: "left", renderedSpaceRevision: 0)
        }
        await waitUntil { executor.token.withLock { $0 != nil } }
        checkingNotification = true
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        checkingNotification = false

        XCTAssertEqual(cancellationAtVisibility, true)
        XCTAssertEqual(projectionAtVisibility, false)
    }

    func testRestartRequiresAFreshLayoutBeforeAuthorizingAProjection() async {
        let entered = Mutex(0)
        let freshRead = DispatchSemaphore(value: 0)
        let unread = DispatchSemaphore(value: 0)
        let store = TaskbarSpaceStore(read: { _ in
            let call = entered.withLock { $0 += 1; return $0 }
            if call == 2 {
                _ = unread.wait(timeout: .now() + 3)
                return nil
            }
            if call == 3 { _ = freshRead.wait(timeout: .now() + 3) }
            return .init(layouts: ["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: call == 1 ? 1 : 2)])
        }, notifications: NotificationCenter(), pollInterval: 0)
        let source = Just(inventory()).eraseToAnyPublisher()
        defer { unread.signal(); freshRead.signal(); store.stop() }
        store.start(snapshots: source)
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 1 }
        let previous = store.confirmedSpaceRevision
        XCTAssertTrue(store.canUseProjection(on: "left", renderedSpaceRevision: previous))

        store.stop()
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: previous))
        store.start(snapshots: source)
        await waitUntil { entered.withLock { $0 == 2 } }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))
        unread.signal()
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))

        store.refresh()
        await waitUntil { entered.withLock { $0 == 3 } }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))
        freshRead.signal()
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: previous))
        XCTAssertTrue(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))
    }

    func testFallbackDesktopDoesNotRequireInventoryMembership() async {
        let center = NotificationCenter()
        let desktop = Mutex(1)
        let membershipRequests = Mutex(0)
        let store = TaskbarSpaceStore(notifications: center, readLayouts: {
            .success(["left": .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [],
                                    currentSpaceID: desktop.withLock { $0 })])
        }, readMemberships: { requests, _, _ in
            membershipRequests.withLock { $0 += requests.count }
            return .success(.init(memberships: [:], failures: []))
        })
        defer { store.stop() }
        store.start(snapshots: Just(inventory()).eraseToAnyPublisher())
        await waitUntil { store.activeLayouts["left"]?.currentSpaceID == 1 && membershipRequests.withLock { $0 } > 0 }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertTrue(store.snapshot.memberships.isEmpty)
        XCTAssertFalse(store.canUseProjection(on: "left", renderedSpaceRevision: store.confirmedSpaceRevision))
        XCTAssertEqual(store.heightFallbackDesktop(on: "left"), 1)

        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        XCTAssertNil(store.heightFallbackDesktop(on: "left"))
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertNil(store.heightFallbackDesktop(on: "left"))
        desktop.withLock { $0 = 2 }
        store.refresh()
        await waitUntil { store.activeLayouts["left"]?.currentSpaceID == 2 }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(store.heightFallbackDesktop(on: "left"), 2)
    }

    func testPartialReadAfterSpaceChangeCannotProjectOrActOnStaleMembership() async throws {
        let source = inventory()
        let first = WindowID(rawValue: "window-1")
        let second = WindowID(rawValue: "window-2")
        let firstTarget = try XCTUnwrap(source.windows[first]?.actionIdentity)
        let secondTarget = try XCTUnwrap(source.windows[second]?.actionIdentity)
        let executor = SpaceActionRecorder()
        let runtime = AppRuntime(tracker: SpaceInventory(source), actionExecutor: executor)
        let center = NotificationCenter()
        let phase = Mutex(0)
        let store = TaskbarSpaceStore(read: { requests in
            let step = phase.withLock { $0 }
            return WindowSpaceObservation.capture(requests, cancellation: OperationCancellation(), layouts: {
                guard step != 1 else { return nil }
                let current = step == 0 ? 1 : step == 2 ? 2 : 3
                return ["left": .init(orderedSpaceIDs: [1, 2, 3], fullscreenSpaceIDs: [], currentSpaceID: current)]
            }, membership: { id in
                if id == 2 || step == 0 { return [2] }
                return step == 3 ? [3] : nil
            })
        }, notifications: center, pollInterval: 0)
        let domain = "DeskMote.PartialSpaceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 1,
            identifiedDisplayUUIDs: ["left"], attributionTable: .init(displays: [
                .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
            ], primaryUUID: "left")))
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: store, displayUUID: "left", backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in })
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer { store.stop(); runtime.stop(); withExtendedLifetime(presenter) {} }
        await waitUntil { store.snapshot.memberships.count == 2 }
        await flushSnapshotDelivery()
        XCTAssertTrue(view.taskbarContent.groups.isEmpty)

        phase.withLock { $0 = 1 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 1)
        XCTAssertFalse(view.taskbarContent.canUseWindowActions())

        phase.withLock { $0 = 2 }
        store.refresh()
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 2)
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [second.rawValue])
        view.taskbarContent.actions.close(firstTarget)
        for task in runtime.pendingActionsForTesting { await task.value }
        view.taskbarContent.actions.activate(firstTarget)
        for task in runtime.pendingActionsForTesting { await task.value }
        view.taskbarContent.actions.close(secondTarget)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [second])

        store.refresh()
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [second.rawValue])

        phase.withLock { $0 = 3 }
        center.post(name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertEqual(view.taskbarContent.groups.flatMap(\.windows).map(\.id), [first.rawValue])
        view.taskbarContent.actions.activate(firstTarget)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [second, first])
    }

    func testReplacingTheNativeTargetRefreshesSpaceMembershipForTheSameWindowNumber() async throws {
        let id = WindowID(rawValue: "window-1")
        func inventoryWithTarget(_ element: AXUIElement) throws -> DockSnapshot {
            var source = inventory()
            let record = try XCTUnwrap(source.windows[id])
            source.windows[id] = WindowRecord(id: id, appID: record.appID, pid: record.pid,
                bundleIdentifier: record.bundleIdentifier, title: record.title, bounds: record.bounds,
                status: .minimized, cgWindowID: record.cgWindowID, displayUUID: record.displayUUID,
                actionTarget: WindowActionTarget(element: AXElementKey(e: element)))
            return source
        }
        let source = CurrentValueSubject<DockSnapshot, Never>(try inventoryWithTarget(AXUIElementCreateApplication(getpid())))
        let oldIdentity = try XCTUnwrap(StripItem.openWindows(from: source.value).first?.spaceIdentity)
        let calls = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            let call = calls.withLock { $0 += 1; return $0 }
            return WindowSpaceSnapshot(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues:
                requests.compactMap { request in
                    if request.identity.windowID == 2 || call == 1 { return (request.identity, Set([1])) }
                    return call == 3 ? (request.identity, Set([2])) : nil
                }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        let replacement = try inventoryWithTarget(AXUIElementCreateSystemWide())
        let newIdentity = try XCTUnwrap(StripItem.openWindows(from: replacement).first?.spaceIdentity)
        XCTAssertFalse(store.snapshot.shows(newIdentity, on: "left"))
        source.send(replacement)
        await flushSnapshotDelivery()
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(calls.withLock { $0 }, 2)
        XCTAssertNotEqual(oldIdentity, newIdentity)
        XCTAssertNil(store.snapshot.memberships[oldIdentity])
        XCTAssertFalse(store.snapshot.shows(newIdentity, on: "left"))

        store.refresh()
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(calls.withLock { $0 }, 3)
        XCTAssertEqual(store.snapshot.memberships[newIdentity], [2])
    }

    func testCoalescedReadsRunOffMainAndStopRejectsLateResults() async {
        let calls = Mutex<[Bool]>([])
        let gate = DispatchSemaphore(value: 0)
        let store = TaskbarSpaceStore(read: { _ in
            calls.withLock { $0.append(Thread.isMainThread) }
            _ = gate.wait(timeout: .now() + 2)
            return WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)])
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: Just(DockSnapshot.empty).eraseToAnyPublisher())
        await waitUntil { calls.withLock { $0.count } == 1 }
        for _ in 0..<20 { store.refresh() }
        gate.signal()
        await waitUntil { calls.withLock { $0.count } == 2 }
        XCTAssertTrue(store.snapshot.layouts.isEmpty)
        let pending = store.pendingWorkForTesting
        store.stop()
        gate.signal()
        for task in pending { await task.value }
        XCTAssertTrue(store.snapshot.layouts.isEmpty)
        XCTAssertFalse(calls.withLock { $0.contains(true) })
        store.refresh()
        XCTAssertEqual(calls.withLock { $0.count }, 2)
    }

    func testFailedReadPreservesLastConfirmedSpaceAndRecoveryUpdatesIt() async {
        let response = Mutex<WindowSpaceSnapshot?>(WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1)]))
        let calls = Mutex(0)
        let store = TaskbarSpaceStore(read: { _ in calls.withLock { $0 += 1 }; return response.withLock { $0 } },
                                     notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: Just(DockSnapshot.empty).eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 1 }
        response.withLock { $0 = nil }
        store.refresh()
        let pending = store.pendingWorkForTesting
        for task in pending { await task.value }
        XCTAssertEqual(store.snapshot.layouts["left"]?.currentSpaceID, 1)
        response.withLock { $0 = WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2)]) }
        store.refresh()
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        XCTAssertEqual(calls.withLock { $0 }, 3)
    }

    func testRestartRejectsThePreviousReadAndUsesTheNewInventory() async {
        let calls = Mutex(0)
        let gate = DispatchSemaphore(value: 0)
        let store = TaskbarSpaceStore(read: { requests in
            let call = calls.withLock { $0 += 1; return $0 }
            if call == 1 { _ = gate.wait(timeout: .now() + 2) }
            return WindowSpaceSnapshot(layouts: ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: call)],
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([call])) }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        let original = inventory()
        store.start(snapshots: Just(original).eraseToAnyPublisher())
        await waitUntil { calls.withLock { $0 } == 1 }
        let pending = store.pendingWorkForTesting
        store.stop()
        var replacement = original
        replacement.windows[WindowID(rawValue: "window-1")] = nil
        replacement.orderedWindowIDs = [WindowID(rawValue: "window-2")]
        store.start(snapshots: Just(replacement).eraseToAnyPublisher())
        gate.signal()
        for task in pending { await task.value }
        await waitUntil { store.snapshot.layouts["left"]?.currentSpaceID == 2 }
        XCTAssertEqual(store.snapshot.memberships.keys.map(\.itemID), ["window-2"])
        store.stop()
    }

    private func flushSnapshotDelivery() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    private var twoDisplayLayouts: [String: SpaceLayoutSnapshot] {
        ["left": SpaceLayoutSnapshot(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 1),
         "right": SpaceLayoutSnapshot(orderedSpaceIDs: [10, 11], fullscreenSpaceIDs: [], currentSpaceID: 10)]
    }

    func testDisplayTransferUpdatesBothPresentersWithoutPollingOrWaitingForBulkMembership() async throws {
        let first = WindowID(rawValue: "window-1")
        let second = WindowID(rawValue: "window-2")
        var original = inventory()
        original.windows[second]?.status = .minimized
        let target = try XCTUnwrap(original.windows[first]?.actionIdentity)
        let fixture = SpaceInventory(original)
        let executor = SpaceActionRecorder()
        let runtime = AppRuntime(tracker: fixture, actionExecutor: executor)
        let bulkReads = Mutex(0)
        let destinationReads = Mutex(0)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let bulkGate = DispatchSemaphore(value: 0)
        let destinationGate = DispatchSemaphore(value: 0)
        let timeouts = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            var space = Set([1])
            if requests.count == 1, requests.first?.displayUUID == "right" {
                let attempt = destinationReads.withLock { $0 += 1; return $0 }
                if attempt == 1 { return nil }
                if attempt == 3 {
                    if destinationGate.wait(timeout: .now() + 8) == .timedOut { timeouts.withLock { $0 += 1 } }
                    space = [10]
                }
            } else if requests.count == 2 {
                let attempt = bulkReads.withLock { $0 += 1; return $0 }
                if attempt == 1 { space = [1, 10] }
                if attempt == 2, bulkGate.wait(timeout: .now() + 8) == .timedOut { timeouts.withLock { $0 += 1 } }
                if attempt == 4 { space = [10] }
            }
            return WindowSpaceSnapshot(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues:
                requests.map { ($0.identity, $0.identity.windowID == 1 ? space : Set([1])) }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        let domain = "DeskMote.DisplayTransferTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let ordering = StripOrderStore(defaults: defaults)
        let orderObservation = ordering.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                                       spaceSnapshots: store.$snapshot.eraseToAnyPublisher())
        let topology = DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
            physicalDisplayCount: 2, identifiedDisplayUUIDs: ["left", "right"],
            attributionTable: WindowDisplayAttribution.Table(displays: [
                .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                .init(uuid: "right", cgFrame: CGRect(x: 1920, y: 0, width: 1920, height: 1080))
            ], primaryUUID: "left")
        ))
        let left = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let right = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenters = [("left", left), ("right", right)].map { display, view in
            TaskbarPresenter(view: view, runtime: runtime, ordering: ordering,
                topology: topology, spaces: store, displayUUID: display,
                backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in })
        }
        func ids(_ view: TaskbarView) -> [String] { view.taskbarContent.groups.flatMap(\.windows).map(\.id) }
        runtime.start()
        defer {
            bulkGate.signal()
            destinationGate.signal()
            orderObservation.cancel()
            store.stop()
            runtime.stop()
            withExtendedLifetime(presenters) {}
        }
        await waitUntil { runtime.snapshot.windows.count == 2 }
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(), windowInvalidations: invalidations.eraseToAnyPublisher())
        await waitUntil { store.snapshot.memberships.count == 2 && ids(left) == ["window-1", "window-2"] }
        XCTAssertTrue(ids(right).isEmpty)
        reorderSecondBeforeFirst(ordering)
        await waitUntil { ids(left) == ["window-2", "window-1"] }
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        XCTAssertEqual(store.snapshot.memberships[identity], [1, 10])
        store.refresh()
        await waitUntil { bulkReads.withLock { $0 } == 2 }
        var moved = original
        moved.windows[first]?.displayUUID = "right"
        fixture.values.send(moved)
        await waitUntil { ids(left) == ["window-2"] && destinationReads.withLock { $0 } == 1 }
        invalidations.send(1)
        await waitUntil { destinationReads.withLock { $0 } == 2 }
        invalidations.send(1)
        await waitUntil { destinationReads.withLock { $0 } == 3 }
        guard destinationReads.withLock({ $0 }) == 3 else { return }
        XCTAssertTrue(ids(right).isEmpty)
        XCTAssertNil(store.snapshot.memberships[identity])
        left.taskbarContent.actions.close(target)
        right.taskbarContent.actions.activate(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertTrue(executor.calls.withLock { $0.isEmpty })

        destinationGate.signal()
        await waitUntil { ids(left) == ["window-2"] && ids(right) == ["window-1"] }
        XCTAssertEqual(bulkReads.withLock { $0 }, 2)
        XCTAssertEqual(timeouts.withLock { $0 }, 0)
        left.taskbarContent.actions.close(target)
        right.taskbarContent.actions.activate(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [first])
        XCTAssertEqual(ordering.liveOrder, ["window-2", "window-1"])
        moved.windows[first]?.status = .minimized
        fixture.values.send(moved)
        await waitUntil { runtime.snapshot.windows[first]?.status == .minimized }
        await flushSnapshotDelivery()
        var lostDestination = false
        let observation = store.$snapshot.sink { value in
            if value.memberships[identity] != [10] { lostDestination = true }
        }
        let pendingBulk = store.pendingWorkForTesting
        bulkGate.signal()
        for task in pendingBulk { await task.value }
        await waitUntil { bulkReads.withLock { $0 } == 3 }
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        observation.cancel()
        XCTAssertFalse(lostDestination)
        XCTAssertEqual(ids(right), ["window-1"])
        XCTAssertEqual(ids(left), ["window-2"])
        left.taskbarContent.actions.close(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [first])

        store.refresh()
        await waitUntil { bulkReads.withLock { $0 } == 4 }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(store.snapshot.memberships[identity], [10])
        store.refresh()
        await waitUntil { bulkReads.withLock { $0 } == 5 && store.snapshot.memberships[identity] == [1] }
        await flushSnapshotDelivery()
        XCTAssertEqual(ids(left), ["window-2", "window-1"])
        XCTAssertTrue(ids(right).isEmpty)

        fixture.values.send(original)
        await waitUntil { ids(left) == ["window-2", "window-1"] && ids(right).isEmpty }
        XCTAssertEqual(runtime.snapshot.windows.count, 2)
        XCTAssertNil(left.window)
        XCTAssertNil(right.window)
    }

    func testDisplayTransferToAnInactiveDestinationSpaceNeedsNoRetry() async throws {
        let original = inventory()
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let reads = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            reads.withLock { $0 += 1 }
            return .init(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.displayUUID == "right" ? [11] : [1])
            }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships[identity] == [1] }

        var moved = original
        moved.windows[identity.actionIdentity.windowID]?.displayUUID = "right"
        source.send(moved)
        await waitUntil { store.snapshot.memberships[identity] == [11] }
        for task in store.pendingWorkForTesting { await task.value }

        XCTAssertFalse(store.snapshot.shows(identity, on: "right"))
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }

    func testReversingATransferDiscardsTheBlockedDestinationRead() async throws {
        let original = inventory()
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let entered = Mutex(false)
        let gate = DispatchSemaphore(value: 0)
        let timeouts = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            if requests.contains(where: { $0.displayUUID == "right" }) {
                entered.withLock { $0 = true }
                if gate.wait(timeout: .now() + 8) == .timedOut { timeouts.withLock { $0 += 1 } }
            }
            return .init(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.displayUUID == "right" ? [10] : [1])
            }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { gate.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships[identity] == [1] }

        var moved = original
        moved.windows[identity.actionIdentity.windowID]?.displayUUID = "right"
        source.send(moved)
        await waitUntil { entered.withLock { $0 } }
        let old = store.pendingWorkForTesting
        XCTAssertFalse(store.snapshot.shows(identity, on: "right"))

        source.send(original)
        await waitUntil { store.snapshot.memberships[identity] == [1] }
        gate.signal()
        for task in old { await task.value }
        XCTAssertEqual(timeouts.withLock { $0 }, 0)
        XCTAssertEqual(store.snapshot.memberships[identity], [1])
        XCTAssertTrue(store.snapshot.shows(identity, on: "left"))
        XCTAssertFalse(store.snapshot.shows(identity, on: "right"))
    }

    func testHeightUsesRawMembershipAfterAConfirmedDisplayTransfer() async throws {
        var initial = inventory()
        let id = try XCTUnwrap(initial.orderedWindowIDs.first)
        initial.windows[id]?.isOnDesktop = true
        let record = try XCTUnwrap(initial.windows[id])
        let identity = try XCTUnwrap(WindowSpaceIdentity(record.actionIdentity))
        let snapshots = CurrentValueSubject<DockSnapshot, Never>(initial)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let rightMembership = Mutex(10)
        let ordinaryReads = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                let right = rightMembership.withLock { $0 }
                if right == 1 && requests.contains(where: { $0.identity == identity }) {
                    ordinaryReads.withLock { $0 += 1 }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, [$0.displayUUID == "right" ? right : 1])
                }), failures: []))
            })
        store.start(snapshots: snapshots.eraseToAnyPublisher(), windowInvalidations: invalidations.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.confirmedDesktopMembership(for: identity, on: "left") == true }

        initial.windows[id]?.displayUUID = "right"
        snapshots.send(initial)
        await waitUntil { store.confirmedDesktopMembership(for: identity, on: "right") == true }
        rightMembership.withLock { $0 = 1 }
        invalidations.send(identity.windowID)
        await waitUntil { ordinaryReads.withLock { $0 } == 1 }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(store.snapshot.memberships[identity], [10])
        XCTAssertEqual(store.confirmedDesktopMembership(for: identity, on: "right"), false)
    }

    func testOrdinaryReadCannotOverwriteMembershipAfterARoundTripTransfer() async throws {
        let original = inventory()
        let first = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let ordinary = Mutex((armed: false, started: false))
        let leftMembership = Mutex(1)
        let release = DispatchSemaphore(value: 0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.count == 1, requests.first?.identity == first, requests.first?.displayUUID == "left",
                   ordinary.withLock({ state in
                       guard state.armed else { return false }
                       state.armed = false
                       state.started = true
                       return true
                   }) {
                    _ = release.wait(timeout: .now() + 5)
                    return .success(.init(memberships: [first: [1]], failures: []))
                }
                let currentLeft = leftMembership.withLock { $0 }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, [$0.displayUUID == "right" ? 10 : $0.identity == first ? currentLeft : 1])
                }), failures: []))
            })
        store.start(snapshots: source.eraseToAnyPublisher(), windowInvalidations: invalidations.eraseToAnyPublisher())
        defer { release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships[first] == [1] }
        ordinary.withLock { $0.armed = true }
        invalidations.send(first.windowID)
        await waitUntil { ordinary.withLock { $0.started } }
        let old = store.pendingWorkForTesting

        var moved = original
        moved.windows[first.actionIdentity.windowID]?.displayUUID = "right"
        source.send(moved)
        await waitUntil { store.snapshot.memberships[first] == [10] }
        leftMembership.withLock { $0 = 2 }
        source.send(original)
        await waitUntil { store.snapshot.memberships[first] == [2] }
        XCTAssertFalse(store.snapshot.shows(first, on: "left"))

        release.signal()
        for task in old { await task.value }
        XCTAssertEqual(store.snapshot.memberships[first], [2])
        XCTAssertFalse(store.snapshot.shows(first, on: "left"))
    }

    func testTransferBurstKeepsOneReadAndLatestEventDespiteUnrelatedWindowChurn() async throws {
        let original = inventory()
        let identities = StripItem.openWindows(from: original).compactMap(\.spaceIdentity)
        let first = try XCTUnwrap(identities.first)
        let second = try XCTUnwrap(identities.last)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let readings = Mutex((calls: 0, active: 0, maximum: 0, membership: 10))
        let release = DispatchSemaphore(value: 0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                let checksTransfer = requests.contains { $0.identity == first && $0.displayUUID == "right" }
                let sampled = readings.withLock { state in
                    if checksTransfer {
                        state.calls += 1
                        state.active += 1
                        state.maximum = max(state.maximum, state.active)
                    }
                    return (state.calls, state.membership)
                }
                if checksTransfer && sampled.0 == 1 {
                    _ = release.wait(timeout: .now() + 5)
                }
                if checksTransfer { readings.withLock { $0.active -= 1 } }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, [$0.displayUUID != "right" ? 1 : $0.identity == first ? sampled.1 : 10])
                }), failures: []))
            })
        store.start(snapshots: source.eraseToAnyPublisher(), windowInvalidations: invalidations.eraseToAnyPublisher())
        defer { release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        var both = original
        both.windows[first.actionIdentity.windowID]?.displayUUID = "right"
        source.send(both)
        await waitUntil { readings.withLock { $0.calls == 1 } }
        readings.withLock { $0.membership = 11 }
        for _ in 0..<30 { invalidations.send(first.windowID) }
        both.windows[second.actionIdentity.windowID]?.displayUUID = "right"
        source.send(both)
        await waitUntil { store.snapshot.memberships[second] == [10] }

        release.signal()
        await waitUntil { store.snapshot.memberships[first] == [11] }
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertFalse(store.snapshot.shows(first, on: "right"))
        XCTAssertEqual(readings.withLock { $0.calls }, 2)
        XCTAssertEqual(readings.withLock { $0.maximum }, 1)
    }

    func testDisplayChangesDuringAReadCoalesceAndRejectOldMembership() async throws {
        let original = inventory()
        let identities = StripItem.openWindows(from: original).compactMap(\.spaceIdentity)
        let moved = try XCTUnwrap(identities.first)
        let stationary = try XCTUnwrap(identities.last)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let bulkReads = Mutex(0)
        let targetReads = Mutex<[String?]>([])
        let releaseBulk = DispatchGroup()
        let releaseTarget = DispatchGroup()
        releaseBulk.enter()
        releaseTarget.enter()
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            if requests.count == 2 {
                bulkReads.withLock { $0 += 1 }
                _ = releaseBulk.wait(timeout: .now() + 5)
            } else if let request = requests.first, request.identity == moved {
                targetReads.withLock { $0.append(request.displayUUID) }
                _ = releaseTarget.wait(timeout: .now() + 5)
            }
            return WindowSpaceSnapshot(layouts: layouts,
                memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, $0.displayUUID == "right" ? [10] : [1])
                }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        var staleSourcePublished = false
        let snapshots = store.$snapshot.sink { snapshot in
            if snapshot.memberships[moved] == [1] { staleSourcePublished = true }
        }
        store.start(snapshots: source.eraseToAnyPublisher())
        defer {
            store.stop()
            snapshots.cancel()
        }
        await waitUntil { bulkReads.withLock { $0 } == 1 }
        for display in ["right", "left", "right"] {
            var update = original
            update.windows[moved.actionIdentity.windowID]?.displayUUID = display
            source.send(update)
        }
        await flushSnapshotDelivery()
        await waitUntil { targetReads.withLock { $0.contains("right") } }
        XCTAssertNil(store.snapshot.memberships[moved])
        releaseBulk.leave()
        releaseTarget.leave()
        await waitUntil { store.snapshot.memberships[moved] == [10] && store.snapshot.memberships[stationary] == [1] }
        XCTAssertFalse(staleSourcePublished)
        XCTAssertFalse(store.snapshot.shows(moved, on: "left"))
        XCTAssertTrue(store.snapshot.shows(moved, on: "right"))
        XCTAssertTrue(store.snapshot.shows(stationary, on: "left"))
        XCTAssertEqual(bulkReads.withLock { $0 }, 1)
    }

    func testDisplayTransferConfirmsMembershipWhileTheInitialLayoutReadIsBlocked() async throws {
        let original = inventory()
        let movedID = WindowID(rawValue: "window-1")
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let initialReadEntered = Mutex(false)
        let initialRead = DispatchSemaphore(value: 0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            let initial = requests.count == 2 && initialReadEntered.withLock { entered in
                defer { entered = true }
                return !entered
            }
            if initial { _ = initialRead.wait(timeout: .now() + 8) }
            return .init(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.displayUUID == "right" ? [10] : [1])
            }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { initialRead.signal(); store.stop() }
        await waitUntil { initialReadEntered.withLock { $0 } }
        XCTAssertTrue(store.snapshot.layouts.isEmpty)

        var moved = original
        moved.windows[movedID]?.displayUUID = "right"
        source.send(moved)
        await waitUntil { store.snapshot.memberships[identity] == [10] }
        XCTAssertTrue(store.snapshot.shows(identity, on: "right"))
    }

    func testPartialTransferCanRetryAfterEstablishingTheInitialLayout() async throws {
        let original = inventory()
        let identities = StripItem.openWindows(from: original).compactMap(\.spaceIdentity)
        XCTAssertEqual(identities.map(\.windowID), [1, 2])
        let first = try XCTUnwrap(identities.first)
        let second = try XCTUnwrap(identities.last)
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let initialReadEntered = Mutex(false)
        let initialReadFinished = Mutex(false)
        let initialRead = DispatchSemaphore(value: 0)
        let allowSecondMembership = DispatchSemaphore(value: 0)
        let requested = Mutex<[[UInt32]]>([])
        let timeouts = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            if requests.allSatisfy({ $0.displayUUID == "left" }) {
                initialReadEntered.withLock { $0 = true }
                if initialRead.wait(timeout: .now() + 8) == .timedOut { timeouts.withLock { $0 += 1 } }
                initialReadFinished.withLock { $0 = true }
                return .init(layouts: layouts, memberships: [first: [1], second: [1]])
            }
            let attempt = requested.withLock {
                $0.append(requests.map(\.identity.windowID))
                return $0.count
            }
            if attempt == 1 { return .init(layouts: layouts, memberships: [first: [10]]) }
            if allowSecondMembership.wait(timeout: .now() + 8) == .timedOut { timeouts.withLock { $0 += 1 } }
            return .init(layouts: layouts, memberships: [second: [10]])
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher(), windowInvalidations: invalidations.eraseToAnyPublisher())
        defer {
            store.stop()
            initialRead.signal()
            allowSecondMembership.signal()
        }
        await waitUntil { initialReadEntered.withLock { $0 } }
        XCTAssertTrue(store.snapshot.layouts.isEmpty)

        var moved = original
        moved.windows[first.actionIdentity.windowID]?.displayUUID = "right"
        moved.windows[second.actionIdentity.windowID]?.displayUUID = "right"
        source.send(moved)
        await waitUntil { store.snapshot.shows(first, on: "right") && store.snapshot.layouts == layouts }
        XCTAssertFalse(store.snapshot.shows(second, on: "right"))
        XCTAssertEqual(requested.withLock { $0 }, [[1, 2]])
        invalidations.send(second.windowID)
        await waitUntil { requested.withLock { $0.count } == 2 }

        allowSecondMembership.signal()
        await waitUntil { store.snapshot.shows(second, on: "right") }
        XCTAssertTrue(store.snapshot.shows(first, on: "right"))
        XCTAssertFalse(initialReadFinished.withLock { $0 })
        XCTAssertEqual(requested.withLock { $0 }, [[1, 2], [2]])
        XCTAssertEqual(timeouts.withLock { $0 }, 0)
    }

    func testMinimizingDuringTransferKeepsStaleSourceMembershipOutOfBothPanels() async throws {
        let original = inventory()
        let first = WindowID(rawValue: "window-1")
        let target = try XCTUnwrap(original.windows[first]?.actionIdentity)
        let fixture = SpaceInventory(original)
        let executor = SpaceActionRecorder()
        let runtime = AppRuntime(tracker: fixture, actionExecutor: executor)
        let confirmed = Mutex(false)
        let staleParkedReads = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            let available = confirmed.withLock { $0 }
            if !available, requests.count == 2,
               requests.contains(where: { $0.identity.windowID == 1 && $0.isParked && $0.displayUUID == "right" }) {
                staleParkedReads.withLock { $0 += 1 }
            }
            return .init(layouts: layouts, memberships: Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.identity.windowID == 1 && $0.displayUUID == "right" && available ? [10] : [1])
            }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        let domain = "DeskMote.ParkedTransferTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let ordering = StripOrderStore(defaults: defaults)
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 2,
            identifiedDisplayUUIDs: ["left", "right"], attributionTable: .init(displays: [
                .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                .init(uuid: "right", cgFrame: CGRect(x: 800, y: 0, width: 800, height: 600))
            ], primaryUUID: "left")))
        let left = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let right = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenters = [("left", left), ("right", right)].map { display, view in
            TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: store,
                displayUUID: display, backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in })
        }
        func ids(_ view: TaskbarView) -> [String] { view.taskbarContent.groups.flatMap(\.windows).map(\.id) }
        runtime.start()
        store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer { store.stop(); runtime.stop(); withExtendedLifetime(presenters) {} }
        await waitUntil { store.snapshot.memberships.count == 2 && ids(left) == ["window-1", "window-2"] }

        var moved = original
        moved.windows[first]?.displayUUID = "right"
        fixture.values.send(moved)
        await waitUntil { ids(left) == ["window-2"] && ids(right).isEmpty }
        moved.windows[first]?.status = .minimized
        fixture.values.send(moved)
        await waitUntil { runtime.snapshot.windows[first]?.status == .minimized }
        await flushSnapshotDelivery()
        store.refresh()
        await waitUntil { staleParkedReads.withLock { $0 > 0 } }
        for task in store.pendingWorkForTesting { await task.value }
        await flushSnapshotDelivery()
        XCTAssertEqual(ids(left), ["window-2"])
        XCTAssertTrue(ids(right).isEmpty)
        left.taskbarContent.actions.close(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertTrue(executor.calls.withLock { $0.isEmpty })

        confirmed.withLock { $0 = true }
        store.refresh()
        await waitUntil { ids(left) == ["window-2"] && ids(right) == ["window-1"] }
        right.taskbarContent.actions.close(target)
        for task in runtime.pendingActionsForTesting { await task.value }
        XCTAssertEqual(executor.calls.withLock { $0 }, [first])
    }

    func testSameDisplayGeometryTitleAndFocusChangesDoNotRefreshSpaces() async {
        let source = CurrentValueSubject<DockSnapshot, Never>(inventory())
        let calls = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            calls.withLock { $0 += 1 }
            return WindowSpaceSnapshot(layouts: layouts,
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([1])) }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        for index in 0..<20 {
            var changed = source.value
            let key = WindowID(rawValue: "window-1")
            changed.windows[key]?.bounds = CGRect(x: 10 + index, y: 100, width: 900, height: 600)
            changed.windows[key]?.title = "Updated \(index)"
            changed.windows[key]?.status = index.isMultiple(of: 2) ? .active : .inactive
            source.send(changed)
        }
        await flushSnapshotDelivery()
        for task in store.pendingWorkForTesting { await task.value }
        XCTAssertEqual(calls.withLock { $0 }, 1)
    }

    func testResolvingAnUnknownDisplayRefreshesMembership() async {
        var original = inventory()
        let key = WindowID(rawValue: "window-1")
        original.windows[key]?.displayUUID = nil
        let source = CurrentValueSubject<DockSnapshot, Never>(original)
        let calls = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(read: { requests in
            let call = calls.withLock { $0 += 1; return $0 }
            return WindowSpaceSnapshot(layouts: layouts,
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([call == 1 ? 1 : 10])) }))
        }, notifications: NotificationCenter(), pollInterval: 0)
        store.start(snapshots: source.eraseToAnyPublisher())
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        var resolved = original
        resolved.windows[key]?.displayUUID = "right"
        source.send(resolved)
        await waitUntil { calls.withLock { $0 } == 2 && store.snapshot.memberships.values.allSatisfy { $0 == [10] } }
    }

}

extension TaskbarSpaceStoreTests {
    func testLayoutRefreshKeepsBudgetWhenRetryHasAlreadyEnteredNativeRead() async throws {
        let fixture = SpaceInventory(inventory())
        let initialLayouts = twoDisplayLayouts
        let layouts = Mutex(initialLayouts)
        let moving = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).first?.spaceIdentity)
        let firstRead = HeldStampMembership(window: 1, membership: [1])
        let staleRetry = HeldStampMembership(window: 1, membership: [1])
        let readSpaces = Mutex<[Int]>([])
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: {
            .success(layouts.withLock { $0 })
        }, readMemberships: { requests, active, _ in
            let leftSpace = active["left"]?.currentSpaceID ?? 0
            if requests.contains(where: { $0.identity == moving }) {
                let attempt = readSpaces.withLock {
                    $0.append(leftSpace)
                    return $0.count
                }
                if leftSpace == 1, requests.contains(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                    if attempt == 1 { firstRead.wait() } else { staleRetry.wait() }
                }
            }
            let memberships = Dictionary(uniqueKeysWithValues: requests.map { request in
                let membership = request.displayUUID == "right" && leftSpace == 2 ? 10 : leftSpace
                return (request.identity, Set([membership]))
            })
            return .success(.init(memberships: memberships, failures: []))
        })
        store.start(snapshots: fixture.snapshots)
        defer { firstRead.release.signal(); staleRetry.release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        await settleDisplayTransferReads(store)
        let identity = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).first?.spaceIdentity)

        readSpaces.withLock { $0.removeAll() }
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { firstRead.entered.withLock { $0 } }
        let originalWork = store.pendingWorkForTesting
        firstRead.release.signal()
        for task in originalWork { await task.value }
        XCTAssertNil(store.snapshot.memberships[identity])
        await waitUntil { staleRetry.entered.withLock { $0 } }
        guard staleRetry.entered.withLock({ $0 }) else { return }

        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2) }
        store.refresh()
        await waitUntil { store.activeLayouts["left"]?.currentSpaceID == 2 }
        staleRetry.release.signal()
        await settleDisplayTransferReads(store)

        XCTAssertFalse(firstRead.timedOut.withLock { $0 })
        XCTAssertFalse(staleRetry.timedOut.withLock { $0 })
        XCTAssertEqual(store.activeLayouts["right"], initialLayouts["right"])
        XCTAssertEqual(readSpaces.withLock { $0 }.count, 2)
    }

    func testAlternateLayoutChangeCannotRetryAnIncompatibleInitialRead() async throws {
        let fixture = SpaceInventory(inventory())
        let initialLayouts = twoDisplayLayouts
        let layouts = Mutex(initialLayouts)
        let moving = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).first?.spaceIdentity)
        let firstRead = HeldStampMembership(window: 1, membership: [1])
        let destinationReads = Mutex<[Int: [[WindowSpaceIdentity]]]>([:])
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: {
            .success(layouts.withLock { $0 })
        }, readMemberships: { requests, active, _ in
            let leftSpace = active["left"]?.currentSpaceID ?? 0
            let destination = requests.filter { $0.identity == moving }.map(\.identity)
            if !destination.isEmpty {
                destinationReads.withLock { $0[leftSpace, default: []].append(destination) }
                if leftSpace == 1, requests.contains(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                    firstRead.wait()
                    return .failure(.init(api: "test", reason: .invalidType))
                }
            }
            let memberships = Dictionary(uniqueKeysWithValues: requests.map { request in
                let membership = request.displayUUID == "right" && leftSpace == 2 ? 10 : leftSpace
                return (request.identity, Set([membership]))
            })
            return .success(.init(memberships: memberships, failures: []))
        })
        store.start(snapshots: fixture.snapshots)
        defer { firstRead.release.signal(); store.stop() }
        let sibling = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).last?.spaceIdentity)
        await waitUntil { store.snapshot.memberships[moving] == [1] && store.snapshot.memberships[sibling] == [1] }
        await settleDisplayTransferReads(store)

        destinationReads.withLock { $0.removeAll() }
        sendDisplayTransfer(fixture, identities: [moving])
        await waitUntil { firstRead.entered.withLock { $0 } }
        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2) }
        store.refresh()
        await waitUntil { store.snapshot.memberships[sibling] == [2] }
        XCTAssertEqual(store.activeLayouts["right"], initialLayouts["right"])

        firstRead.release.signal()
        await settleDisplayTransferReads(store)

        XCTAssertFalse(firstRead.timedOut.withLock { $0 })
        XCTAssertEqual(destinationReads.withLock { $0 }, [1: [[moving]]])
        XCTAssertNil(store.snapshot.memberships[moving])
        XCTAssertFalse(store.snapshot.shows(moving, on: "right"))
        XCTAssertEqual(store.snapshot.memberships[sibling], [2])
    }

    private func sendDisplayTransfer(_ fixture: SpaceInventory, identities: [WindowSpaceIdentity]) {
        var moved = fixture.values.value
        for identity in identities {
            moved.windows[identity.actionIdentity.windowID]?.displayUUID = "right"
        }
        fixture.values.send(moved)
    }

    private func settleDisplayTransferReads(_ store: TaskbarSpaceStore) async {
        for _ in 0..<4 {
            let pending = store.pendingWorkForTesting
            guard !pending.isEmpty else { return }
            for task in pending { await task.value }
        }
    }
}

extension TaskbarSpaceStoreTests {
    func testCompatibleSourceOnlyMembershipRecoversOnceOnTheDestination() async throws {
        let fixture = SpaceInventory(inventory())
        let layouts = twoDisplayLayouts
        let identity = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).first?.spaceIdentity)
        let providerEntries = Mutex(0)
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                let includesTransfer = requests.contains { $0.identity == identity && $0.displayUUID == "right" }
                let attempt = includesTransfer ? providerEntries.withLock { $0 += 1; return $0 } : 0
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, Set([$0.identity == identity && attempt == 2 ? 10 : 1]))
                }), failures: []))
            })
        store.start(snapshots: fixture.snapshots)
        defer { store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }

        await settleDisplayTransferReads(store)
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { providerEntries.withLock { $0 >= 1 } }
        await settleDisplayTransferReads(store)

        XCTAssertEqual(providerEntries.withLock { $0 }, 2)
        XCTAssertEqual(store.snapshot.memberships[identity], [10])
        XCTAssertTrue(store.snapshot.shows(identity, on: "right"))
    }
}

extension TaskbarSpaceStoreTests {
    func testAReservedRetryUsesTheUpdatedLayoutWithoutAddingAnEntry() async throws {
        let fixture = SpaceInventory(inventory())
        let identity = try XCTUnwrap(StripItem.openWindows(from: fixture.values.value).first?.spaceIdentity)
        let layouts = Mutex(twoDisplayLayouts)
        let initialRead = HeldStampMembership(window: 1, membership: [1])
        let providerEntries = Mutex<[Int]>([])
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts.withLock { $0 }) },
            readMemberships: { requests, capturedLayouts, _ in
                let leftSpace = capturedLayouts["left"]?.currentSpaceID ?? 0
                let hasTransfer = requests.contains { $0.identity == identity && $0.displayUUID == "right" }
                if hasTransfer {
                    let entry = providerEntries.withLock { $0.append(leftSpace); return $0.count }
                    if entry == 1 { initialRead.wait() }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, Set([$0.identity == identity && hasTransfer && leftSpace == 2 ? 10 : leftSpace]))
                }), failures: []))
            })
        store.start(snapshots: fixture.snapshots)
        defer { initialRead.release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        await settleDisplayTransferReads(store)

        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { initialRead.entered.withLock { $0 } }
        let initial = store.pendingWorkForTesting
        initialRead.release.signal()
        for task in initial { await task.value }
        XCTAssertEqual(providerEntries.withLock { $0 }, [1])
        XCTAssertNil(store.snapshot.memberships[identity])

        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2) }
        store.refresh()
        await waitUntil { store.activeLayouts["left"]?.currentSpaceID == 2 }
        await settleDisplayTransferReads(store)
        XCTAssertEqual(providerEntries.withLock { $0 }, [1, 2])
        XCTAssertEqual(store.snapshot.memberships[identity], [10])
        XCTAssertTrue(store.snapshot.shows(identity, on: "right"))
        XCTAssertFalse(initialRead.timedOut.withLock { $0 })
    }
}

extension TaskbarSpaceStoreTests {
    func testOnlyCompatibleUnresolvedObservationsArmAFollowUp() async throws {
        struct Example {
            let name: String
            let first: Result<SpaceMembershipRead, SpaceReadFailure>
            let entries: Int
            let membership: Set<Int>?
            let namedDestination: Bool
        }
        let original = inventory()
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let invalid = SpaceReadFailure(api: "test", reason: .invalidType)
        let transient = SpaceReadFailure(api: "test", reason: .nullResponse)
        func read(_ row: Set<Int>?, _ failures: [SpaceReadFailure] = []) -> Result<SpaceMembershipRead, SpaceReadFailure> {
            .success(.init(memberships: row.map { [identity: $0] } ?? [:], failures: failures))
        }
        let examples: [Example] = [
            .init(name: "empty", first: read([]), entries: 2, membership: [10], namedDestination: true),
            .init(name: "missing transient", first: read(nil, [transient]), entries: 2, membership: [10], namedDestination: true),
            .init(name: "missing ambiguous", first: read(nil, [transient, invalid]), entries: 1, membership: nil, namedDestination: true),
            .init(name: "stale row with incompatible sibling", first: read([1], [invalid]), entries: 2, membership: [10], namedDestination: true),
            .init(name: "inactive destination", first: read([11]), entries: 1, membership: [11], namedDestination: true),
            .init(name: "shared with destination", first: read([1, 10]), entries: 1, membership: [1, 10], namedDestination: true),
            .init(name: "incompatible", first: .failure(invalid), entries: 1, membership: nil, namedDestination: true),
            .init(name: "interrupted", first: .failure(.init(api: "test", reason: .deadlineExceeded)),
                  entries: 1, membership: nil, namedDestination: true),
            .init(name: "Main fallback", first: read([1]), entries: 1, membership: nil, namedDestination: false)
        ]
        for example in examples {
            let fixture = SpaceInventory(original)
            var available = twoDisplayLayouts
            if !example.namedDestination { available["Main"] = available.removeValue(forKey: "right") }
            let layouts = available
            let entries = Mutex(0)
            let first = example.first
            let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
                readMemberships: { requests, _, _ in
                    if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) {
                        let attempt = entries.withLock { $0 += 1; return $0 }
                        return attempt == 1 ? first : .success(.init(memberships: [identity: [10]], failures: []))
                    }
                    return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }),
                                          failures: []))
                })
            store.start(snapshots: fixture.snapshots)
            defer { store.stop() }
            await waitUntil { store.snapshot.memberships.count == 2 }
            await settleDisplayTransferReads(store)
            sendDisplayTransfer(fixture, identities: [identity])
            await waitUntil { entries.withLock { $0 > 0 } }
            await settleDisplayTransferReads(store)
            XCTAssertEqual(entries.withLock { $0 }, example.entries, example.name)
            XCTAssertEqual(store.snapshot.memberships[identity], example.membership, example.name)
            XCTAssertEqual(store.snapshot.shows(identity, on: "right"), example.membership?.contains(10) == true, example.name)
        }
    }
}

extension TaskbarSpaceStoreTests {
    func testRestoreDiscardsThePreviousTransferInitialReadOrStartedRetry() async throws {
        for holdRetry in [false, true] {
            let original = inventory()
            let moving = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
            let held = HeldStampMembership(window: moving.windowID, membership: [10])
            let fresh = HeldStampMembership(window: moving.windowID, membership: [10])
            let entries = Mutex(0)
            let parked = Mutex(0)
            let fixture = SpaceInventory(original)
            let layouts = twoDisplayLayouts
            let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
                readMemberships: { requests, _, _ in
                    var membership = Set([1])
                    if let request = requests.first(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                        if request.isParked {
                            parked.withLock { $0 += 1 }
                        } else {
                            let attempt = entries.withLock { $0 += 1; return $0 }
                            if !holdRetry || attempt != 1 {
                                if attempt == (holdRetry ? 2 : 1) { held.wait() } else { fresh.wait() }
                                membership = [10]
                            }
                        }
                    }
                    return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                        ($0.identity, $0.identity == moving ? membership : [1])
                    }), failures: []))
                })
            let projection = TransferProjection(inventory: fixture, store: store)
            defer { held.release.signal(); fresh.release.signal(); projection.stop() }
            await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] }
            sendDisplayTransfer(fixture, identities: [moving])
            await waitUntil { held.entered.withLock { $0 } }
            let oldWork = store.pendingWorkForTesting
            var transfer = fixture.values.value
            transfer.windows[moving.actionIdentity.windowID]?.status = .minimized
            fixture.values.send(transfer)
            await waitUntil { parked.withLock { $0 == 1 } }
            transfer.windows[moving.actionIdentity.windowID]?.status = .inactive
            fixture.values.send(transfer)
            await waitUntil { fresh.entered.withLock { $0 } }
            held.release.signal()
            for task in oldWork { await task.value }
            await flushSnapshotDelivery()

            XCTAssertEqual(projection.buttonIDs, [["window-2"], []])
            XCTAssertNil(store.snapshot.memberships[moving])
            await projection.close(moving.actionIdentity, on: 0)
            await projection.close(moving.actionIdentity, on: 1)
            XCTAssertTrue(projection.executor.calls.withLock { $0.isEmpty })

            fresh.release.signal()
            await waitUntil { projection.buttonIDs == [["window-2"], ["window-1"]] }
            await settleDisplayTransferReads(store)
            await projection.close(moving.actionIdentity, on: 0)
            await projection.close(moving.actionIdentity, on: 1)
            XCTAssertEqual(projection.executor.calls.withLock { $0 }, [moving.actionIdentity.windowID])
            XCTAssertEqual(store.snapshot.memberships[moving], [10])
            XCTAssertEqual(entries.withLock { $0 }, holdRetry ? 3 : 2)
            XCTAssertEqual(parked.withLock { $0 }, 1)
            XCTAssertFalse(held.timedOut.withLock { $0 } || fresh.timedOut.withLock { $0 })
        }
    }

    func testUnresolvedOverlapNeedsBothCompatibleRowsToAuthorizeTheSourcePanel() async throws {
        var original = inventory()
        let window = try XCTUnwrap(original.orderedWindowIDs.first)
        original.windows[window]?.displayOverlap = .init(displays: ["left", "right"], revision: 1)
        let moving = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let followUp = HeldStampMembership(window: moving.windowID, membership: [1])
        let fixture = SpaceInventory(original)
        let layouts = twoDisplayLayouts
        let reads = Mutex(0)
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                    if reads.withLock({ $0 += 1; return $0 }) == 2 { followUp.wait() }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }),
                                      failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { followUp.release.signal(); projection.stop() }
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] }

        var updated = fixture.values.value
        updated.windows[window]?.displayUUID = "right"
        updated.windows[window]?.displayOverlap = .init(displays: ["left", "right"], revision: 2)
        fixture.values.send(updated)
        await waitUntil { followUp.entered.withLock { $0 } }
        XCTAssertEqual(projection.buttonIDs, [["window-2"], []])
        XCTAssertNil(store.snapshot.memberships[moving])
        await projection.close(moving.actionIdentity, on: 0)
        XCTAssertTrue(projection.executor.calls.withLock { $0.isEmpty })

        followUp.release.signal()
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] }
        await projection.close(moving.actionIdentity, on: 1)
        await projection.close(moving.actionIdentity, on: 0)
        XCTAssertEqual(projection.executor.calls.withLock { $0 }, [window])
        XCTAssertNil(store.snapshot.memberships[moving])
        XCTAssertNil(store.confirmedDesktopMembership(for: moving, on: "right"))
        XCTAssertEqual(reads.withLock { $0 }, 2)
        XCTAssertFalse(followUp.timedOut.withLock { $0 })

        updated.windows[window]?.displayOverlap = nil
        fixture.values.send(updated)
        let rearranged = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["left", "right"],
            attributionTable: .init(displays: [
                .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600)),
                .init(uuid: "right", cgFrame: CGRect(x: 801, y: 0, width: 800, height: 600))
            ], primaryUUID: "left"))
        store.updateTopology(rearranged)
        await waitUntil { projection.buttonIDs == [["window-2"], []] }
        await projection.close(moving.actionIdentity, on: 0)
        XCTAssertEqual(projection.executor.calls.withLock { $0 }, [window])

        updated.windows[window]?.displayOverlap = .init(displays: ["left", "right"], revision: 3)
        fixture.values.send(updated)
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] }
        await projection.close(moving.actionIdentity, on: 0)
        XCTAssertEqual(projection.executor.calls.withLock { $0 }, [window, window])
    }

    @MainActor
    private final class TransferProjection {
        let runtime: AppRuntime
        let executor = SpaceActionRecorder()
        let store: TaskbarSpaceStore
        let views = (0..<2).map { _ in TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32)) }
        let presenters: [TaskbarPresenter]

        init(inventory: SpaceInventory, store: TaskbarSpaceStore,
             windowInvalidations: AnyPublisher<CGWindowID, Never> = Empty().eraseToAnyPublisher()) {
            self.store = store
            runtime = AppRuntime(tracker: inventory, actionExecutor: executor)
            let displays = ["left", "right"]
            let screens = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: displays,
                attributionTable: .init(displays: displays.enumerated().map { index, display in
                    .init(uuid: display, cgFrame: CGRect(x: index * 800, y: 0, width: 800, height: 600))
                }, primaryUUID: "left"))
            store.updateTopology(screens)
            let topology = DisplayTopologyStore(initialSnapshot: screens)
            let ordering = StripOrderStore(defaults: TaskbarMemoryDefaults())
            presenters = zip(displays, views).map { [runtime] display, view in
                TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: store,
                                 displayUUID: display, backgroundMenu: { _, _ in },
                                 contextMenuVisibilityChanged: { _ in })
            }
            runtime.start()
            store.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(), windowInvalidations: windowInvalidations)
        }

        var buttonIDs: [[String]] {
            views.map { $0.taskbarContent.groups.flatMap(\.windows).map(\.item.actionWindowID) }
        }

        func close(_ target: WindowActionIdentity, on index: Int) async {
            views[index].taskbarContent.actions.close(target)
            for task in runtime.pendingActionsForTesting { await task.value }
        }

        func stop() {
            store.stop()
            runtime.stop()
        }
    }
}

extension TaskbarSpaceStoreTests {
    func testKeepsSourceButtonWhenSpaceMembershipArrivesBeforeDisplayAttribution() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        original.windows[moving]?.isOnDesktop = true
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let invalidations = PassthroughSubject<CGWindowID, Never>()
        let observedSpace = Mutex(1)
        let destinationRead = HeldStampMembership(window: identity.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) {
                    destinationRead.wait()
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, $0.identity == identity ? [observedSpace.withLock { $0 }] : [1]) }),
                    failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store,
                                            windowInvalidations: invalidations.eraseToAnyPublisher())
        defer { destinationRead.release.signal(); projection.stop() }
        let source = projection.views[0].taskbarContent
        let destination = projection.views[1].taskbarContent
        let key = "window:window-1"
        await waitUntil { source.buttonViews[key] != nil && store.snapshot.memberships[identity] == [1] }
        let initialButton = try XCTUnwrap(source.buttonViews[key])

        observedSpace.withLock { $0 = 10 }
        invalidations.send(identity.windowID)
        await waitUntil { store.snapshot.memberships[identity] == [10] }
        await flushSnapshotDelivery()
        XCTAssertTrue(source.buttonViews[key] === initialButton, "The newer Space read must not erase the still-visible source button")
        XCTAssertNil(destination.buttonViews[key])

        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { destinationRead.entered.withLock { $0 } }
        await flushSnapshotDelivery()
        XCTAssertTrue(source.buttonViews[key] === initialButton)
        destinationRead.release.signal()
        await waitUntil { source.buttonViews[key] == nil && destination.buttonViews[key] != nil }
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testOrdinaryOverlapConfirmationKeepsButtonThroughProofRefreshAndLoss() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        let displays: Set<String> = ["left", "right"]
        let initialOverlap = WindowDisplayOverlap(displays: displays, revision: 1)
        original.windows[moving]?.isOnDesktop = true
        original.windows[moving]?.displayUUID = "right"
        original.windows[moving]?.displayOverlap = initialOverlap
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let untilRefresh = HeldStampMembership(window: identity.windowID, membership: [1])
        let readsWithoutOverlap = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayOverlap?.revision == 2 }) {
                    untilRefresh.wait()
                }
                let values = requests.map { request -> (WindowSpaceIdentity, Set<Int>) in
                    if request.identity == identity && request.displayOverlap == nil {
                        readsWithoutOverlap.withLock { $0 += 1 }
                        return (request.identity, [10])
                    }
                    return (request.identity, [1])
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: values), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { untilRefresh.release.signal(); projection.stop() }
        let source = projection.views[0].taskbarContent
        let destination = projection.views[1].taskbarContent
        let key = "window:window-1"
        await waitUntil { source.buttonViews[key] != nil }
        let initialButton = try XCTUnwrap(source.buttonViews[key])

        let renewedOverlap = WindowDisplayOverlap(displays: displays, revision: 2)
        var moved = original
        moved.windows[moving]?.displayOverlap = renewedOverlap
        fixture.values.send(moved)
        await waitUntil { untilRefresh.entered.withLock { $0 } }
        await flushSnapshotDelivery()
        XCTAssertTrue(source.buttonViews[key] === initialButton, "Ordinary overlap confirmation must retain the button through its next update")
        untilRefresh.release.signal()
        await waitUntil {
            store.snapshot.alternateDisplay(for: identity, owner: "right", overlap: renewedOverlap,
                                            attachedDisplays: displays) == "left" && source.buttonViews[key] != nil
        }

        moved.windows[moving]?.displayOverlap = nil
        fixture.values.send(moved)
        await waitUntil { projection.runtime.snapshot.windows[moving]?.displayOverlap == nil }
        await flushSnapshotDelivery()
        await settleDisplayTransferReads(store)
        await flushSnapshotDelivery()
        XCTAssertEqual(readsWithoutOverlap.withLock { $0 }, 1, "Losing overlap must refresh the destination membership")
        XCTAssertNil(source.buttonViews[key])
        XCTAssertNotNil(destination.buttonViews[key])
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testUnconfirmedSourcePlacementIsRevokedWhenADisplayDisconnects() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        original.windows[moving]?.isOnDesktop = true
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let delayedTransfer = HeldStampMembership(window: identity.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) {
                    delayedTransfer.wait()
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, $0.displayUUID == "right" ? [10] : [1]) }), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { delayedTransfer.release.signal(); projection.stop() }
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] && store.snapshot.memberships[identity] == [1] }
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { delayedTransfer.entered.withLock { $0 } }
        XCTAssertTrue(store.snapshot.hasRetainedTransferPlacement)

        store.updateTopology(.init(physicalDisplayCount: 1, identifiedDisplayUUIDs: ["left"],
                                   attributionTable: .init(displays: [
                                    .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
                                   ], primaryUUID: "left")))
        XCTAssertFalse(store.snapshot.hasRetainedTransferPlacement, "Disconnecting the destination must revoke provisional placement immediately")
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testExhaustedConfirmationDoesNotLeaveAnInertSourceButton() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        original.windows[moving]?.isOnDesktop = true
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let destinationReads = Mutex(0)
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) {
                    destinationReads.withLock { $0 += 1 }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, [1]) }), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { projection.stop() }
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] && store.snapshot.memberships[identity] == [1] }
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { destinationReads.withLock { $0 } == 2 }
        await settleDisplayTransferReads(store)
        await flushSnapshotDelivery()
        XCTAssertEqual(projection.buttonIDs, [["window-2"], []])
        XCTAssertFalse(store.snapshot.hasRetainedTransferPlacement)
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testKeepsSourceButtonUntilFirstConfirmedDestinationRender() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        let unrelated = try XCTUnwrap(original.orderedWindowIDs.last)
        original.windows.removeValue(forKey: unrelated)
        original.orderedWindowIDs = [moving]
        original.windows[moving]?.isOnDesktop = true
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let gate = HeldStampMembership(window: identity.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) { gate.wait() }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, $0.displayUUID == "right" ? [10] : [1]) }), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { gate.release.signal(); projection.stop() }
        let source = projection.views[0].taskbarContent
        let destination = projection.views[1].taskbarContent
        let key = "window:window-1"
        await waitUntil { source.buttonViews[key] != nil && store.snapshot.memberships[identity] == [1] }
        let originalButton = try XCTUnwrap(source.buttonViews[key])

        var firstConfirmedRender: [Bool]?
        let observation = store.$snapshot.sink { snapshot in
            guard snapshot.memberships[identity] == [10], firstConfirmedRender == nil else { return }
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    if firstConfirmedRender == nil {
                        firstConfirmedRender = [source.buttonViews[key] != nil, destination.buttonViews[key] != nil]
                    }
                }
            }
        }
        defer { observation.cancel() }
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { gate.entered.withLock { $0 } }
        await flushSnapshotDelivery()
        XCTAssertTrue(source.buttonViews[key] === originalButton, "The source button must stay mounted while ownership is unresolved")
        XCTAssertNil(destination.buttonViews[key])
        await projection.close(identity.actionIdentity, on: 0)
        XCTAssertTrue(projection.executor.calls.withLock { $0.isEmpty })

        gate.release.signal()
        await waitUntil { firstConfirmedRender != nil }
        XCTAssertEqual(firstConfirmedRender, [false, true], "The first render after confirmation must show the destination button")
        XCTAssertFalse(gate.timedOut.withLock { $0 })
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testNewButtonRendersOnFirstMembershipTurnWhileTransferIsPending() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        original.windows[moving]?.isOnDesktop = true
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let gate = HeldStampMembership(window: identity.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == identity && $0.displayUUID == "right" }) { gate.wait() }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, $0.displayUUID == "right" ? [10] : [1]) }), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { gate.release.signal(); projection.stop() }
        let destination = projection.views[1].taskbarContent
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] && store.snapshot.memberships[identity] == [1] }
        sendDisplayTransfer(fixture, identities: [identity])
        await waitUntil { gate.entered.withLock { $0 } }

        let added = WindowRecord(id: WindowID(rawValue: "window-3"), appID: AppID(rawValue: "app-3"), pid: 43,
            bundleIdentifier: "test.space.3", title: "Window 3", bounds: nil, status: .inactive, cgWindowID: 3,
            isOnDesktop: true, displayUUID: "right")
        let addedIdentity = try XCTUnwrap(WindowSpaceIdentity(added.actionIdentity))
        var firstConfirmedRender: Bool?
        let observation = store.$snapshot.sink { snapshot in
            guard snapshot.memberships[addedIdentity] == [10], firstConfirmedRender == nil else { return }
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    if firstConfirmedRender == nil {
                        firstConfirmedRender = destination.buttonViews["window:window-3"] != nil
                    }
                }
            }
        }
        defer { observation.cancel() }
        var withAddedWindow = fixture.values.value
        withAddedWindow.windows[added.id] = added
        withAddedWindow.orderedWindowIDs.append(added.id)
        fixture.values.send(withAddedWindow)
        await waitUntil { firstConfirmedRender != nil }
        XCTAssertEqual(firstConfirmedRender, true)
        XCTAssertNil(store.snapshot.memberships[identity])
        XCTAssertNil(destination.buttonViews["window:window-1"])
        XCTAssertFalse(gate.timedOut.withLock { $0 })
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testKeepsSourceButtonWhileOverlapIsRechecked() async throws {
        var original = inventory()
        let moving = try XCTUnwrap(original.orderedWindowIDs.first)
        let displays: Set<String> = ["left", "right"]
        original.windows[moving]?.isOnDesktop = true
        original.windows[moving]?.displayOverlap = .init(displays: displays, revision: 1)
        let identity = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let fixture = SpaceInventory(original)
        let gate = HeldStampMembership(window: identity.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                let reachesDestination = requests.contains { $0.identity == identity && $0.displayOverlap?.revision == 3 }
                if reachesDestination { gate.wait() }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues:
                    requests.map { ($0.identity, $0.identity == identity && reachesDestination ? [10] : [1]) }),
                    failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { gate.release.signal(); projection.stop() }
        let source = projection.views[0].taskbarContent
        let destination = projection.views[1].taskbarContent
        let key = "window:window-1"
        await waitUntil { source.buttonViews[key] != nil && store.snapshot.memberships[identity] == [1] }

        let secondFrame = WindowDisplayOverlap(displays: displays, revision: 2)
        var moved = original
        moved.windows[moving]?.displayUUID = "right"
        moved.windows[moving]?.displayOverlap = secondFrame
        fixture.values.send(moved)
        await waitUntil {
            store.snapshot.alternateDisplay(for: identity, owner: "right", overlap: secondFrame,
                                             attachedDisplays: displays) == "left" && source.buttonViews[key] != nil
        }
        let originalButton = try XCTUnwrap(source.buttonViews[key])

        moved.windows[moving]?.displayOverlap = .init(displays: displays, revision: 3)
        fixture.values.send(moved)
        await waitUntil { gate.entered.withLock { $0 } }
        await flushSnapshotDelivery()
        XCTAssertTrue(source.buttonViews[key] === originalButton, "Refreshing overlapping bounds must keep the source button mounted")
        XCTAssertNil(destination.buttonViews[key])
        await projection.close(identity.actionIdentity, on: 0)
        XCTAssertTrue(projection.executor.calls.withLock { $0.isEmpty })

        gate.release.signal()
        await waitUntil { source.buttonViews[key] == nil && destination.buttonViews[key] != nil }
        XCTAssertFalse(gate.timedOut.withLock { $0 })
        XCTAssertTrue(projection.views.allSatisfy { $0.window == nil })
    }

    func testTopologyChangeHoldsTheReservationUntilItsLayoutsAreObserved() async throws {
        let original = inventory()
        let fixture = SpaceInventory(original)
        let identities = StripItem.openWindows(from: original).compactMap(\.spaceIdentity)
        let moving = try XCTUnwrap(identities.first)
        let sibling = try XCTUnwrap(identities.last)
        let first = HeldStampMembership(window: moving.windowID, membership: [1])
        let refreshedLayouts = HeldStampMembership(window: 0, membership: [])
        let layouts = Mutex(twoDisplayLayouts)
        let refreshArmed = Mutex(false)
        let entries = Mutex<[Int]>([])
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: {
            if refreshArmed.withLock({ $0 }) { refreshedLayouts.wait() }
            return .success(layouts.withLock { $0 })
        }, readMemberships: { requests, captured, _ in
            let left = captured["left"]?.currentSpaceID ?? 0
            if requests.contains(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                let count = entries.withLock { $0.append(left); return $0.count }
                if count == 1 { first.wait() }
            }
            let rows = Dictionary(uniqueKeysWithValues: requests.map {
                ($0.identity, $0.identity == moving && $0.displayUUID == "right" && left == 2 ? Set([10]) : Set([left]))
            })
            return .success(.init(memberships: rows, failures: []))
        })
        store.start(snapshots: fixture.snapshots)
        defer { first.release.signal(); refreshedLayouts.release.signal(); store.stop() }
        await waitUntil { store.snapshot.memberships.count == 2 }
        await settleDisplayTransferReads(store)
        sendDisplayTransfer(fixture, identities: [moving])
        await waitUntil { first.entered.withLock { $0 } }
        let initialWork = store.pendingWorkForTesting
        first.release.signal()
        for task in initialWork { await task.value }
        XCTAssertEqual(entries.withLock { $0 }, [1])

        refreshArmed.withLock { $0 = true }
        layouts.withLock { $0["left"] = .init(orderedSpaceIDs: [1, 2], fullscreenSpaceIDs: [], currentSpaceID: 2) }
        let screens = ScreenTopologySnapshot(physicalDisplayCount: 2, identifiedDisplayUUIDs: ["left", "right"],
                                            attributionTable: .init(displays: [], primaryUUID: "left"))
        store.updateTopology(screens)
        await waitUntil { refreshedLayouts.entered.withLock { $0 } }
        var windows = fixture.values.value
        windows.windows[sibling.actionIdentity.windowID]?.isOnDesktop = true
        fixture.values.send(windows)
        await flushSnapshotDelivery()
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(entries.withLock { $0 }, [1])
        XCTAssertNil(store.snapshot.memberships[moving])

        refreshedLayouts.release.signal()
        await waitUntil { store.snapshot.memberships[moving] == [10] }
        await settleDisplayTransferReads(store)
        XCTAssertEqual(entries.withLock { $0 }, [1, 2])
        XCTAssertFalse(first.timedOut.withLock { $0 } || refreshedLayouts.timedOut.withLock { $0 })
    }
}

extension TaskbarSpaceStoreTests {
    func testFreshOverlapDuringTheInitialReadDoesNotStrandTheDestinationTransfer() async throws {
        let original = inventory()
        let fixture = SpaceInventory(original)
        let moving = try XCTUnwrap(StripItem.openWindows(from: original).first?.spaceIdentity)
        let window = moving.actionIdentity.windowID
        let initialRead = HeldStampMembership(window: moving.windowID, membership: [10])
        let layouts = twoDisplayLayouts
        let entries = Mutex(0)
        let store = TaskbarSpaceStore(notifications: NotificationCenter(), readLayouts: { .success(layouts) },
            readMemberships: { requests, _, _ in
                if requests.contains(where: { $0.identity == moving && $0.displayUUID == "right" }) {
                    if entries.withLock({ $0 += 1; return $0 }) == 1 { initialRead.wait() }
                }
                return .success(.init(memberships: Dictionary(uniqueKeysWithValues: requests.map {
                    ($0.identity, $0.identity == moving && $0.displayUUID == "right" ? [10] : [1])
                }), failures: []))
            })
        let projection = TransferProjection(inventory: fixture, store: store)
        defer { initialRead.release.signal(); projection.stop() }
        await waitUntil { projection.buttonIDs == [["window-1", "window-2"], []] }
        var updated = fixture.values.value
        updated.windows[window]?.displayUUID = "right"
        updated.windows[window]?.displayOverlap = .init(displays: ["left", "right"], revision: 1)
        fixture.values.send(updated)
        await waitUntil { initialRead.entered.withLock { $0 } }

        updated.windows[window]?.displayOverlap = .init(displays: ["left", "right"], revision: 2)
        fixture.values.send(updated)
        await waitUntil { projection.runtime.snapshot.windows[window]?.displayOverlap?.revision == 2 }
        await flushSnapshotDelivery()
        await flushSnapshotDelivery()
        XCTAssertNil(store.snapshot.memberships[moving])
        await projection.close(moving.actionIdentity, on: 0)
        await projection.close(moving.actionIdentity, on: 1)
        XCTAssertTrue(projection.executor.calls.withLock { $0.isEmpty })

        initialRead.release.signal()
        await waitUntil { projection.buttonIDs == [["window-2"], ["window-1"]] }
        await projection.close(moving.actionIdentity, on: 0)
        await projection.close(moving.actionIdentity, on: 1)
        XCTAssertEqual(projection.executor.calls.withLock { $0 }, [window])
        XCTAssertEqual(store.snapshot.memberships[moving], [10])
        XCTAssertEqual(entries.withLock { $0 }, 1)
        XCTAssertFalse(initialRead.timedOut.withLock { $0 })
    }
}
