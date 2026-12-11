import AppKit
import ApplicationServices
import Combine
import Synchronization
import XCTest

@MainActor
final class WindowHeightFallbackTests: XCTestCase {
    private static let display = WindowAdjustmentDisplay(
        frame: CGRect(x: 0, y: 0, width: 1800, height: 1169),
        visibleFrame: CGRect(x: 0, y: 39, width: 1800, height: 1130),
        panelFrame: CGRect(x: 0, y: 1137, width: 1800, height: 32), displayUUID: "left")
    private static let full = CGRect(x: 0, y: 39, width: 1800, height: 1130)
    private static let clear = CGRect(x: 0, y: 39, width: 1800, height: 1098)
    private static let shifted = CGRect(x: 80, y: 71, width: 700, height: 1098)

    private final class Clock: Sendable {
        private struct Delivery: Sendable {
            let queue: DispatchQueue
            let fire: @Sendable () -> Void
        }

        private let delivery = Mutex<Delivery?>(nil)
        let installs = Mutex(0)
        let cancellations = Mutex(0)

        func install(queue: DispatchQueue, fire: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
            installs.withLock { $0 += 1 }
            delivery.withLock { $0 = Delivery(queue: queue, fire: fire) }
            return { [self] in
                cancellations.withLock { $0 += 1 }
                delivery.withLock { $0 = nil }
            }
        }

        func tick() async {
            guard let delivery = delivery.withLock({ $0 }) else { return }
            await withCheckedContinuation { continuation in
                delivery.queue.async {
                    delivery.fire()
                    continuation.resume()
                }
            }
        }
    }

    private struct Inputs: Sendable {
        var context: WindowHeightFallbackContext?
        var rows: [OnScreenWindow]? = []
        var snapshots = 0
        var leftMouseButtonDown = false
        var leftMouseButtonReads = 0
        var frameReads = 0
        var resolutions: [OnScreenWindow] = []
        var nextCapture: (@Sendable () -> Void)?
        var nextRead: (@Sendable () -> Void)?
        var reuseFirst = false
        var knownPositionElement: AXElementKey?
        var membershipRevision: UInt64?
        var nextIdentityCheck: (@Sendable () -> Void)?
    }

    private final class InputStore: Sendable {
        private let state: Mutex<Inputs>

        init(_ inputs: Inputs) { state = Mutex(inputs) }

        func withLock<Value>(_ body: (inout Inputs) -> Value) -> Value {
            state.withLock { body(&$0) }
        }
    }

    @MainActor
    private final class Fixture {
        let desktop: BehaviorDesktop
        let inputs: InputStore
        let clock = Clock()
        let controller: WindowHeightFallback
        let poller: OnScreenWindowPoller

        init(desktop: BehaviorDesktop = BehaviorDesktop(),
             readOverride: (@Sendable (AXElementKey) -> CGRect?)? = nil,
             writeOverride: (@Sendable (HeightWriteAction, AXElementKey) -> AXError)? = nil,
             finalContext: (@Sendable () -> WindowHeightFallbackContext?)? = nil,
             startImmediately: Bool = true,
             displays: [WindowAdjustmentDisplay] = [WindowHeightFallbackTests.display],
             replacement: AXElementKey = AXElementKey(e: AXUIElementCreateApplication(-40999)),
             membership: (@Sendable (HeightFallbackProof, String, Int) -> Bool?)? = nil,
             readNativeDesktop: @escaping @Sendable (HeightFallbackProof, Int) -> Bool? = { _, _ in nil }) {
            self.desktop = desktop
            let desktopIDs = Dictionary(uniqueKeysWithValues: displays.compactMap(\.displayUUID).map { ($0, 1) })
            let context = WindowHeightFallbackContext(epoch: 1, displays: displays, desktopIDs: desktopIDs)
            let inputs = InputStore(Inputs(context: context))
            self.inputs = inputs
            let reader = AXWindowReader(accessibility: desktop)
            let read: @Sendable (AXElementKey) -> CGRect? = readOverride ?? { element in
                let frame = desktop.heightCommitFrame(element)
                let hook = inputs.withLock { state in
                    state.frameReads += 1
                    defer { state.nextRead = nil }
                    return state.nextRead
                }
                hook?()
                return frame
            }
            let write: @Sendable (HeightWriteAction, AXElementKey) -> AXError = writeOverride ?? { action, element in
                switch action {
                case .size(let size): reader.writeWindowSize(size, to: element.e)
                case .position(let point): reader.writeWindowPosition(point, to: element.e)
                }
            }
            let mouseDown: @Sendable () -> Bool = {
                inputs.withLock { state in
                    state.leftMouseButtonReads += 1
                    return state.leftMouseButtonDown
                }
            }
            poller = OnScreenWindowPoller(capture: {
                let (rows, hook) = inputs.withLock { state in
                    state.snapshots += 1
                    defer { state.nextCapture = nil }
                    return (state.rows, state.nextCapture)
                }
                hook?()
                return rows.map(OnScreenWindowSnapshot.init(windows:))
            }, parents: { _ in [:] }, schedule: clock.install)
            controller = WindowHeightFallback(readFrame: read, write: write, context: {
                inputs.withLock { $0.context }
            }, finalContext: finalContext, resolve: { row, context in
                let replaced = inputs.withLock { state in
                    state.resolutions.append(row)
                    return state.reuseFirst && row.windowID == 1001
                }
                guard let element = desktop.elements[row.windowID], let generation = desktop.generation(row.pid)
                else { return .unknown }
                return .ready(HeightFallbackProof(
                    key: HeightWriteKey(pid: row.pid, generation: generation, windowID: row.windowID),
                    element: replaced ? replacement : AXElementKey(e: element), context: context))
            }, isCurrent: { proof in
                let hook = inputs.withLock { state in
                    defer { state.nextIdentityCheck = nil }
                    return state.nextIdentityCheck
                }
                hook?()
                if inputs.withLock({ $0.reuseFirst }), proof.key.windowID == 1001 { return proof.element == replacement }
                return desktop.generation(proof.key.pid) == proof.key.generation
            }, isCurrentPosition: { proof in
                inputs.withLock { $0.knownPositionElement.map { $0 == proof.element } ?? true }
            }, membership: { proof, uuid, desktop in
                inputs.withLock { state in
                    let matches = state.knownPositionElement.map { $0 == proof.element } ?? true
                    let confirmed: Bool?
                    if !matches {
                        confirmed = false
                    } else if let membership {
                        confirmed = membership(proof, uuid, desktop)
                    } else {
                        confirmed = state.context?.desktopIDs[uuid] == desktop
                    }
                    return HeightFallbackMembership(confirmed: confirmed, revision: state.membershipRevision)
                }
            }, isLeftMouseButtonDown: mouseDown, readNativeDesktop: readNativeDesktop)
            if startImmediately { start() }
        }

        func start(receiveInventory: @escaping @Sendable (AppTrackerCGWindowSnapshot) -> Void = { _ in }) {
            controller.start()
            poller.start { [controller] sample in
                receiveInventory(sample.inventory)
                controller.accept(sample)
            }
        }

        func stop() {
            poller.stop()
            controller.stop()
        }

        func frames(_ entries: [(CGWindowID, CGRect, CGRect)]) {
            desktop.state.withLock { state in
                for (id, _, ax) in entries { state.windows[id]?.bounds = ax }
            }
            inputs.withLock {
                $0.rows = entries.map { id, cg, _ in
                    OnScreenWindow(windowID: id, pid: -41000, layer: 0, bounds: cg)
                }
            }
        }

        func tick(_ count: Int = 1) async {
            for _ in 0..<count {
                await clock.tick()
                await controller.drainForTesting()
            }
        }

        var sizes: [CGSize] { desktop.state.withLock { $0.requestedSizes } }
        var positions: [CGPoint] { desktop.state.withLock { $0.requestedPositions } }
    }

    func testPollGeometry() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let shifted = CGRect(x: 80, y: 71, width: 700, height: 1110)
        fixture.frames([(1001, shifted, shifted)])
        await fixture.tick()
        XCTAssertEqual(fixture.positions, [CGPoint(x: 80, y: 39)])
        let correctedTop = CGRect(x: 80, y: 39, width: 700, height: 1110)
        fixture.frames([(1001, correctedTop, correctedTop)])
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [CGSize(width: 700, height: 1098)])
        for top in [40, 70, 72] {
            let other = CGRect(x: 80, y: top, width: 700, height: 1100)
            fixture.frames([(1001, other, other)])
            await fixture.tick()
        }
        let touching = CGRect(x: 110, y: 39, width: 600, height: 1098)
        fixture.frames([(1001, touching, touching)])
        await fixture.tick()
        XCTAssertEqual(fixture.positions.count, 1)
        XCTAssertEqual(fixture.sizes.count, 1)
    }

    func testInventoryReceivesSamplesWhileHeightAdjustmentPausesDuringDrag() async {
        let fixture = Fixture(startImmediately: false)
        defer { fixture.stop() }
        let inventoryFrames = Mutex<[CGRect]>([])
        fixture.start { inventory in
            guard let frame = inventory.boundsByWindowID[1001] else { return }
            inventoryFrames.withLock { $0.append(frame) }
        }
        fixture.frames([(1001, Self.full, Self.full)])
        fixture.inputs.withLock { $0.leftMouseButtonDown = true }

        await fixture.tick()
        let movedFrame = Self.full.offsetBy(dx: 1800, dy: 0)
        fixture.frames([(1001, movedFrame, movedFrame)])
        await fixture.tick()

        XCTAssertEqual(inventoryFrames.withLock { $0 }, [Self.full, movedFrame])
        XCTAssertEqual(fixture.inputs.withLock { $0.leftMouseButtonReads }, 2)
        XCTAssertTrue(fixture.inputs.withLock { $0.resolutions.isEmpty })
        XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, 0)
        XCTAssertTrue(fixture.sizes.isEmpty)
        XCTAssertTrue(fixture.positions.isEmpty)

        fixture.frames([(1001, Self.full, Self.full)])
        fixture.inputs.withLock { $0.leftMouseButtonDown = false }
        await fixture.tick()

        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testPressDuringCaptureSkipsQueuedAdjustmentsUntilNextPoll() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let inputs = fixture.inputs
        fixture.frames([(1001, Self.full, Self.full), (1002, Self.full, Self.full)])
        inputs.withLock {
            $0.nextCapture = { inputs.withLock { $0.leftMouseButtonDown = true } }
        }

        await fixture.tick()

        XCTAssertTrue(inputs.withLock { $0.resolutions.isEmpty })
        XCTAssertTrue(fixture.sizes.isEmpty)

        inputs.withLock { $0.leftMouseButtonDown = false }
        await fixture.tick()

        XCTAssertEqual(fixture.sizes, [Self.clear.size, Self.clear.size])
    }

    func testPressDuringAXReadPreventsWriteAndLaterAdjustment() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let inputs = fixture.inputs
        fixture.frames([(1001, Self.full, Self.full), (1002, Self.full, Self.full)])
        inputs.withLock {
            $0.nextRead = { inputs.withLock { $0.leftMouseButtonDown = true } }
        }

        await fixture.tick()

        XCTAssertEqual(inputs.withLock { $0.resolutions.map(\.windowID) }, [1001])
        XCTAssertTrue(fixture.sizes.isEmpty)
    }

    func testPollRechecksOnEveryTick() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.desktop.state.withLock { $0.rejectSizeAsUnsupported = true }
        let both: [(CGWindowID, CGRect, CGRect)] = [(1001, Self.full, Self.full), (1002, Self.full, Self.full)]
        fixture.frames(both)
        await fixture.tick()
        XCTAssertEqual(fixture.sizes.count, 2)
        await fixture.tick(20)
        XCTAssertEqual(fixture.sizes.count, 42)
        let reads = fixture.inputs.withLock { $0.frameReads }
        fixture.frames([(1001, Self.clear, Self.full)])
        await fixture.tick(25)
        XCTAssertEqual(fixture.sizes.count, 42)
        XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, reads)
    }

    func testPollUsesLatestProof() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let entered = expectation(description: "First AX read held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        fixture.inputs.withLock {
            $0.nextRead = {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        fixture.frames([(1001, Self.full, Self.clear), (1002, Self.full, Self.full)])
        await fixture.clock.tick()
        await fulfillment(of: [entered], timeout: 1)
        fixture.frames([(1001, Self.full, Self.clear), (1002, Self.full, Self.full)])
        await fixture.clock.tick()
        release.signal()
        await fixture.controller.drainForTesting()
        let attempts = fixture.desktop.state.withLock { $0.writes }
        XCTAssertEqual(attempts, ["1002:AXSize"])
    }

    func testSnapshotArrivingDuringSetterReconsidersWindowAfterItsPeer() async throws {
        let desktop = BehaviorDesktop()
        let first = AXElementKey(e: try XCTUnwrap(desktop.elements[1001]))
        let second = AXElementKey(e: try XCTUnwrap(desktop.elements[1002]))
        let entered = expectation(description: "First setter")
        let release = DispatchSemaphore(value: 0)
        let writes = Mutex<[AXElementKey]>([])
        let fixture = Fixture(desktop: desktop, writeOverride: { _, element in
            let index = writes.withLock { values in
                values.append(element)
                return values.count
            }
            if index == 1 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 2)
            }
            return .cannotComplete
        })
        defer { release.signal(); fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full), (1002, Self.full, Self.full)])
        await fixture.clock.tick()
        await fulfillment(of: [entered], timeout: 1)
        await fixture.clock.tick()
        release.signal()
        await fixture.controller.drainForTesting()
        XCTAssertEqual(writes.withLock { $0 }, [first, second, first])
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, 2)
    }

    func testReorderedSnapshotResumesAfterSurvivingCandidateAndVisitsEachWindowOnce() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.frames([(1001, Self.full, Self.clear), (1002, Self.full, Self.clear)])
        let rows: [OnScreenWindow] = [2001, 1001, 1002, 1002].map {
            OnScreenWindow(windowID: $0, pid: $0 == 2001 ? -42000 : -41000, layer: 0, bounds: Self.full)
        }
        fixture.inputs.withLock { state in
            state.nextRead = { [controller = fixture.controller] in
                controller.accept(.init(capturedAt: .now, windows: .init(windows: rows), inventory: .failed))
            }
        }
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions.map(\.windowID) }, [1001, 1002, 2001, 1001])
    }

    func testMovingWindowOffDesktopDuringAXReadRefusesTheWrite() async {
        let membership = Mutex<Bool?>(true)
        let fixture = Fixture(membership: { _, _, _ in membership.withLock { $0 } })
        defer { fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        fixture.inputs.withLock { $0.nextRead = { membership.withLock { $0 = false } } }
        await fixture.tick()
        XCTAssertTrue(fixture.sizes.isEmpty)
        membership.withLock { $0 = true }
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testRevokedMembershipDuringAXReadDoesNotRepeatNativeSpaceRead() async {
        let lookups = Mutex(0)
        let fixture = Fixture(membership: { _, _, _ in nil }, readNativeDesktop: { _, _ in
            lookups.withLock { $0 += 1 }
            return true
        })
        defer { fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        let inputs = fixture.inputs
        inputs.withLock { $0.nextRead = { inputs.withLock { $0.membershipRevision = 2 } } }
        await fixture.tick()
        XCTAssertTrue(fixture.sizes.isEmpty)
        XCTAssertEqual(lookups.withLock { $0 }, 1)
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
        XCTAssertEqual(lookups.withLock { $0 }, 2)
    }

    func testNativeAdmissionKeepsExactIdentityAndDesktopDecision() throws {
        let desktop = BehaviorDesktop()
        let source = try XCTUnwrap(desktop.state.withLock { $0.windows[1001] })
        let identity = try XCTUnwrap(WindowSpaceIdentity(source.actionIdentity))
        let element = AXElementKey(e: try XCTUnwrap(desktop.elements[1001]))
        let replacement = AXElementKey(e: AXUIElementCreateApplication(-81001))
        let liveElement = Mutex(element)
        let confirmed = Mutex<Bool?>(false)
        let nativeReads = Mutex(0)
        let resolver = NativeHeightFallbackResolver(accessibility: desktop, system: desktop, inventory: { _ in
            .ordinary(identity, liveElement.withLock { $0 })
        }, confirmedDesktop: { _, _, _, _ in HeightFallbackMembership(confirmed: confirmed.withLock { $0 }) },
            spaceIDs: { _ in
            nativeReads.withLock { $0 += 1 }
            liveElement.withLock { $0 = replacement }
            return [1]
        })
        let context = WindowHeightFallbackContext(epoch: 1, displays: [Self.display], desktopIDs: ["left": 1])
        guard case .ready(let proof) = resolver.resolve(
            OnScreenWindow(windowID: 1001, pid: -41000, layer: 0, bounds: Self.full), context: context
        ) else { return XCTFail("The injected native owner and exact inventory element should be admitted") }
        XCTAssertFalse(resolver.membership(proof, display: "left", desktop: 1)
            .permits(using: { resolver.readNativeDesktop(proof, desktop: 1) }))
        XCTAssertEqual(nativeReads.withLock { $0 }, 0)
        confirmed.withLock { $0 = nil }
        XCTAssertTrue(resolver.membership(proof, display: "left", desktop: 1)
            .permits(using: { resolver.readNativeDesktop(proof, desktop: 1) }))
        XCTAssertFalse(resolver.isCurrent(proof))
        XCTAssertEqual(nativeReads.withLock { $0 }, 1)
    }

    private static func makeOrchestrator(runtime: AppRuntime, screen: NSScreen, displayID: String, fixture: Fixture,
                                         order: StripOrderStore = StripOrderStore(defaults: TaskbarMemoryDefaults()),
                                         topology: DisplayTopologyStore? = nil, primaryFallback: Bool = false,
                                         startCoordinator: ((PanelCoordinator) -> Bool)? = nil) -> TaskbarScreenOrchestrator {
        let snapshot = ScreenTopologySnapshot(physicalDisplayCount: primaryFallback ? 2 : 1,
            identifiedDisplayUUIDs: [displayID], attributionTable: .init(
                displays: [.init(uuid: displayID, cgFrame: screen.frame)], primaryUUID: primaryFallback ? nil : displayID))
        return TaskbarScreenOrchestrator(runtime: runtime, stripOrderStore: order,
            displayTopologyStore: topology ?? DisplayTopologyStore(initialSnapshot: snapshot),
            spaceStore: TaskbarSpaceStore(read: { _ in nil }, notifications: NotificationCenter(), pollInterval: 0),
            topologySnapshotProvider: { snapshot }, startCoordinator: startCoordinator ?? { coordinator in
                coordinator.dockPanel = PanelLifecycleTests.DetachedDockPanel(
                    contentRect: TaskbarMetrics.panelFrame(on: screen.frame),
                    styleMask: .borderless, backing: .buffered, defer: true)
                return true
            }, windowPoller: fixture.poller, makeHeightFallback: { _ in fixture.controller })
    }

    private static func flushPanelChanges() async {
        for _ in 0..<3 {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }

    @MainActor
    private final class GameInventory: WindowInventoryTracking {
        let tracker: AppTracker
        var snapshots: AnyPublisher<DockSnapshot, Never> { tracker.snapshots }

        init(display: String, frame: CGRect, table: WindowDisplayAttribution.Table) {
            tracker = AppTracker(cgSnapshotProvider: { .failed }, frontmostPIDProvider: { 42 },
                displayTableProvider: { table }, workspaceNotifications: NotificationCenter())
            let seat = WindowEntry(cgWindowID: 73, token: "game", title: "Game", bounds: frame,
                isMinimized: false, isFocused: true, everSeenVisible: true, displayUUID: display)
            tracker.installFixtureForTesting(AppEntry(pid: 42, bundleIdentifier: BorderlessFullscreenGame.bundleIdentifier,
                appName: "Game", activationPolicy: .regular, executablePath: nil, windowsByID: [73: seat],
                windowOrder: [73], isHidden: false, processGeneration: ProcessGeneration(timeval(tv_sec: 1, tv_usec: 2))))
            tracker.rebuildSnapshotForTesting(onScreenCGIDs: [73])
        }

        func start() {}
        func stop() { tracker.stop() }
        func resetOnScreenInventory() { tracker.resetOnScreenInventory() }
        func acceptOnScreenInventory(_ snapshot: AppTrackerCGWindowSnapshot, capturedAt: ContinuousClock.Instant) {
            tracker.acceptOnScreenInventory(snapshot, capturedAt: capturedAt)
        }
        func acceptBorderlessFrame(_ frame: CGRect?, for target: WindowActionIdentity, capturedAt: ContinuousClock.Instant) {
            tracker.acceptBorderlessFrame(frame, for: target, capturedAt: capturedAt)
        }
    }

    func testBorderlessGameReleasesLastPanelOnResizeWithoutFullPollOrHeightAdjustment() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let display = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let full = CGRect(origin: .zero, size: screen.frame.size)
        let small = full.insetBy(dx: 80, dy: 80)
        let topology = ScreenTopologySnapshot(physicalDisplayCount: 1, identifiedDisplayUUIDs: [display],
            attributionTable: .init(displays: [.init(uuid: display, cgFrame: full)], primaryUUID: display))
        let inventory = GameInventory(display: display, frame: small, table: topology.attributionTable)
        let runtime = AppRuntime(tracker: inventory)
        let spaceStore = TaskbarSpaceStore(read: { _ in
            .init(layouts: [display: .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)])
        }, notifications: NotificationCenter())
        let fixture = Fixture(startImmediately: false)
        let captures = Mutex(0)
        let probes = Mutex<[CGWindowID]>([])
        let observed = Mutex<CGRect?>(full)
        let poller = OnScreenWindowPoller(capture: {
            captures.withLock { $0 += 1 }
            return .init(windows: [.init(windowID: 73, pid: 42, layer: 0, bounds: full)])
        }, parents: { _ in [73: 0] }, readWindow: { id in
            probes.withLock { $0.append(id) }
            guard let frame = observed.withLock({ $0 }) else { return nil }
            return [[kCGWindowNumber as String: id, kCGWindowOwnerPID as String: 42,
                     kCGWindowLayer as String: 0, kCGWindowIsOnscreen as String: true,
                     kCGWindowBounds as String: frame.dictionaryRepresentation]]
        }, schedule: fixture.clock.install)
        let orchestrator = TaskbarScreenOrchestrator(runtime: runtime,
            stripOrderStore: StripOrderStore(defaults: TaskbarMemoryDefaults()),
            displayTopologyStore: DisplayTopologyStore(initialSnapshot: topology), spaceStore: spaceStore,
            topologySnapshotProvider: { topology }, startCoordinator: { controller in
                controller.dockPanel = PanelLifecycleTests.DetachedDockPanel(
                    contentRect: TaskbarMetrics.panelFrame(on: screen.frame),
                    styleMask: .borderless, backing: .buffered, defer: true)
                return true
            }, windowPoller: poller, makeHeightFallback: { _ in fixture.controller })
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.start()
        let panel = try XCTUnwrap(orchestrator.units.first?.coordinator)
        let deadline = ContinuousClock.now + .seconds(2)
        while !panel.panelsAreVisible, ContinuousClock.now < deadline { await Task.yield() }
        await Self.flushPanelChanges()
        XCTAssertTrue(panel.panelsAreVisible)
        await fixture.tick()
        await Self.flushPanelChanges()
        XCTAssertFalse(panel.panelsAreVisible)
        let mouseReads = fixture.inputs.withLock { $0.leftMouseButtonReads }
        await fixture.tick()
        observed.withLock { $0 = nil }
        await fixture.tick()
        XCTAssertFalse(panel.panelsAreVisible)
        observed.withLock { $0 = small }
        await fixture.tick()
        await Self.flushPanelChanges()
        XCTAssertEqual(probes.withLock { $0 }, [73, 73, 73])
        XCTAssertEqual(captures.withLock { $0 }, 1)
        XCTAssertEqual(fixture.inputs.withLock { $0.leftMouseButtonReads }, mouseReads)
        XCTAssertTrue(panel.panelsAreVisible)

        await fixture.tick()
        await Self.flushPanelChanges()
        XCTAssertEqual(captures.withLock { $0 }, 2)
        XCTAssertFalse(panel.panelsAreVisible)
        var app = try XCTUnwrap(inventory.tracker.fixtureAppForTesting(pid: 42))
        app.windowsByID[73]?.isFocused = false
        inventory.tracker.installFixtureForTesting(app)
        inventory.tracker.rebuildSnapshotForTesting(onScreenCGIDs: [73])
        await Self.flushPanelChanges()
        XCTAssertTrue(panel.panelsAreVisible)
        await fixture.tick()
        XCTAssertEqual(captures.withLock { $0 }, 3)
        XCTAssertEqual(probes.withLock { $0 }.count, 3)
        orchestrator.stop()
        await fixture.tick()
        XCTAssertEqual(captures.withLock { $0 }, 3)
    }

    func testBorderlessWatchUsesGeometryWhenVisibilityIsOmittedAndHonorsExplicitAbsence() async {
        let clock = Clock()
        let full = Self.full
        let restored = Self.clear
        let changes = Mutex<[CGRect?]>([])
        let sample = Mutex((frame: full, visible: Optional<Bool>.none))
        let poller = OnScreenWindowPoller(capture: { XCTFail("Unexpected full capture"); return nil },
            readWindow: { id in
                let current = sample.withLock { $0 }
                var row: [String: Any] = [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: 42,
                    kCGWindowLayer as String: 0, kCGWindowBounds as String: current.frame.dictionaryRepresentation]
                row[kCGWindowIsOnscreen as String] = current.visible
                return [row]
            }, schedule: clock.install)
        defer { poller.stop() }
        poller.watchWindow(73, pid: 42, frame: full) { frame, _ in changes.withLock { $0.append(frame) } }
        await clock.tick()
        XCTAssertTrue(changes.withLock { $0.isEmpty })
        sample.withLock { $0.frame = restored }
        await clock.tick()
        sample.withLock { $0 = (full, false) }
        await clock.tick()
        XCTAssertEqual(changes.withLock { $0 }, [restored, nil])
    }

    func testHeightPollingTracksAggregatePanelVisibility() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let displayID = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let rightDisplay = WindowAdjustmentDisplay(frame: Self.display.frame.offsetBy(dx: 1800, dy: 0),
            visibleFrame: Self.display.visibleFrame.offsetBy(dx: 1800, dy: 0),
            panelFrame: Self.display.panelFrame?.offsetBy(dx: 1800, dy: 0), displayUUID: "right")
        let fixture = Fixture(startImmediately: false, displays: [Self.display, rightDisplay])
        let runtime = AppRuntime(tracker: BehaviorInventory(fixture.desktop))
        let orchestrator = Self.makeOrchestrator(runtime: runtime, screen: screen, displayID: displayID,
                                                 fixture: fixture, primaryFallback: true)
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.start()
        let left = try XCTUnwrap(orchestrator.units.first { $0.key == nil }?.coordinator)
        let right = try XCTUnwrap(orchestrator.units.first { $0.key == displayID }?.coordinator)
        await Self.flushPanelChanges()
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 0)
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.leftMouseButtonReads }, 0)

        left.applySpaceFullscreen(false, source: "left-desktop")
        await Self.flushPanelChanges()
        XCTAssertTrue(left.panelsAreVisible)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)
        left.applySpaceFullscreen(true, source: "left-fullscreen")
        right.applySpaceFullscreen(false, source: "right-desktop")
        await Self.flushPanelChanges()
        XCTAssertFalse(left.panelsAreVisible)
        XCTAssertTrue(right.panelsAreVisible)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)
        XCTAssertEqual(fixture.clock.cancellations.withLock { $0 }, 0)

        let hiddenLeft = WindowAdjustmentDisplay(frame: Self.display.frame, visibleFrame: Self.display.visibleFrame,
                                                 panelFrame: nil, displayUUID: "left")
        fixture.inputs.withLock {
            $0.context?.displays = [hiddenLeft, rightDisplay]
            $0.context?.desktopIDs = ["right": 1]
        }
        let rightFrame = Self.full.offsetBy(dx: 1800, dy: 0)
        fixture.frames([(1001, Self.full, Self.full), (1002, rightFrame, rightFrame)])
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions.map(\.windowID) }, [1002])

        right.applySpaceFullscreen(true, source: "right-fullscreen")
        await Self.flushPanelChanges()
        XCTAssertEqual(fixture.clock.cancellations.withLock { $0 }, 1)
        let mouseReads = fixture.inputs.withLock { $0.leftMouseButtonReads }
        let captures = fixture.inputs.withLock { $0.snapshots }
        await fixture.tick(2)
        XCTAssertEqual(fixture.inputs.withLock { $0.leftMouseButtonReads }, mouseReads)
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, captures)

        right.applySpaceFullscreen(false, source: "right-desktop-again")
        await Self.flushPanelChanges()
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 2)
        orchestrator.stop()
        right.applySpaceFullscreen(true, source: "terminal-hide")
        right.applySpaceFullscreen(false, source: "terminal-show")
        await Self.flushPanelChanges()
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 2)
        XCTAssertEqual(fixture.clock.cancellations.withLock { $0 }, 2)
    }

    func testFullscreenHideRejectsHeldHeightWrite() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let displayID = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let fixture = Fixture(startImmediately: false)
        let runtime = AppRuntime(tracker: BehaviorInventory(fixture.desktop))
        let orchestrator = Self.makeOrchestrator(runtime: runtime, screen: screen, displayID: displayID, fixture: fixture)
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.start()
        let panel = try XCTUnwrap(orchestrator.units.first?.coordinator)
        panel.applySpaceFullscreen(false, source: "desktop")
        await Self.flushPanelChanges()
        XCTAssertTrue(panel.panelsAreVisible)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)

        for holdCapture in [false, true] {
            let entered = expectation(description: holdCapture ? "Capture held" : "AX read held")
            let release = DispatchSemaphore(value: 0)
            let didTimeOut = Mutex(false)
            let hold: @Sendable () -> Void = {
                entered.fulfill()
                if release.wait(timeout: .now() + 4) == .timedOut { didTimeOut.withLock { $0 = true } }
            }
            fixture.frames([(1001, Self.full, Self.full)])
            fixture.inputs.withLock {
                if holdCapture { $0.nextCapture = hold }
                else { $0.nextRead = hold }
            }
            let previousSizes = fixture.sizes
            let previousResolutions = fixture.inputs.withLock { $0.resolutions.count }
            let tick = Task { await fixture.clock.tick() }
            await fulfillment(of: [entered], timeout: 1)
            panel.applySpaceFullscreen(true, source: "fullscreen")
            XCTAssertFalse(panel.panelsAreVisible)
            panel.applySpaceFullscreen(false, source: "same-desktop")
            XCTAssertTrue(panel.panelsAreVisible)
            release.signal()
            await tick.value
            await fixture.controller.drainForTesting()
            XCTAssertFalse(didTimeOut.withLock { $0 })
            XCTAssertEqual(fixture.sizes, previousSizes)
            if holdCapture { XCTAssertEqual(fixture.inputs.withLock { $0.resolutions.count }, previousResolutions) }
            XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)
            XCTAssertEqual(fixture.clock.cancellations.withLock { $0 }, 0)

            fixture.frames([(1001, Self.full, Self.full)])
            await fixture.tick()
            XCTAssertEqual(fixture.sizes.count, previousSizes.count + 1)
            XCTAssertEqual(fixture.sizes.last, Self.clear.size)
        }
    }

    func testRejectedPanelShowDoesNotStartHeightPolling() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let displayID = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let fixture = Fixture(startImmediately: false)
        let runtime = AppRuntime(tracker: BehaviorInventory(fixture.desktop))
        let orchestrator = Self.makeOrchestrator(runtime: runtime, screen: screen, displayID: displayID,
                                                fixture: fixture, startCoordinator: { coordinator in
            coordinator.setupDockPanel(makeDockPanel: { frame in
                PanelLifecycleTests.DetachedDockPanel(contentRect: frame, styleMask: .borderless,
                                                       backing: .buffered, defer: true)
            })
        })
        defer { orchestrator.stop(); runtime.stop() }
        runtime.start()
        orchestrator.start()
        let unit = try XCTUnwrap(orchestrator.units.first?.coordinator)
        let panel = try XCTUnwrap(unit.dockPanel as? PanelLifecycleTests.DetachedDockPanel)
        unit.applySpaceFullscreen(false, source: "desktop")
        XCTAssertTrue(unit.hasPendingPanelShow)
        unit.dockPanel = nil
        await Self.flushPanelChanges()
        XCTAssertFalse(unit.hasPendingPanelShow)
        XCTAssertFalse(panel.ordered)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 0)

        unit.dockPanel = panel
        unit.applyPanelVisibility()
        XCTAssertTrue(unit.hasPendingPanelShow)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 0)
        await Self.flushPanelChanges()
        XCTAssertTrue(panel.ordered)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)
    }

    func testRuntimeHasOneAdjustmentTrigger() async throws {
        _ = NSApplication.shared
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first)
        let displayID = try XCTUnwrap(DisplayIdentity.uuidString(for: screen))
        let fixture = Fixture(startImmediately: false)
        let runtime = AppRuntime(tracker: BehaviorInventory(fixture.desktop))
        let orchestrator = Self.makeOrchestrator(runtime: runtime, screen: screen, displayID: displayID, fixture: fixture)
        defer { orchestrator.stop(); runtime.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        runtime.start()
        orchestrator.start()
        orchestrator.start()
        let panel = try XCTUnwrap(orchestrator.units.first?.coordinator)
        panel.applySpaceFullscreen(false, source: "desktop")
        await Self.flushPanelChanges()
        XCTAssertTrue(panel.panelsAreVisible)
        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 1)
        runtime.refreshFrontmostWindow()
        await fixture.controller.drainForTesting()
        XCTAssertTrue(fixture.sizes.isEmpty)
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
        orchestrator.stop()
        fixture.frames([(1001, Self.full, Self.full)])
        await fixture.tick()
        XCTAssertEqual(fixture.sizes.count, 1)
    }

    static func verifyQuitKeepsCorrectedHeight() async {
        _ = NSApplication.shared
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let displayID = DisplayIdentity.uuidString(for: screen) else {
            return XCTFail("A screen is required for the detached height fixture")
        }
        let display = WindowAdjustmentDisplay(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 30, width: 1920, height: 1050),
            panelFrame: CGRect(x: 0, y: 1048, width: 1920, height: 32), displayUUID: "left")
        let height = Fixture(startImmediately: false, displays: [display])
        let frame = CGRect(x: 200, y: 30, width: 700, height: 1050)
        var orchestrator: TaskbarScreenOrchestrator?
        let fixture = ApplicationBehaviorTests.Fixture(trusted: true, configureEnvironment: { environment, _ in
            environment.makePanels = { runtime, order, topology in
                let panels = makeOrchestrator(runtime: runtime, screen: screen, displayID: displayID,
                                              fixture: height, order: order, topology: topology)
                orchestrator = panels
                return panels
            }
        })
        defer { fixture.stop() }
        height.frames([(1001, frame, frame)])
        fixture.launch()
        guard let panel = orchestrator?.units.first?.coordinator else {
            return XCTFail("The application must start the detached height fixture")
        }
        panel.applySpaceFullscreen(false, source: "desktop")
        await flushPanelChanges()
        XCTAssertTrue(panel.panelsAreVisible)
        await height.tick()
        XCTAssertEqual(height.sizes, [CGSize(width: 700, height: 1018)])
        XCTAssertEqual(fixture.delegate.applicationShouldTerminate(NSApplication.shared), NSApplication.TerminateReply.terminateNow)
        XCTAssertTrue(orchestrator?.units.isEmpty == true)
        XCTAssertFalse(panel.panelsAreVisible)
        XCTAssertNil(panel.dockPanel)
        XCTAssertEqual(height.clock.cancellations.withLock { $0 }, 1)
        await height.tick()
        XCTAssertEqual(height.sizes, [CGSize(width: 700, height: 1018)])
        XCTAssertEqual(height.desktop.state.withLock { $0.windows[1001]?.bounds },
                       CGRect(x: 200, y: 30, width: 700, height: 1018))
    }

    func testWindowScanProgressesDuringHeldAX() async {
        let fixture = Fixture()
        let entered = expectation(description: "AX read held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.stop() }
        fixture.inputs.withLock {
            $0.nextRead = {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 2)
            }
        }
        fixture.frames([(1001, Self.full, Self.clear)])
        await fixture.clock.tick()
        await fulfillment(of: [entered], timeout: 1)
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, 1)
        fixture.frames([(1002, Self.full, Self.full)])
        await fixture.clock.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, 2)
        XCTAssertTrue(fixture.sizes.isEmpty)
        release.signal()
        await fixture.controller.drainForTesting()
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, ["1002:AXSize"])
    }

    func testPanelRestoredAfterStaleAdmissionIsRecheckedOnNextTick() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        let missingPanel = WindowAdjustmentDisplay(
            frame: Self.display.frame, visibleFrame: Self.display.visibleFrame, panelFrame: nil, displayUUID: "left"
        )
        let inputs = fixture.inputs
        inputs.withLock { $0.nextRead = { inputs.withLock { $0.context?.displays = [missingPanel] } } }
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [])
        inputs.withLock { $0.context?.displays = [Self.display] }
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testFailedCaptureRevokesHeldReadAndNextTickRecovers() async {
        let fixture = Fixture()
        let entered = expectation(description: "AX read held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        fixture.inputs.withLock { $0.nextRead = { entered.fulfill(); _ = release.wait(timeout: .now() + 3) } }
        await fixture.clock.tick()
        await fulfillment(of: [entered], timeout: 1)

        fixture.inputs.withLock { $0.rows = nil }
        await fixture.clock.tick()
        release.signal()
        await fixture.controller.drainForTesting()
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, [])

        fixture.frames([(1001, Self.full, Self.full)])
        await fixture.tick()
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, ["1001:AXSize"])
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testRestartAcceptsNewCaptureOnly() async {
        let fixture = Fixture()
        let entered = expectation(description: "old AX read held")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal(); fixture.stop() }
        fixture.frames([(1001, Self.full, Self.full)])
        fixture.inputs.withLock { $0.nextRead = { entered.fulfill(); _ = release.wait(timeout: .now() + 3) } }
        await fixture.clock.tick()
        await fulfillment(of: [entered], timeout: 1)

        fixture.stop()
        fixture.start()
        fixture.frames([(1002, Self.full, Self.full)])
        await fixture.clock.tick()
        release.signal()
        await fixture.controller.drainForTesting()

        XCTAssertEqual(fixture.clock.installs.withLock { $0 }, 2)
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, ["1002:AXSize"])
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testDuplicateQualifyingKeyResolvesOnlyTheFirstMatch() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.frames([(1001, Self.shifted, Self.full), (1001, Self.full, Self.full)])

        await fixture.tick()

        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions.map(\.bounds) }, [Self.shifted])
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, ["1001:AXSize"])
    }

    func testFallbackRaisesExactShiftWithoutChangingWidthOrX() async {
        let largerPanel = WindowAdjustmentDisplay(
            frame: Self.display.frame, visibleFrame: Self.display.visibleFrame,
            panelFrame: CGRect(x: 0, y: 1105, width: 1800, height: 64), displayUUID: "left"
        )
        for (display, cg) in [(Self.display, Self.shifted),
                              (largerPanel, CGRect(x: 80, y: 103, width: 700, height: 1066))] {
            let fixture = Fixture(displays: [display])
            defer { fixture.stop() }
            let ax = CGRect(x: 120, y: cg.minY, width: 600, height: cg.height)
            fixture.frames([(1001, cg, ax)])
            await fixture.tick()
            XCTAssertEqual(fixture.positions, [CGPoint(x: 120, y: 39)])
            XCTAssertTrue(fixture.sizes.isEmpty)
            XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, 1)
            XCTAssertEqual(fixture.desktop.state.withLock { $0.windows[1001]?.bounds },
                           CGRect(x: 120, y: 39, width: 600, height: cg.height))
        }
    }

    func testFallbackRejectsNearShiftAndStaleShift() async {
        let right = WindowAdjustmentDisplay(
            frame: Self.display.frame.offsetBy(dx: 1800, dy: 0),
            visibleFrame: Self.display.visibleFrame.offsetBy(dx: 1800, dy: 0),
            panelFrame: Self.display.panelFrame?.offsetBy(dx: 1800, dy: 0), displayUUID: "right"
        )
        let near = Self.shifted.offsetBy(dx: 0, dy: 1)
        for scenario in [0, 1, 3, 4] {
            let fixture = Fixture(displays: [Self.display, right])
            defer { fixture.stop() }
            let cg = scenario == 0 ? near : Self.shifted
            let ax: CGRect
            switch scenario {
            case 1: ax = near
            case 3: ax = cg.offsetBy(dx: 1800, dy: 0)
            default: ax = cg
            }
            fixture.frames([(1001, cg, ax)])
            let inputs = fixture.inputs
            if scenario == 4 {
                inputs.withLock { $0.nextRead = { inputs.withLock { $0.context?.desktopIDs["left"] = 2 } } }
            }
            await fixture.tick(scenario == 4 ? 1 : 26)
            XCTAssertTrue(fixture.positions.isEmpty, "scenario \(scenario)")
            XCTAssertTrue(fixture.sizes.isEmpty, "scenario \(scenario)")
        }
    }

    func testSizeUnsupportedDoesNotBlockFallbackPosition() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.desktop.state.withLock { $0.rejectSizeAsUnsupported = true }
        fixture.frames([(1001, Self.full, Self.full)])
        await fixture.tick()
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
        fixture.frames([(1001, Self.shifted, Self.shifted)])
        await fixture.tick()
        XCTAssertEqual(fixture.positions, [CGPoint(x: 80, y: 39)])
    }

    func testFallbackPositionRejectsKnownReplacementWithSameCGID() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let replacement = AXElementKey(e: AXUIElementCreateApplication(-40999))
        let inputs = fixture.inputs
        inputs.withLock { $0.nextRead = { inputs.withLock { $0.knownPositionElement = replacement } } }
        fixture.frames([(1001, Self.shifted, Self.shifted)])
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions.map(\.windowID) }, [1001])
        XCTAssertTrue(fixture.positions.isEmpty)
    }

    func testFallbackPositionRejectsReplacementDuringFinalIdentityCheck() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        let replacement = AXElementKey(e: AXUIElementCreateApplication(-40999))
        let inputs = fixture.inputs
        inputs.withLock {
            $0.nextRead = {
                inputs.withLock { $0.nextIdentityCheck = { inputs.withLock { $0.knownPositionElement = replacement } } }
            }
        }
        fixture.frames([(1001, Self.shifted, Self.shifted)])
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, 1)
        XCTAssertTrue(fixture.positions.isEmpty)
    }

    func testNativePositionIdentityRejectsKnownOffDesktopAndMinimizedBindings() throws {
        let desktop = BehaviorDesktop()
        let existing = try XCTUnwrap(desktop.state.withLock { $0.windows[1001] })
        let element = AXElementKey(e: try XCTUnwrap(desktop.elements[1001]))
        let replacement = AXElementKey(e: AXUIElementCreateApplication(-40999))
        let generation = try XCTUnwrap(desktop.generation(existing.pid))
        let key = HeightWriteKey(pid: existing.pid, generation: generation, windowID: 1001)
        let context = WindowHeightFallbackContext(epoch: 1, displays: [Self.display],
                                                  desktopIDs: ["left": 1])
        let proof = HeightFallbackProof(key: key, element: element, context: context)
        func record(element: AXElementKey, onDesktop: Bool, status: WindowStatus = .inactive) -> WindowRecord {
            WindowRecord(id: existing.id, appID: existing.appID, pid: existing.pid,
                bundleIdentifier: existing.bundleIdentifier, title: existing.title, bounds: Self.shifted,
                status: status, cgWindowID: key.windowID, isOnDesktop: onDesktop,
                processGeneration: generation, actionTarget: WindowActionTarget(element: element))
        }
        let inventory = Mutex(HeightFallbackInventory.index([record(element: element, onDesktop: true)]))
        let resolver = NativeHeightFallbackResolver(accessibility: desktop, system: desktop,
            inventory: { key in inventory.withLock { $0[key] ?? .unknown } },
            confirmedDesktop: { _, _, _, _ in HeightFallbackMembership(confirmed: false) })
        XCTAssertTrue(resolver.isCurrentPosition(proof))
        let offDesktop = record(element: replacement, onDesktop: false)
        inventory.withLock { $0 = HeightFallbackInventory.index([offDesktop]) }
        XCTAssertFalse(resolver.isCurrentPosition(proof))
        let minimized = record(element: element, onDesktop: true, status: .minimized)
        inventory.withLock { $0 = HeightFallbackInventory.index([minimized]) }
        XCTAssertFalse(resolver.isCurrentPosition(proof))
        inventory.withLock { $0.removeAll() }
        XCTAssertTrue(resolver.isCurrentPosition(proof))
    }

    func testIdlePassUsesOneSnapshotAndZeroAX() async {
        let fixture = Fixture()
        defer { fixture.stop() }
        fixture.inputs.withLock {
            $0.rows = [OnScreenWindow(windowID: 0, pid: -41000, layer: 0, bounds: Self.full)]
        }
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, 1)
        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions }, [])
        XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, 0)
        fixture.inputs.withLock { $0.context = nil }
        await fixture.tick()
        XCTAssertEqual(fixture.inputs.withLock { $0.snapshots }, 2)
        XCTAssertEqual(fixture.inputs.withLock { $0.resolutions }, [])
    }

    func testNativeOverwriteAfterSuccessIsRediscovered() async {
        for sampledClear in [false, true] {
            let fixture = Fixture()
            defer { fixture.stop() }
            fixture.frames([(1001, Self.full, Self.full)])
            await fixture.tick()
            XCTAssertEqual(fixture.sizes, [Self.clear.size])
            fixture.frames([(1001, sampledClear ? Self.clear : Self.full, sampledClear ? Self.clear : Self.full)])
            await fixture.tick()
            XCTAssertEqual(fixture.sizes.count, sampledClear ? 1 : 2)
            fixture.frames([(1001, Self.full, Self.full)])
            await fixture.tick()
            XCTAssertEqual(fixture.sizes, Array(repeating: Self.clear.size, count: sampledClear ? 2 : 3))
        }
    }

    func testFinalNativeContextRejectsAReassignedDisplayID() async {
        var cachedDisplay = Self.display
        cachedDisplay.displayUUID = "A"
        var nativeDisplay = Self.display
        nativeDisplay.displayUUID = "B"
        let desktops = ["A": 1, "B": 2]
        let cached = WindowHeightFallbackContext(epoch: 1, displays: [cachedDisplay], desktopIDs: desktops)
        let native = WindowHeightFallbackContext(epoch: 1, displays: [nativeDisplay], desktopIDs: desktops)
        let fixture = Fixture(finalContext: { native })
        defer { fixture.stop() }
        fixture.inputs.withLock { $0.context = cached }
        fixture.frames([(1001, Self.full, Self.full)])

        await fixture.tick()

        XCTAssertEqual(fixture.inputs.withLock { $0.frameReads }, 1)
        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, [])
        fixture.inputs.withLock { $0.context = native }
        await fixture.tick()

        XCTAssertEqual(fixture.desktop.state.withLock { $0.writes }, ["1001:AXSize"])
        XCTAssertEqual(fixture.sizes, [Self.clear.size])
    }

    func testStaleScopeDoesNotWrite() async {
        for change in 0..<6 {
            let fixture = Fixture()
            defer { fixture.stop() }
            let entered = expectation(description: "AX frame read")
            let release = DispatchSemaphore(value: 0)
            fixture.frames([(1001, Self.full, Self.full)])
            fixture.inputs.withLock { $0.nextRead = { entered.fulfill(); _ = release.wait(timeout: .now() + 3) } }
            await fixture.clock.tick()
            await fulfillment(of: [entered], timeout: 1)
            switch change {
            case 0:
                fixture.inputs.withLock { $0.context?.desktopIDs = ["left": 2] }
            case 1:
                fixture.inputs.withLock { $0.context?.displays[0] = WindowAdjustmentDisplay(
                    frame: Self.display.frame, visibleFrame: Self.display.visibleFrame, panelFrame: nil, displayUUID: "left") }
            case 2:
                fixture.inputs.withLock { $0.context?.displays[0] = WindowAdjustmentDisplay(
                    frame: Self.display.frame, visibleFrame: Self.display.visibleFrame.offsetBy(dx: 0, dy: 1),
                    panelFrame: Self.display.panelFrame, displayUUID: "left") }
            case 3:
                fixture.inputs.withLock { $0.context = nil }
            case 4:
                fixture.inputs.withLock { $0.reuseFirst = true }
            default:
                fixture.stop()
            }
            release.signal()
            await fixture.controller.drainForTesting()
            XCTAssertEqual(fixture.sizes, [], "stale case \(change)")
        }
    }

}
