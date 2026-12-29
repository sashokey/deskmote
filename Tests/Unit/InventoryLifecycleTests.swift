import AppKit
import ApplicationServices
import Combine
import Synchronization
import XCTest

private final class LifecycleReader: AppTrackerWindowReading {
    struct State {
        var count = 0
        var usedMainThread = false
    }
    let state = Mutex(State())
    let gates = (0..<4).map { _ in DispatchSemaphore(value: 0) }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { read(pid) }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult { read(pid) }

    private func read(_ pid: pid_t) -> AXWindowReadResult {
        let index = state.withLock { state in
            defer { state.count += 1 }
            state.usedMainThread = state.usedMainThread || Thread.isMainThread
            return state.count
        }
        guard gates.indices.contains(index) else { return .unread(.cannotComplete) }
        _ = gates[index].wait(timeout: .now() + 3)
        return .success([AXWindowSnapshot(pid: pid, cgWindowID: 77, titleRead: .value("Read \(index)"),
            bounds: CGRect(x: 40, y: 40, width: 640, height: 480), role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String, isMinimized: false, isFocusedWindow: false,
            element: AXUIElementCreateApplication(pid))])
    }
}

private final class LifecycleProcess: AppTrackerProcessProviding, Sendable {
    let generation = Mutex(Int64(1))
    func isAlive(pid: pid_t) -> Bool { true }
    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        .init(pid: pid, startTimeSec: generation.withLock { $0 }, startTimeUsec: 0, bundleID: bundleID)
    }
}

@MainActor
final class InventoryLifecycleTests: XCTestCase {
    func testInventoryCaptureHistoryUsesTheNewestTimedEvidenceOnlyWithinTheCurrentSession() {
        let history = InventoryCaptureHistory()
        let now = ContinuousClock.now
        let earlier = AppTrackerCGWindowSnapshot(allWindowIDs: [81], onScreenWindowIDs: [81],
            windowIDsByPID: [42: [81]], alphaByWindowID: [81: 1], capturedAt: now - .seconds(1))
        let later = AppTrackerCGWindowSnapshot(allWindowIDs: [82], onScreenWindowIDs: [82],
            windowIDsByPID: [42: [82]], alphaByWindowID: [82: 1], capturedAt: now)

        XCTAssertEqual(history.current(later).allWindowIDs, [82])
        XCTAssertTrue(history.current(.failed).captureFailed)
        XCTAssertEqual(history.current(earlier).allWindowIDs, [82])
        history.reset()
        XCTAssertEqual(history.current(earlier).allWindowIDs, [81])
    }

    func testMinimizeNotificationPublishesWithoutReadingTheWindowServerList() {
        let captures = Mutex(0)
        let tracker = AppTracker(onScreenWindowIDsProvider: {
            captures.withLock { $0 += 1 }
            return [77]
        })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "a", bounds: inventoryFrame, minimized: false)
        ]))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77])

        tracker.minimizeForTesting(pid: inventoryPID, cgWindowID: 77)

        XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .minimized)
        XCTAssertEqual(captures.withLock { $0 }, 0)
    }

    func testClosedHeldSeatsAreRemovedWhileTheApplicationKeepsRunning() {
        let tracker = AppTracker(reader: FocusLifecycleReader(blockFirst: false),
                                 processProvider: LifecycleProcess(), cgSnapshotProvider: { .failed })
        defer { tracker.stop() }
        for index in 0..<5 {
            let id = CGWindowID(77 + index)
            var seat = inventorySeat(id, token: "held-\(index)", bounds: inventoryFrame, minimized: true)
            seat.minAbsentSince = Date(timeIntervalSince1970: 80)
            tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
            reconcileInventory(tracker, eligible: [], cg: inventoryCG(ids: [id]))
            reconcileInventory(tracker, eligible: [], cg: inventoryCG(ids: []))
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID.count, 0)
        }
    }

    func testIndependentMinimizedAdmissionDoesNotWriteUnconditionalDebugOutput() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: []))
        let output = try capturedStandardOutput {
            reconcileInventory(tracker, eligible: [
                inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                inventoryWindow(88, bounds: inventoryFrame, minimized: true),
                inventoryWindow(99, bounds: inventoryFrame, minimized: true)
            ], cg: inventoryCG(ids: [77, 88, 99]))
        }
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowOrder, [77, 88, 99])
        XCTAssertFalse(output.contains("[tabfold]"))
    }

    private func capturedStandardOutput(_ operation: () -> Void) throws -> String {
        func flushOutput() { unsafe fflush(stdout) }

        flushOutput()
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let pipe = Pipe()
        defer { dup2(saved, STDOUT_FILENO); close(saved) }
        guard dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO) >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        operation()
        flushOutput()
        dup2(saved, STDOUT_FILENO)
        try pipe.fileHandleForWriting.close()
        return String(decoding: try pipe.fileHandleForReading.readToEnd() ?? Data(), as: UTF8.self)
    }

    func testNewSeatAfterRetirementCannotReuseAnOlderGroupToken() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        func admit() throws -> String {
            tracker.installFixtureForTesting(inventoryApp(entries: []))
            reconcileInventory(tracker, eligible: [inventoryWindow(77, bounds: inventoryFrame)],
                               cg: inventoryCG(ids: [77], onScreen: [77]))
            return try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.token)
        }
        let previous = try admit()
        tracker.handleAppTerminated(pid: inventoryPID)
        XCTAssertNotEqual(try admit(), previous)
    }

    func testSameAXWindowWaitsForAnUpdatedCGSnapshotWithoutCreatingASecondSeat() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        let element = AXUIElementCreateApplication(inventoryPID)
        let target = WindowActionTarget(element: AXElementKey(e: element))
        var original = inventorySeat(77, token: "stable-seat", bounds: inventoryFrame, minimized: true)
        original.actionTarget = target
        tracker.installFixtureForTesting(inventoryApp(entries: [original]))
        let moved = inventoryWindow(88, bounds: inventoryFrame, element: element)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: inventoryCG(ids: [77]),
            now: Date(timeIntervalSince1970: 100), eligible: [moved], readOutcome: .success, rawAXCgIDs: [88])
        let waiting = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(waiting.windowOrder, [77])
        XCTAssertEqual(waiting.windowsByID[77]?.actionTarget, target)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: inventoryCG(ids: [88], onScreen: [88]),
            now: Date(timeIntervalSince1970: 101), eligible: [moved], readOutcome: .success, rawAXCgIDs: [88])
        let refreshed = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(refreshed.windowOrder, [88])
        XCTAssertEqual(refreshed.windowsByID[88]?.token, original.token)
        XCTAssertEqual(refreshed.windowsByID[88]?.actionTarget, target)
    }

    func testMovingEitherOverlappingIndependentWindowPreservesBothSeatsAndTokens() throws {
        for movedID: CGWindowID in [77, 88] {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            let original = inventoryFrame
            let moved = original.offsetBy(dx: 260, dy: 90)
            tracker.installFixtureForTesting(inventoryApp(entries: [
                inventorySeat(77, token: "independent-X", bounds: original),
                inventorySeat(88, token: "independent-Y", bounds: original)
            ]))
            for _ in 0..<3 {
                reconcileInventory(tracker, eligible: [
                    inventoryWindow(77, bounds: movedID == 77 ? moved : original),
                    inventoryWindow(88, bounds: movedID == 88 ? moved : original)
                ], cg: inventoryCG(ids: [77, 88], onScreen: [77, 88]))
                let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
                XCTAssertEqual(app.windowOrder, [77, 88])
                XCTAssertEqual(app.windowsByID.count, 2)
                XCTAssertEqual(app.windowsByID[77]?.token, "independent-X")
                XCTAssertEqual(app.windowsByID[88]?.token, "independent-Y")
                XCTAssertEqual(app.windowsByID[movedID]?.bounds, moved)
            }
        }
    }

    func testIndependentWindowEnteringVacatedFrameDoesNotTakeAnotherSeatsToken() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "independent-X", bounds: inventoryFrame),
            inventorySeat(88, token: "independent-Y", bounds: inventoryFrame.offsetBy(dx: 500, dy: 0))
        ]))
        for _ in 0..<3 {
            reconcileInventory(tracker, eligible: [
                inventoryWindow(77, bounds: inventoryFrame.offsetBy(dx: 200, dy: 100)),
                inventoryWindow(88, bounds: inventoryFrame)
            ], cg: inventoryCG(ids: [77, 88], onScreen: [77, 88]))
            let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(app.windowOrder, [77, 88])
            XCTAssertEqual(app.windowsByID[77]?.token, "independent-X")
            XCTAssertEqual(app.windowsByID[88]?.token, "independent-Y")
        }
    }

    func testIndependentMinimizedWindowsAtStartupKeepSeatsWithMatchingFramesOrSizes() throws {
        for secondBounds in [inventoryFrame, inventoryFrame.offsetBy(dx: 300, dy: 80)] {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            tracker.installFixtureForTesting(inventoryApp(entries: []))
            var originalTokens: [String] = []
            for round in 0..<3 {
                reconcileInventory(tracker, eligible: [
                    inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                    inventoryWindow(88, bounds: secondBounds, minimized: true)
                ], cg: inventoryCG(ids: [77, 88]))
                let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
                XCTAssertEqual(app.windowOrder, [77, 88])
                XCTAssertEqual(app.windowsByID.count, 2)
                XCTAssertEqual(Set(app.windowsByID.values.map(\.token)).count, 2)
                XCTAssertTrue(app.windowsByID.values.allSatisfy(\.isMinimized))
                if round == 0 { originalTokens = app.windowOrder.compactMap { app.windowsByID[$0]?.token } }
                else { XCTAssertEqual(app.windowOrder.compactMap { app.windowsByID[$0]?.token }, originalTokens) }
            }
        }
    }

    func testObservedNativeTabSwitchStillFoldsKnownMembersAfterMoveAndMinimize() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "native-tab-seat", bounds: inventoryFrame)
        ]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
            element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88],
            absenceEvidence: [77: missingInventoryEvidence(.alive(minimized: false), spaces: [], token: "native-tab-seat")])
        let switched = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(switched.windowOrder, [88])
        XCTAssertEqual(switched.windowsByID[88]?.priorTabWindowNumbers, [77])
        let moved = CGRect(x: 450, y: 220, width: 1100, height: 710)
        for _ in 0..<3 {
            reconcileInventory(tracker, eligible: [
                inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                inventoryWindow(88, bounds: moved, minimized: true)
            ], cg: inventoryCG(ids: [77, 88]))
            let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(app.windowOrder, [88])
            XCTAssertEqual(app.windowsByID[88]?.token, "native-tab-seat")
            XCTAssertEqual(app.windowsByID[88]?.priorTabWindowNumbers, [77])
        }
    }

    func testIndependentMinimizedWindowOmittedBeforeSiblingAdmissionKeepsItsSeatWhenBothReturn() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "independent-X", bounds: inventoryFrame, minimized: true)
        ]))
        reconcileInventory(tracker, eligible: [inventoryWindow(88, bounds: inventoryFrame, minimized: true)],
                           cg: inventoryCG(ids: [77, 88]))
        let omitted = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(omitted.windowOrder, [77, 88])
        XCTAssertEqual(omitted.windowsByID[77]?.token, "independent-X")
        XCTAssertFalse(omitted.windowsByID[88]?.priorTabWindowNumbers.contains(77) ?? true)
        let siblingToken = omitted.windowsByID[88]?.token
        for _ in 0..<3 {
            reconcileInventory(tracker, eligible: [
                inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                inventoryWindow(88, bounds: inventoryFrame, minimized: true)
            ], cg: inventoryCG(ids: [77, 88]))
            let returned = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(returned.windowOrder, [77, 88])
            XCTAssertEqual(returned.windowsByID[77]?.token, "independent-X")
            XCTAssertEqual(returned.windowsByID[88]?.token, siblingToken)
        }
    }

    func testNewIndependentWindowAtVacatedFrameKeepsTheMovingWindowsToken() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "moving-window", bounds: inventoryFrame)
        ]))
        let moved = inventoryFrame.offsetBy(dx: 300, dy: 0)

        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: moved), inventoryWindow(88, bounds: inventoryFrame)
        ], cg: inventoryCG(ids: [77, 88], onScreen: [77, 88]))

        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowsByID[77]?.token, "moving-window")
        XCTAssertEqual(after.windowsByID[77]?.bounds, moved)
        XCTAssertNotEqual(after.windowsByID[88]?.token, "moving-window")
        XCTAssertEqual(Set(after.windowOrder), [77, 88])
    }

    func testDestroyedMinimizedSeatStaysGoneThroughUnreadAXAndStaleCG() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        let id: CGWindowID = 77
        let cg = inventoryCG(ids: [id])
        let destroyed = AXUIElementCreateApplication(inventoryPID)
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(id, token: "destroyed-window", bounds: inventoryFrame, minimized: true)
        ]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: id, element: destroyed, instanceID: 17)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows.count, 1)

        tracker.destroyForTesting(pid: inventoryPID, cgWindowID: id)
        let later = Date(timeIntervalSinceNow: 5)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: later, eligible: [],
            readOutcome: .unread)
        tracker.rebuildSnapshotForTesting()
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)

        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: later.addingTimeInterval(1),
            eligible: [inventoryWindow(id, bounds: inventoryFrame, minimized: true, element: destroyed)],
            readOutcome: .success, rawAXCgIDs: [id])
        tracker.rebuildSnapshotForTesting()
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)

        let replacement = AXUIElementCreateApplication(inventoryPID + 1)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: inventoryCG(ids: [id], onScreen: [id]),
            now: later.addingTimeInterval(2),
            eligible: [inventoryWindow(id, bounds: inventoryFrame, title: "Replacement", element: replacement)],
            readOutcome: .success, rawAXCgIDs: [id])
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Replacement"])
        XCTAssertNotEqual(tracker.snapshot.windows.values.first?.groupID, "destroyed-window")
    }

    func testReusedCGIDRetiresTheStillLivingPreviousOwnersSeatBeforePublishing() throws {
        let newPID = inventoryPID + 1
        let previous = inventoryApp(entries: [
            inventorySeat(77, token: "previous-owner", bounds: inventoryFrame, minimized: true)
        ])
        let replacement = AppEntry(pid: newPID, bundleIdentifier: "test.NewOwner", appName: "New Owner",
            activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false)

        for entries in [[previous, replacement], [replacement, previous]] {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            for app in entries { tracker.installFixtureForTesting(app) }
            AXElementCache.shared.store(pid: inventoryPID, cgWindowID: 77,
                element: AXUIElementCreateApplication(inventoryPID))
            defer { AXElementCache.shared.removeAll(pid: inventoryPID) }
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
                windowIDsByPID: [newPID: [77]], alphaByWindowID: [:])
            let new = AXWindowSnapshot(pid: newPID, cgWindowID: 77, titleRead: .value("New Owner"),
                bounds: inventoryFrame, role: kAXWindowRole as String, subrole: kAXStandardWindowSubrole as String,
                isMinimized: false, isFocusedWindow: false, element: AXUIElementCreateApplication(newPID))

            tracker.reconcileFixtureForTesting(pid: newPID, cgSnapshot: cg, now: Date(),
                eligible: [new], readOutcome: .success, rawAXCgIDs: [77])
            tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77])

            XCTAssertEqual(tracker.snapshot.orderedWindowIDs, [WindowID(rawValue: "cgw-77")])
            XCTAssertEqual(tracker.snapshot.windows.values.map(\.pid), [newPID])
            XCTAssertTrue(try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)).windowOrder.isEmpty)
            XCTAssertNil(AXElementCache.shared.element(pid: inventoryPID, cgWindowID: 77))
        }
    }

    func testVisibleNativeRootOmittedByAXGetsItsOwnSeatWhenItFirstAppearsMinimized() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "existing-window", bounds: inventoryFrame)
        ]))
        let otherFrame = inventoryFrame.offsetBy(dx: 240, dy: 100)
        let firstCG = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [77, 88],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: otherFrame], parentWindowIDs: [77: 0, 88: 0])

        reconcileInventory(tracker, eligible: [inventoryWindow(77, bounds: inventoryFrame)], cg: firstCG)
        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: inventoryFrame), inventoryWindow(88, bounds: otherFrame, minimized: true)
        ], cg: inventoryCG(ids: [77, 88], onScreen: [77]))

        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [77, 88])
        XCTAssertEqual(after.windowsByID[88]?.isMinimized, true)
        XCTAssertEqual(after.windowsByID[77]?.priorTabWindowNumbers, [])
    }

    func testOffScreenNativeRootOmittedByAXGetsItsOwnSeatWhenItFirstAppearsMinimized() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "existing-window", bounds: inventoryFrame)
        ]))
        let otherFrame = inventoryFrame.offsetBy(dx: 240, dy: 100)
        let firstCG = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [77],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: otherFrame], parentWindowIDs: [77: 0, 88: 0])

        reconcileInventory(tracker, eligible: [inventoryWindow(77, bounds: inventoryFrame)], cg: firstCG)
        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: inventoryFrame), inventoryWindow(88, bounds: otherFrame, minimized: true)
        ], cg: inventoryCG(ids: [77, 88], onScreen: [77]))

        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [77, 88])
        XCTAssertEqual(after.windowsByID[88]?.isMinimized, true)
        XCTAssertEqual(after.windowsByID[77]?.priorTabWindowNumbers, [])
    }

    func testOffScreenWindowWithUnknownParentGetsItsOwnSeatAfterAXOmission() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "existing-window", bounds: inventoryFrame)
        ]))
        let uncertainCG = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [77],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: inventoryFrame], parentWindowIDs: [77: 0])
        let confirmedCG = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [77],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: inventoryFrame], parentWindowIDs: [77: 0, 88: 0])
        let main = inventoryWindow(77, bounds: inventoryFrame)
        let minimized = inventoryWindow(88, bounds: inventoryFrame, minimized: true)
        reconcileInventory(tracker, eligible: [main], cg: uncertainCG)
        reconcileInventory(tracker, eligible: [main, minimized], cg: uncertainCG)
        let firstToken = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[88]?.token)

        reconcileInventory(tracker, eligible: [main, minimized], cg: confirmedCG)
        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [77, 88])
        XCTAssertEqual(after.windowsByID[88]?.token, firstToken)
        XCTAssertEqual(after.windowsByID[77]?.priorTabWindowNumbers, [])
    }

    func testNativeTabTearOutRetainsOriginalSeatAndAllocatesIndependentWindow() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        var seat = inventorySeat(77, token: "native-tab-seat", bounds: inventoryFrame)
        seat.priorTabWindowNumbers = [88]
        tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: inventoryFrame.offsetBy(dx: 300, dy: 0)),
            inventoryWindow(88, bounds: inventoryFrame)
        ], cg: inventoryCG(ids: [77, 88], onScreen: [77, 88]))
        let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(app.windowOrder, [88, 77])
        XCTAssertEqual(app.windowsByID[88]?.token, "native-tab-seat")
        XCTAssertNotEqual(app.windowsByID[77]?.token, "native-tab-seat")
        XCTAssertFalse(app.windowsByID[88]?.priorTabWindowNumbers.contains(77) ?? true)
    }

    func testAmbiguousLearnedTabsDoNotInheritTheActiveSeatDuringTearOut() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        var seat = inventorySeat(77, token: "original-tab-seat", bounds: inventoryFrame)
        seat.priorTabWindowNumbers = [88, 99]
        tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: inventoryFrame.offsetBy(dx: 300, dy: 0)),
            inventoryWindow(88, bounds: inventoryFrame),
            inventoryWindow(99, bounds: inventoryFrame)
        ], cg: inventoryCG(ids: [77, 88, 99], onScreen: [77, 88, 99]))

        let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(app.windowOrder, [77, 88, 99])
        XCTAssertEqual(app.windowsByID[77]?.token, seat.token)
        XCTAssertEqual(app.windowsByID[77]?.priorTabWindowNumbers, [88, 99])
        XCTAssertNotEqual(app.windowsByID[88]?.token, seat.token)
        XCTAssertNotEqual(app.windowsByID[99]?.token, seat.token)
    }

    func testFailedCGCapturePreservesAXAbsentMinimizedSeatHistoryAndCachedHandle() throws {
        let tracker = inventoryTracker()
        let cache = AXElementCache.shared
        defer { tracker.stop(); cache.removeAll(pid: inventoryPID) }
        var seat = inventorySeat(77, token: "held-minimized", bounds: inventoryFrame, minimized: true)
        seat.priorTabWindowNumbers = [91]
        seat.minAbsentSince = Date(timeIntervalSince1970: 10)
        var app = inventoryApp(entries: [seat])
        app.shadowTabCgIDs = [92]
        tracker.installFixtureForTesting(app)
        let handle = AXUIElementCreateApplication(inventoryPID)
        cache.store(pid: inventoryPID, cgWindowID: 77, element: handle)
        for cg in [AppTrackerCGWindowSnapshot.failed, inventoryCG(ids: [77, 91, 92])] {
            reconcileInventory(tracker, eligible: [], cg: cg)
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [77])
            XCTAssertEqual(after.windowsByID[77]?.token, "held-minimized")
            XCTAssertEqual(after.windowsByID[77]?.priorTabWindowNumbers, [91])
            XCTAssertEqual(after.windowsByID[77]?.minAbsentSince, seat.minAbsentSince)
            XCTAssertEqual(after.shadowTabCgIDs, [92])
            XCTAssertEqual(cache.element(pid: inventoryPID, cgWindowID: 77).map { CFEqual($0, handle) }, true)
            tracker.rebuildSnapshotForTesting()
            XCTAssertEqual(tracker.snapshot.windows.values.map(\.cgWindowID), [77])
        }
    }

    func testFailedCGCaptureAcceptsPositiveAXUpdatesWithoutPurgingOtherSeatsOrHistory() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop(); AXElementCache.shared.removeAll(pid: inventoryPID) }
        var visible = inventorySeat(77, token: "visible-seat", bounds: inventoryFrame)
        visible.priorTabWindowNumbers = [91]
        var app = inventoryApp(entries: [visible,
            inventorySeat(88, token: "minimized-seat", bounds: inventoryFrame.offsetBy(dx: 600, dy: 0), minimized: true)])
        app.shadowTabCgIDs = [92]
        tracker.installFixtureForTesting(app)
        reconcileInventory(tracker, eligible: [
            inventoryWindow(77, bounds: inventoryFrame.offsetBy(dx: 30, dy: 20), title: "Updated"),
            inventoryWindow(99, bounds: inventoryFrame.offsetBy(dx: 600, dy: 0), title: "New")
        ], cg: .failed)
        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [77, 88, 99])
        XCTAssertEqual(after.windowsByID[77]?.title, "Updated")
        XCTAssertEqual(after.windowsByID[77]?.token, "visible-seat")
        XCTAssertEqual(after.windowsByID[77]?.priorTabWindowNumbers, [91])
        XCTAssertEqual(after.windowsByID[88]?.token, "minimized-seat")
        XCTAssertEqual(after.windowsByID[99]?.title, "New")
        XCTAssertEqual(after.shadowTabCgIDs, [92])
        XCTAssertNotNil(AXElementCache.shared.element(pid: inventoryPID, cgWindowID: 99))
    }

    func testKnownNativeTabSwitchPreservesItsSeatDuringFailedCGAndRecovery() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop(); AXElementCache.shared.removeAll(pid: inventoryPID) }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "native-tab-seat", bounds: inventoryFrame)
        ]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
            element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88],
            absenceEvidence: [77: missingInventoryEvidence(.alive(minimized: false), spaces: [], token: "native-tab-seat")])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[88]?.priorTabWindowNumbers, [77])
        for cg in [AppTrackerCGWindowSnapshot.failed, inventoryCG(ids: [77, 88], onScreen: [77])] {
            reconcileInventory(tracker, eligible: [inventoryWindow(77, bounds: inventoryFrame)], cg: cg)
            let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(app.windowOrder, [77])
            XCTAssertEqual(app.windowsByID[77]?.token, "native-tab-seat")
            XCTAssertEqual(app.windowsByID[77]?.priorTabWindowNumbers, [88])
        }
    }

    func testSuccessfulEmptyCGCaptureRemovesClosedSeatAndCachedHandle() throws {
        let tracker = inventoryTracker()
        let cache = AXElementCache.shared
        defer { tracker.stop(); cache.removeAll(pid: inventoryPID) }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "closed-seat", bounds: inventoryFrame, minimized: true)
        ]))
        cache.store(pid: inventoryPID, cgWindowID: 77, element: AXUIElementCreateApplication(inventoryPID))
        reconcileInventory(tracker, eligible: [], cg: inventoryCG(ids: []))
        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertTrue(after.windowOrder.isEmpty)
        XCTAssertTrue(after.windowsByID.isEmpty)
        XCTAssertNil(cache.element(pid: inventoryPID, cgWindowID: 77))
    }

    func testPositiveAXWindowKeepsItsHandleWhenTheCGCapturePredatesIt() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: []))
        let snapshot = inventoryWindow(88, bounds: inventoryFrame)

        reconcileInventory(tracker, eligible: [snapshot], cg: inventoryCG(ids: []))

        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowOrder, [88])
        let cached = try XCTUnwrap(AXElementCache.shared.element(pid: inventoryPID, cgWindowID: 88))
        XCTAssertTrue(CFEqual(cached, snapshot.element))
    }

    private var inventoryPID: pid_t { 45454 }
    private var inventoryFrame: CGRect { CGRect(x: 60, y: 40, width: 800, height: 600) }

    private func inventoryTracker(uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> AppTracker {
        AppTracker(reader: FocusLifecycleReader(blockFirst: false), processProvider: LifecycleProcess(),
                   cgSnapshotProvider: { .failed }, onScreenWindowIDsProvider: { [] }, uptimeProvider: uptime)
    }

    private func inventoryApp(entries: [WindowEntry]) -> AppEntry {
        AppEntry(pid: inventoryPID, bundleIdentifier: "test.Inventory", appName: "Inventory",
                 activationPolicy: .regular, executablePath: nil,
                 windowsByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.cgWindowID, $0) }),
                 windowOrder: entries.map(\.cgWindowID), isHidden: false)
    }

    private func inventorySeat(_ id: CGWindowID, token: String, bounds: CGRect, minimized: Bool = false) -> WindowEntry {
        WindowEntry(cgWindowID: id, token: token, title: "Window \(id)", bounds: bounds,
                    isMinimized: minimized, isFocused: false, everSeenVisible: true)
    }

    private func inventoryWindow(_ id: CGWindowID, bounds: CGRect, minimized: Bool = false,
                                 title: String? = nil, element: AXUIElement? = nil) -> AXWindowSnapshot {
        AXWindowSnapshot(pid: inventoryPID, cgWindowID: id, titleRead: .value(title ?? "Window \(id)"),
                         bounds: bounds, role: kAXWindowRole as String, subrole: kAXStandardWindowSubrole as String,
                         isMinimized: minimized, isFocusedWindow: false,
                         element: element ?? AXUIElementCreateApplication(inventoryPID), isMinimizedRead: minimized)
    }

    private func inventoryCG(ids: Set<CGWindowID>, onScreen: Set<CGWindowID> = []) -> AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: onScreen,
                                   windowIDsByPID: [inventoryPID: ids], alphaByWindowID: [:])
    }

    private func reconcileInventory(_ tracker: AppTracker, eligible: [AXWindowSnapshot], cg: AppTrackerCGWindowSnapshot) {
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: Date(timeIntervalSince1970: 100),
                                           eligible: eligible, readOutcome: .success)
    }

    func testFocusedWindowReadDoesNotEnumerateWindowsOrReadTheirContent() {
        let desktop = BehaviorDesktop()
        let attributes = Mutex<[String]>([])
        desktop.state.withLock {
            $0.focused = 1002
            $0.readback.beforeRead = { name in attributes.withLock { $0.append(name) } }
        }
        let reader = AXWindowReader(accessibility: desktop)
        XCTAssertEqual(reader.focusedWindowRead(forPID: -41000, messagingTimeout: 0.05,
                                               cancellation: OperationCancellation()).result, .window(1002))
        XCTAssertEqual(attributes.withLock { $0 }, [kAXFocusedWindowAttribute as String])
        XCTAssertTrue(desktop.state.withLock { $0.writes.isEmpty })
        desktop.state.withLock { $0.focused = nil }
        XCTAssertEqual(reader.focusedWindowRead(forPID: -41000, messagingTimeout: 0.05,
                                               cancellation: OperationCancellation()).result, .none)
    }

    func testCancelledFocusedWindowReadCannotPublishAnIdentity() {
        let desktop = BehaviorDesktop()
        let cancellation = OperationCancellation()
        desktop.state.withLock { $0.readback.beforeRead = { _ in cancellation.cancel() } }
        let reader = AXWindowReader(accessibility: desktop)
        XCTAssertEqual(reader.focusedWindowRead(forPID: -41000, messagingTimeout: 0.05,
                                               cancellation: cancellation).result, .unread(.cannotComplete))
        XCTAssertTrue(desktop.state.withLock { $0.writes.isEmpty })
    }

    func testFocusedWindowReadRejectsAnElementWhoseOwnerChangedDuringCapture() {
        let desktop = BehaviorDesktop()
        desktop.state.withLock {
            $0.focused = 1002
            $0.readback.beforeRead = { [weak desktop] attribute in
                guard attribute == kAXFocusedWindowAttribute as String else { return }
                desktop?.state.withLock { state in
                    guard let old = state.windows[1002] else { return }
                    state.windows[1002] = WindowRecord(id: old.id, appID: old.appID, pid: -42000,
                        bundleIdentifier: old.bundleIdentifier, title: old.title, bounds: old.bounds,
                        status: old.status, cgWindowID: old.cgWindowID)
                }
            }
        }
        let reader = AXWindowReader(accessibility: desktop)
        XCTAssertEqual(reader.focusedWindowRead(forPID: -41000, messagingTimeout: 0.05,
                                               cancellation: OperationCancellation()).result, .unread(.invalidUIElement))
        XCTAssertTrue(desktop.state.withLock { $0.writes.isEmpty })
    }

    private func focusFixtureApp(_ focused: CGWindowID? = nil, title: String = "Original") -> AppEntry {
        let entries = [UInt32(77), 88].map { id in
            WindowEntry(cgWindowID: id, token: "focus-\(id)", title: title,
                        bounds: CGRect(x: CGFloat(id), y: 30, width: 600, height: 500),
                        isMinimized: false, isFocused: id == focused)
        }
        return AppEntry(pid: 42, bundleIdentifier: "test.focus", appName: "Focus", activationPolicy: .regular,
            executablePath: nil, windowsByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.cgWindowID, $0) }),
            windowOrder: [77, 88], isHidden: false)
    }

    private func focusTracker(_ reader: FocusLifecycleReader, process: LifecycleProcess = LifecycleProcess(),
                              focused: CGWindowID? = nil, notifications: NotificationCenter = NotificationCenter()) -> AppTracker {
        let windowIDs: Set<CGWindowID> = [77, 88]
        let snapshot = AppTrackerCGWindowSnapshot(allWindowIDs: windowIDs, onScreenWindowIDs: windowIDs,
                                                  windowIDsByPID: [42: windowIDs], alphaByWindowID: [77: 1, 88: 1])
        let tracker = AppTracker(reader: reader, processProvider: process, cgSnapshotProvider: { snapshot },
                                 onScreenWindowIDsProvider: { windowIDs }, workspaceNotifications: notifications)
        tracker.installFixtureForTesting(focusFixtureApp(focused))
        tracker.setFrontmostPIDForTesting(42)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: windowIDs)
        return tracker
    }

    private func waitForFocus(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(predicate(), file: file, line: line)
    }

    func testFocusBurstCoalescesWithoutPublishingAnOlderFocusedWindow() async {
        let reader = FocusLifecycleReader()
        let tracker = focusTracker(reader)
        defer { reader.gate.signal(); tracker.stop() }
        var observed: [CGWindowID] = []
        let subscription = tracker.$snapshot.sink { snapshot in
            if let id = snapshot.windows.values.first(where: { $0.status == .active })?.cgWindowID { observed.append(id) }
        }
        defer { subscription.cancel() }
        tracker.handleFocusedWindowChanged(pid: 42)
        await waitForFocus { reader.state.withLock { $0.reads == 1 } }
        reader.state.withLock { $0.result = .window(88) }
        for _ in 0..<20 { tracker.handleFocusedWindowChanged(pid: 42) }
        XCTAssertEqual(reader.state.withLock { $0.reads }, 1)
        reader.gate.signal()
        await waitForFocus { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.status == .active }
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
        XCTAssertFalse(observed.contains(77))
        XCTAssertFalse(reader.state.withLock { $0.usedMainThread })
    }

    func testStopAndProcessReplacementRejectLateFocusedWindowReads() async {
        for replace in [false, true] {
            let reader = FocusLifecycleReader()
            let process = LifecycleProcess()
            let tracker = focusTracker(reader, process: process)
            defer { reader.gate.signal(); tracker.stop() }
            tracker.handleFocusedWindowChanged(pid: 42)
            await waitForFocus { reader.state.withLock { $0.reads == 1 } }
            let pending = tracker.pendingInventoryWorkForTesting
            if replace {
                tracker.handleAppTerminated(pid: 42)
                process.generation.withLock { $0 += 1 }
                tracker.installFixtureForTesting(focusFixtureApp(title: "Replacement"))
                tracker.setFrontmostPIDForTesting(42)
                tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77, 88])
            } else { tracker.stop() }
            reader.gate.signal()
            for task in pending { await task.value }
            XCTAssertFalse(tracker.snapshot.windows.values.contains { $0.status == .active })
            if replace { XCTAssertEqual(Set(tracker.snapshot.windows.values.map(\.title)), ["Replacement"]) }
            else { XCTAssertTrue(tracker.snapshot.windows.isEmpty) }
        }
    }

    func testRetiringAProcessDropsItsQueuedFocusReadWithoutConsumingTheReplacementConfirmation() async {
        let reader = FocusLifecycleReader()
        let process = LifecycleProcess()
        let tracker = focusTracker(reader, process: process)
        defer { reader.gate.signal(); tracker.stop() }
        tracker.handleFocusedWindowChanged(pid: 42)
        await waitForFocus { reader.state.withLock { $0.reads == 1 } }
        tracker.handleFocusedWindowChanged(pid: 42)
        let retiringWork = tracker.pendingInventoryWorkForTesting
        tracker.handleAppTerminated(pid: 42)
        process.generation.withLock { $0 += 1 }
        tracker.installFixtureForTesting(focusFixtureApp(title: "Replacement"))
        tracker.setFrontmostPIDForTesting(42)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77, 88])

        reader.state.withLock { $0.result = .window(88) }
        tracker.handleFocusedWindowChanged(pid: 42)
        await waitForFocus { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.status == .active }
        reader.state.withLock { $0.result = .window(77) }
        reader.gate.signal()
        for task in retiringWork { await task.value }
        await drainInventory(tracker)

        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
        let active = tracker.snapshot.windows.values.filter { $0.status == .active }
        XCTAssertEqual(active.map(\.cgWindowID), [88])
        XCTAssertEqual(active.map(\.title), ["Replacement"])
    }

    func testUnavailableFocusPreservesHighlightAndConfirmedNoWindowClearsIt() async {
        let reader = FocusLifecycleReader(blockFirst: false)
        reader.state.withLock { $0.result = .unread(.cannotComplete) }
        let tracker = focusTracker(reader, focused: 77)
        defer { tracker.stop() }
        tracker.handleFocusedWindowChanged(pid: 42)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.status, .active)
        reader.state.withLock { $0.result = .none }
        tracker.handleFocusedWindowChanged(pid: 42)
        await waitForFocus { !tracker.snapshot.windows.values.contains { $0.status == .active } }
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
    }

    func testUnreadFocusDoesNotTransferToAReplacementAtTheSameWindowNumber() async {
        let desktop = BehaviorDesktop()
        let pid: pid_t = -41000
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001, 1002], onScreenWindowIDs: [1001, 1002],
            windowIDsByPID: [pid: [1001, 1002]], alphaByWindowID: [1001: 1, 1002: 1])
        let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001, 1002] })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(AppEntry(pid: pid, bundleIdentifier: "test.Editor", appName: "Editor",
            activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
        tracker.setFrontmostPIDForTesting(pid)
        tracker.scheduleEventReadForTesting(pid: pid, source: .windowCreated)
        await drainInventory(tracker)
        tracker.handleFocusedWindowChanged(pid: pid)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.first { $0.cgWindowID == 1001 }?.status, .active)

        desktop.replaceElement(for: 1001)
        desktop.state.withLock {
            $0.windows[1001]?.title = "Replacement"
            $0.focus.unreadFocusedWindows.insert(pid)
        }
        tracker.scheduleEventReadForTesting(pid: pid, source: .windowCreated)
        await drainInventory(tracker)
        let replacement = tracker.snapshot.windows.values.first { $0.cgWindowID == 1001 }
        XCTAssertEqual(replacement?.title, "Replacement")
        XCTAssertEqual(replacement?.status, .inactive)
    }

    func testAFullReadThatCapturesFocusLaterCanAdvanceTheFocusedWindow() async {
        let desktop = BehaviorDesktop()
        let gate = FocusListGate()
        desktop.state.withLock { $0.readback.beforeRead = { gate.read($0) } }
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001, 1002], onScreenWindowIDs: [1001, 1002],
            windowIDsByPID: [-41000: [1001, 1002]], alphaByWindowID: [1001: 1, 1002: 1])
        let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001, 1002] })
        let entries = [UInt32(1001), 1002].map { id in
            var entry = WindowEntry(cgWindowID: id, token: "tabgrp-\(id)", title: "Window \(id)",
                        bounds: CGRect(x: 0, y: 30, width: 1920, height: 1050), isMinimized: false, isFocused: false,
                        everSeenVisible: true)
            entry.actionTarget = desktop.elements[id].map { WindowActionTarget(element: AXElementKey(e: $0)) }
            return entry
        }
        tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Editor", appName: "Editor",
            activationPolicy: .regular, executablePath: nil,
            windowsByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.cgWindowID, $0) }),
            windowOrder: [1001, 1002], isHidden: false))
        tracker.setFrontmostPIDForTesting(-41000)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 1002])
        defer { gate.release.signal(); tracker.stop() }
        tracker.scheduleEventReadForTesting(pid: -41000, source: .titleChanged)
        tracker.handleFocusedWindowChanged(pid: -41000)
        await waitForFocus { gate.entered.withLock { $0 } && tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")]?.status == .active }
        let pending = tracker.pendingInventoryWorkForTesting
        desktop.state.withLock { $0.focused = 1002 }
        gate.release.signal()
        for task in pending { await task.value }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-1002")]?.status, .active)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")]?.status, .inactive)
    }

    func testFocusBetweenMonitorsUpdatesButtonsBeforeAnInFlightInventoryReadCompletes() async throws {
        let desktop = BehaviorDesktop()
        desktop.state.withLock {
            $0.windows[1001]?.bounds = CGRect(x: 40, y: 30, width: 800, height: 700)
            $0.windows[1002]?.bounds = CGRect(x: 1040, y: 30, width: 800, height: 700)
            $0.windows[2001]?.bounds = CGRect(x: 80, y: 30, width: 800, height: 700)
        }
        let table = WindowDisplayAttribution.Table(displays: [
            .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 1000, height: 800)),
            .init(uuid: "right", cgFrame: CGRect(x: 1000, y: 0, width: 1000, height: 800))
        ], primaryUUID: "left")
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001, 1002, 2001], onScreenWindowIDs: [1001, 1002, 2001],
            windowIDsByPID: [-41000: [1001, 1002], -42000: [2001]],
            alphaByWindowID: [1001: 1, 1002: 1, 2001: 1])
        let uptime = Mutex<TimeInterval>(1000)
        let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001, 1002, 2001] },
            uptimeProvider: { uptime.withLock { $0 } }, displayTableProvider: { table })
        for pid: pid_t in [-41000, -42000] {
            let records = desktop.state.withLock { $0.windows(for: pid) }
            let entries = records.map { id, record in
                WindowEntry(cgWindowID: id, token: record.groupID, title: record.title, bounds: record.bounds,
                            isMinimized: false, isFocused: record.cgWindowID == 1001 || record.cgWindowID == 2001,
                            everSeenVisible: true, displayUUID: record.cgWindowID == 1002 ? "right" : "left")
            }
            tracker.installFixtureForTesting(AppEntry(pid: pid, bundleIdentifier: try XCTUnwrap(records.first).record.bundleIdentifier,
                appName: pid == -41000 ? "Chrome" : "Codex", activationPolicy: .regular, executablePath: nil,
                windowsByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.cgWindowID, $0) }),
                windowOrder: entries.map(\.cgWindowID), isHidden: false, processGeneration: .init(timeval(tv_sec: 1, tv_usec: 0))))
        }
        tracker.setFrontmostPIDForTesting(-41000)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 1002, 2001])
        let runtime = AppRuntime(tracker: ControlledInventoryLifecycle(tracker))
        let spaces = TaskbarSpaceStore(read: { requests in
            .init(layouts: ["left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1),
                            "right": .init(orderedSpaceIDs: [2], fullscreenSpaceIDs: [], currentSpaceID: 2)],
                  memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, Set([$0.identity.windowID == 1002 ? 2 : 1])) }))
        }, notifications: NotificationCenter())
        let domain = "DeskMote.FocusLatency.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let ordering = StripOrderStore(defaults: defaults)
        let topology = DisplayTopologyStore(initialSnapshot: .init(physicalDisplayCount: 2,
            identifiedDisplayUUIDs: ["left", "right"], attributionTable: table))
        let views = [TaskbarView(frame: CGRect(x: 0, y: 0, width: 1000, height: 32)),
                     TaskbarView(frame: CGRect(x: 0, y: 0, width: 1000, height: 32))]
        let presenters = zip(views, ["left", "right"]).map { view, display in
            TaskbarPresenter(view: view, runtime: runtime, ordering: ordering, topology: topology, spaces: spaces,
                displayUUID: display, backgroundMenu: { _, _ in }, contextMenuVisibilityChanged: { _ in })
        }
        runtime.start()
        spaces.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer { spaces.stop(); runtime.stop(); withExtendedLifetime(presenters) {} }
        func active(_ index: Int, _ window: String) -> Bool {
            views[index].taskbarContent.buttonViews["window:" + window]?.isActiveWindow == true
        }
        func wait(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
            let deadline = ContinuousClock.now + .seconds(1)
            while !predicate(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(1)) }
            XCTAssertTrue(predicate(), file: file, line: line)
        }
        await wait { active(0, "tabgrp-editor-a") }
        tracker.setFrontmostPIDForTesting(-42000)
        desktop.state.withLock { $0.focused = 2001 }
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 1002, 2001])
        tracker.handleFocusedWindowChanged(pid: -42000)
        await wait { active(0, "tabgrp-browser-c") && !active(0, "tabgrp-editor-a") }
        tracker.setFrontmostPIDForTesting(-41000)
        desktop.state.withLock { $0.focused = 1002 }
        tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        await wait { active(1, "tabgrp-editor-b") && !active(0, "tabgrp-browser-c") }
        let gate = FocusInventoryGate()
        desktop.state.withLock { $0.readback.beforeRead = { gate.read($0) } }
        uptime.withLock { $0 += 5 }
        tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
        await wait { gate.state.withLock { $0.entered.contains(0) } }
        let oldRead = tracker.pendingInventoryWorkForTesting
        defer { gate.gates.forEach { $0.signal() } }
        desktop.state.withLock { $0.focused = 1001 }
        tracker.handleFocusedWindowChanged(pid: -41000)
        await wait { active(0, "tabgrp-editor-a") && !active(1, "tabgrp-editor-b") }
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: -41000))
        XCTAssertEqual(gate.state.withLock { $0.inventoryReads }, 1)
        gate.gates[0].signal()
        for task in oldRead { await task.value }
        await wait { active(0, "tabgrp-editor-a") && !active(1, "tabgrp-editor-b") }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")]?.status, .active)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-1002")]?.status, .inactive)
        gate.gates[1].signal()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertTrue(active(0, "tabgrp-editor-a"))
        XCTAssertFalse(active(1, "tabgrp-editor-b"))
        XCTAssertFalse(active(0, "tabgrp-browser-c"))
        XCTAssertEqual(gate.state.withLock { $0.inventoryReads }, 1)
        XCTAssertTrue(views.allSatisfy { $0.attachedWindow == nil })
    }

    func testProcessChurnReleasesGenerationsIncludingUntrackedAndFinderProcesses() {
        let tracker = tracker(reader: LifecycleReader())
        defer { tracker.stop() }
        tracker.setFrontmostPIDForTesting(-1)
        for pid in Int32(40_000)..<41_000 {
            tracker.installFixtureForTesting(.init(pid: pid, bundleIdentifier: "test.app", appName: "App",
                activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            tracker.terminateForTesting(pid: pid)
            tracker.terminateForTesting(pid: pid + 10_000)
        }
        tracker.installFixtureForTesting(.init(pid: 42, bundleIdentifier: "com.apple.finder", appName: "Finder",
            activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
        tracker.terminateForTesting(pid: 42)
        XCTAssertEqual(tracker.mutationGenerationCountForTesting, 0)
        XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
    }

    func testTerminatedProcessReadCannotConsumeReplacementProcessRead() async {
        let reader = LifecycleReader()
        let process = LifecycleProcess()
        let tracker = tracker(reader: reader, process: process)
        defer { tracker.stop() }
        let pid = NSRunningApplication.current.processIdentifier
        func entry(_ title: String) -> AppEntry {
            .init(pid: pid, bundleIdentifier: "test.app", appName: "App", activationPolicy: .regular,
                executablePath: nil, windowsByID: [77: .init(cgWindowID: 77, token: title, title: title,
                    bounds: CGRect(x: 40, y: 40, width: 640, height: 480), isMinimized: false, isFocused: false)],
                windowOrder: [77], isHidden: false)
        }
        tracker.installFixtureForTesting(entry("Original"))
        tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
        await waitForRead(reader)
        let old = tracker.pendingInventoryWorkForTesting
        tracker.terminateForTesting(pid: pid)
        XCTAssertEqual(tracker.mutationGenerationCountForTesting, 0)
        process.generation.withLock { $0 += 1 }
        tracker.installFixtureForTesting(entry("Replacement"))
        tracker.scheduleEventReadForTesting(pid: pid, source: .windowCreated)
        await waitForRead(reader, count: 2)
        reader.gates[0].signal()
        for task in old { await task.value }
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pid))
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pid)?.windowsByID[77]?.title, "Replacement")
        reader.gates[1].signal()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Read 1"])
        XCTAssertEqual(tracker.mutationGenerationCountForTesting, 1)
    }

    func testStandaloneNonmodalSettingsDialogsAreShownWithoutAdmittingSheetsOrUtilityPanels() async {
        let cases: [(modal: Bool?, topLevel: Bool, subrole: String, count: Int)] = [
            (false, true, kAXDialogSubrole as String, 1),
            (true, true, kAXDialogSubrole as String, 0),
            (nil, true, kAXDialogSubrole as String, 0),
            (false, false, kAXDialogSubrole as String, 0),
            (false, true, kAXFloatingWindowSubrole as String, 0)
        ]
        for sample in cases {
            let desktop = BehaviorDesktop()
            desktop.state.withLock {
                $0.windows = $0.windows.filter { $0.key == 1001 }
                $0.windows[1001]?.title = "Profiles"
                $0.readback.subroles[1001] = sample.subrole
                $0.readback.modalWindows[1001] = sample.modal
                if sample.topLevel { $0.readback.topLevelWindows.insert(1001) }
            }
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001], onScreenWindowIDs: [1001],
                windowIDsByPID: [-41000: [1001]], alphaByWindowID: [1001: 1])
            let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001] })
            tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.SettingsApp", appName: "SettingsApp",
                activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            defer { tracker.stop() }
            tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let windows = StripItem.openWindows(from: tracker.snapshot)
            XCTAssertEqual(windows.count, sample.count, "modal=\(String(describing: sample.modal)) topLevel=\(sample.topLevel) subrole=\(sample.subrole)")
            if sample.count == 1 { XCTAssertEqual(windows.first?.title, "Profiles") }
        }
    }

    func testCustomWindowIsDiscoveredThroughEachAdmissionPathWithAnEmptyList() async throws {
        for source in ["seed", "scan", "launchRetry"] {
            for listed in [false, true] {
                let pid = ProcessInfo.processInfo.processIdentifier
                let desktop = BehaviorDesktop(browserPID: pid)
                desktop.state.withLock {
                    $0.focused = 2001
                    $0.windows[2001]?.title = "Scene"
                    $0.readback.subroles[2001] = kAXUnknownSubrole as String
                    $0.readback.modalWindows[2001] = false
                    $0.readback.topLevelWindows.insert(2001)
                    $0.readback.enumeratedWindows[pid] = listed ? [2001] : []
                }
                let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [2001], onScreenWindowIDs: [2001],
                    windowIDsByPID: [pid: [2001]], alphaByWindowID: [2001: 1], parentWindowIDs: [2001: 0])
                let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                    cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [2001] })
                defer { tracker.stop() }
                let app = FamilyRunningApplication(pid: pid, identifier: "test.Renderer", policy: .regular,
                    path: "/Applications/Renderer.app")
                tracker.runAdmissionForTesting(source: source, app: app, application: app.eligibility)
                await drainInventory(tracker)
                let window = try XCTUnwrap(tracker.snapshot.windows.values.first, "\(source), listed=\(listed)")
                XCTAssertEqual(tracker.snapshot.windows.count, 1)
                XCTAssertEqual(window.cgWindowID, 2001)
                XCTAssertEqual(window.pid, pid)
                XCTAssertEqual(window.title, "Scene")
                if source == "seed", !listed {
                    desktop.state.withLock { $0.processes.generationsByPID[pid] = window.processGeneration }
                    let executor = PlatformActionExecutor(reader: AXWindowReader(accessibility: desktop), system: desktop.workspace, focusBackend: desktop.focus)
                    func execute(_ kind: PlatformActionRequest.ActionKind, minimized: Bool = false) -> Bool {
                        executor.execute(.init(kind: kind, windowID: window.id), snapshot: tracker.snapshot,
                            forcedMinimizedPrior: minimized, cancellation: OperationCancellation(), onHandoffTarget: nil)
                    }
                    XCTAssertTrue(execute(.minimizeWindow))
                    XCTAssertEqual(desktop.state.withLock { $0.windows[2001]?.status }, .minimized)
                    XCTAssertTrue(execute(.activateWindow, minimized: true))
                    XCTAssertEqual(desktop.state.withLock { $0.windows[2001]?.status }, .active)
                    XCTAssertTrue(execute(.closeWindow))
                    XCTAssertNil(desktop.state.withLock { $0.windows[2001] })
                    XCTAssertEqual(desktop.state.withLock { $0.windows[1002]?.status }, .inactive)
                    XCTAssertEqual(desktop.state.withLock { $0.windows[1001]?.status }, .inactive)
                }
            }
        }
    }

    func testCustomWindowAdmissionRequiresIndependentNativeAndSemanticEvidence() async {
        for rejection in ["child", "utility", "modal", "unreadModal", "nested", "unreadRoot",
                          "foreignCG", "offLayer", "transparent", "untitledInactive", "tooSmall"] {
            let desktop = BehaviorDesktop()
            desktop.state.withLock {
                $0.windows = $0.windows.filter { $0.key == 1001 }
                $0.readback.subroles[1001] = rejection == "utility" ? kAXFloatingWindowSubrole as String : kAXUnknownSubrole as String
                $0.readback.modalWindows[1001] = rejection == "unreadModal" ? nil : rejection == "modal"
                if rejection != "nested" { $0.readback.topLevelWindows.insert(1001) }
                if rejection == "untitledInactive" { $0.windows[1001]?.title = ""; $0.focused = nil }
                if rejection == "tooSmall" { $0.windows[1001]?.bounds = CGRect(x: 40, y: 40, width: 20, height: 20) }
            }
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001], onScreenWindowIDs: [1001],
                windowIDsByPID: rejection == "offLayer" ? [:] : [rejection == "foreignCG" ? -42000 : -41000: [1001]],
                alphaByWindowID: [1001: rejection == "transparent" ? 0 : 1],
                parentWindowIDs: rejection == "unreadRoot" ? [:] : [1001: rejection == "child" ? 2000 : 0])
            let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001] })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Renderer", appName: "Renderer",
                activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
            await drainInventory(tracker)
            XCTAssertTrue(tracker.snapshot.windows.isEmpty, rejection)
        }
    }

    func testUntitledCustomWindowNeedsExactWindowFocus() async {
        let cases: [(NSApplication.ActivationPolicy, Bool)] = [
            (.regular, false), (.regular, true), (.accessory, false), (.accessory, true)
        ]
        for (policy, focused) in cases {
            let desktop = BehaviorDesktop()
            desktop.state.withLock {
                $0.windows = $0.windows.filter { $0.key == 1001 }
                $0.windows[1001]?.title = ""
                $0.readback.subroles[1001] = kAXUnknownSubrole as String
                $0.readback.modalWindows[1001] = false
                $0.readback.topLevelWindows.insert(1001)
                $0.focused = focused ? 1001 : nil
            }
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001], onScreenWindowIDs: [1001],
                windowIDsByPID: [-41000: [1001]], alphaByWindowID: [1001: 1], parentWindowIDs: [1001: 0])
            let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001] })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Renderer", appName: "Renderer",
                activationPolicy: policy, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
            await drainInventory(tracker)
            XCTAssertEqual(tracker.snapshot.windows.count, focused ? 1 : 0)
        }
    }

    func testChangingFocusBetweenOverlappingCustomRootsPreservesIndependentSeats() async throws {
        for listed in [false, true] {
            let desktop = BehaviorDesktop()
            desktop.state.withLock {
                if !listed { $0.readback.enumeratedWindows[-41000] = [] }
                for id: CGWindowID in [1001, 1002] {
                    $0.windows[id]?.title = ""
                    $0.readback.subroles[id] = kAXUnknownSubrole as String
                    $0.readback.modalWindows[id] = false
                    $0.readback.topLevelWindows.insert(id)
                }
            }
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001, 1002], onScreenWindowIDs: [1001, 1002],
                windowIDsByPID: [-41000: [1001, 1002]], alphaByWindowID: [1001: 1, 1002: 1],
                parentWindowIDs: [1001: 0, 1002: 0])
            let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001, 1002] })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Renderer", appName: "Renderer",
                activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
            await drainInventory(tracker)
            let originalID = try XCTUnwrap(tracker.snapshot.windows.values.first?.id)
            for focused: CGWindowID in [1002, 1001, 1002] {
                desktop.state.withLock { $0.focused = focused }
                tracker.handleFocusedWindowChanged(pid: -41000)
                await drainInventory(tracker)
                XCTAssertEqual(Set(tracker.snapshot.windows.values.compactMap(\.cgWindowID)), [1001, 1002])
                XCTAssertEqual(tracker.snapshot.windows[originalID]?.cgWindowID, 1001)
                XCTAssertTrue(tracker.fixtureAppForTesting(pid: -41000)?.windowsByID.values.allSatisfy { $0.priorTabWindowNumbers.isEmpty } == true)
            }
        }
    }

    func testConfirmedNativeChildRetiresWithoutTreatingMissingParentDataAsAbsence() async {
        for outcome in ["child", "unreadChild", "unknownParent", "failedCapture"] {
            let pid = ProcessInfo.processInfo.processIdentifier
            let desktop = BehaviorDesktop(browserPID: pid)
            desktop.state.withLock {
                $0.focused = 2001
                $0.readback.enumeratedWindows[pid] = [2001]
                $0.readback.subroles[2001] = kAXUnknownSubrole as String
                $0.readback.modalWindows[2001] = false
                $0.readback.topLevelWindows.insert(2001)
            }
            let original = AppTrackerCGWindowSnapshot(allWindowIDs: [2001], onScreenWindowIDs: [2001],
                windowIDsByPID: [pid: [2001]], alphaByWindowID: [2001: 1], parentWindowIDs: [2001: 0])
            let current = Mutex(original)
            let uptime = Mutex<TimeInterval>(1000)
            let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
                cgSnapshotProvider: { current.withLock { $0 } }, onScreenWindowIDsProvider: { [2001] },
                uptimeProvider: { uptime.withLock { $0 } })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(AppEntry(pid: pid, bundleIdentifier: "test.Renderer", appName: "Renderer",
                activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
            tracker.scheduleEventReadForTesting(pid: pid, source: .frontmostRefresh)
            await drainInventory(tracker)
            XCTAssertEqual(tracker.snapshot.windows.count, 1)
            XCTAssertEqual(AXElementCache.shared.containsForTesting(pid: pid, cgWindowID: 2001), true)
            current.withLock {
                $0 = outcome == "failedCapture" ? .failed : AppTrackerCGWindowSnapshot(
                    allWindowIDs: [2001], onScreenWindowIDs: [2001], windowIDsByPID: [pid: [2001]],
                    alphaByWindowID: [2001: 1], parentWindowIDs: outcome == "unknownParent" ? [:] : [2001: 2000])
            }
            if outcome == "unreadChild" { XCTAssertTrue(desktop.state.withLock { $0.readback.unreadInventories.insert(pid).inserted }) }
            uptime.withLock { $0 += 5 }
            tracker.scheduleEventReadForTesting(pid: pid, source: .frontmostRefresh)
            await drainInventory(tracker)
            let detached = outcome == "child" || outcome == "unreadChild"
            XCTAssertEqual(tracker.snapshot.windows.count, detached ? 0 : 1, outcome)
            XCTAssertEqual(AXElementCache.shared.containsForTesting(pid: pid, cgWindowID: 2001), !detached, outcome)
            if detached {
                current.withLock { $0 = original }
                _ = desktop.state.withLock { $0.readback.unreadInventories.remove(pid) }
                uptime.withLock { $0 += 5 }
                tracker.scheduleEventReadForTesting(pid: pid, source: .frontmostRefresh)
                await drainInventory(tracker)
                XCTAssertEqual(tracker.snapshot.windows.count, 1, "A detached root must return without a destroy tombstone")
            }
        }
    }

    func testKnownUntitledCustomRootRefreshesMinimizedStateAfterFocusIsLost() async {
        let desktop = BehaviorDesktop()
        desktop.state.withLock {
            $0.windows[1001]?.title = ""
            $0.readback.enumeratedWindows[-41000] = [1001]
            $0.readback.subroles[1001] = kAXUnknownSubrole as String
            $0.readback.modalWindows[1001] = false
            $0.readback.topLevelWindows.insert(1001)
        }
        let current = Mutex(AppTrackerCGWindowSnapshot(allWindowIDs: [1001], onScreenWindowIDs: [1001],
            windowIDsByPID: [-41000: [1001]], alphaByWindowID: [1001: 1], parentWindowIDs: [1001: 0]))
        let uptime = Mutex<TimeInterval>(1000)
        let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
            cgSnapshotProvider: { current.withLock { $0 } }, onScreenWindowIDsProvider: { [] },
            uptimeProvider: { uptime.withLock { $0 } })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Renderer", appName: "Renderer",
            activationPolicy: .regular, executablePath: nil, windowsByID: [:], windowOrder: [], isHidden: false))
        tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(tracker.snapshot.windows.count, 1)
        desktop.state.withLock { $0.focused = nil; $0.windows[1001]?.status = .minimized }
        current.withLock {
            $0 = AppTrackerCGWindowSnapshot(allWindowIDs: [1001], onScreenWindowIDs: [],
                windowIDsByPID: [-41000: [1001]], alphaByWindowID: [1001: 1], parentWindowIDs: [1001: 0])
        }
        uptime.withLock { $0 += 5 }
        tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .minimized)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: -41000)?.windowsByID[1001]?.isMinimized, true)
    }

    func testFreshConfirmedFocusIsAppliedBeforeCustomWindowEligibility() async {
        let desktop = BehaviorDesktop()
        let gate = CustomFocusGate()
        desktop.state.withLock {
            for id: CGWindowID in [1001, 1002] {
                $0.windows[id]?.title = ""
                $0.readback.subroles[id] = kAXUnknownSubrole as String
                $0.readback.modalWindows[id] = false
                $0.readback.topLevelWindows.insert(id)
            }
            $0.readback.beforeRead = { gate.read($0) }
        }
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [1001, 1002], onScreenWindowIDs: [1001, 1002],
            windowIDsByPID: [-41000: [1001, 1002]], alphaByWindowID: [1001: 1, 1002: 1],
            parentWindowIDs: [1001: 0, 1002: 0])
        let tracker = AppTracker(reader: AXWindowReader(accessibility: desktop), processProvider: LifecycleProcess(),
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [1001, 1002] })
        defer { gate.first.signal(); gate.second.signal(); tracker.stop() }
        let entries = [UInt32(1001)].map { id in
            WindowEntry(cgWindowID: id, token: "tabgrp-\(id)", title: "",
                bounds: CGRect(x: 0, y: 30, width: 1920, height: 1050),
                isMinimized: false, isFocused: id == 1001, everSeenVisible: true)
        }
        tracker.installFixtureForTesting(AppEntry(pid: -41000, bundleIdentifier: "test.Renderer", appName: "Renderer",
            activationPolicy: .regular, executablePath: nil,
            windowsByID: Dictionary(uniqueKeysWithValues: entries.map { ($0.cgWindowID, $0) }),
            windowOrder: [1001], isHidden: false))
        tracker.setFrontmostPIDForTesting(-41000)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 1002])
        tracker.scheduleEventReadForTesting(pid: -41000, source: .frontmostRefresh)
        await waitForFocus { gate.state.withLock { $0.heldFirst } }
        let old = tracker.pendingInventoryWorkForTesting
        desktop.state.withLock { $0.focused = 1002 }
        tracker.handleFocusedWindowChanged(pid: -41000)
        await waitForFocus { tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")]?.status == .inactive }
        XCTAssertNil(tracker.snapshot.windows[WindowID(rawValue: "cgw-1002")])
        gate.first.signal()
        for task in old { await task.value }
        await waitForFocus { gate.state.withLock { $0.heldSecond } }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-1002")]?.status, .active)
        XCTAssertEqual(tracker.snapshot.windows.count, 2)
    }

    private func familyFocusTracker(
        _ desktop: FamilyFocusAccessibility,
        process: FamilyFocusProcess = FamilyFocusProcess(),
        reader: (any AppTrackerWindowReading)? = nil,
        frontmostPIDProvider: @escaping @MainActor () -> pid_t? = { -41000 }
    ) async -> AppTracker {
        let windowsByPID = desktop.desktop.state.withLock { state in
            Dictionary(grouping: state.windows.values, by: \.pid).mapValues { Set($0.compactMap(\.cgWindowID)) }
        }
        let windowIDs = Set(windowsByPID.values.flatMap { $0 })
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: windowIDs, onScreenWindowIDs: windowIDs,
            windowIDsByPID: windowsByPID, alphaByWindowID: [:])
        let tracker = AppTracker(reader: reader ?? AXWindowReader(accessibility: desktop), processProvider: process,
            cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { windowIDs },
            frontmostPIDProvider: frontmostPIDProvider,
            makeWindowObserver: { pid in AppWindowObserver(pid: pid, makeSession: { _, _ in nil }) })
        tracker.setFrontmostPIDForTesting(-41000)
        for app in FamilyRunningApplication.family {
            tracker.runAdmissionForTesting(source: "seed", app: app, application: app.eligibility)
            await drainInventory(tracker)
        }
        return tracker
    }

    private func drainInventory(_ tracker: AppTracker) async {
        while !tracker.pendingInventoryWorkForTesting.isEmpty {
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
        }
    }

    private func assertFamilyActions(_ tracker: AppTracker, active: CGWindowID?, windowCount: Int = 3,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(tracker.snapshot.windows.count, windowCount, file: file, line: line)
        let planner = LifecycleActionPlanner(isAppFrontmost: { $0 == -41000 || $0 == -44000 })
        for window in tracker.snapshot.windows.values {
            XCTAssertEqual(window.status, window.cgWindowID == active ? .active : .inactive, file: file, line: line)
            XCTAssertEqual(planner.plan(intent: .toggle(window.id), snapshot: tracker.snapshot).kind,
                           window.cgWindowID == active ? .minimizeWindow : .activateWindow, file: file, line: line)
        }
    }

    func testFrontmostHostDoesNotPromoteFreshLocalFocusFromMultipleHelpers() async {
        let desktop = FamilyFocusAccessibility()
        let tracker = await familyFocusTracker(desktop)
        defer { tracker.stop() }
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 1001)
        XCTAssertTrue(desktop.desktop.state.withLock { $0.writes.isEmpty })
    }

    func testUnreadSystemFocusCannotMinimizeAnyCachedHelperWindow() async {
        let desktop = FamilyFocusAccessibility()
        let tracker = await familyFocusTracker(desktop)
        defer { tracker.stop() }
        desktop.state.withLock { $0.systemError = .cannotComplete }
        tracker.handleFocusedWindowChanged(pid: -42000)
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)
    }

    func testFrontmostHelperUsesExactLocalFocusWhenSystemFocusIsUnread() async {
        let desktop = FamilyFocusAccessibility()
        let frontmost = Mutex<pid_t>(-41000)
        let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { frontmost.withLock { $0 } })
        defer { tracker.stop() }
        desktop.state.withLock { $0.systemError = .cannotComplete }
        frontmost.withLock { $0 = -44000 }
        tracker.setFrontmostPIDForTesting(-44000)
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)

        assertFamilyActions(tracker, active: 3000)

        frontmost.withLock { $0 = -41000 }
        tracker.setFrontmostPIDForTesting(-41000)
        tracker.handleFocusedWindowChanged(pid: -41000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)

        frontmost.withLock { $0 = -44000 }
        tracker.setFrontmostPIDForTesting(-44000)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 2001, 3000])
        assertFamilyActions(tracker, active: nil)
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)
    }

    func testExactSystemFocusOverridesContradictoryNativeHelperLocalFocus() async {
        let desktop = FamilyFocusAccessibility()
        let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { -44000 })
        defer { tracker.stop() }
        tracker.setFrontmostPIDForTesting(-44000)
        desktop.state.withLock { $0.focused = 2001 }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)

        assertFamilyActions(tracker, active: 2001)

        desktop.state.withLock { $0.focused = nil }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)
    }

    func testFrontmostHelperRejectsLocalAXFocusForAReplacedElementWithTheSameCGNumber() async {
        let desktop = FamilyFocusAccessibility()
        let capture = Mutex((armed: false, held: false))
        let release = DispatchSemaphore(value: 0)
        let reader = FamilyFocusReader(reader: AXWindowReader(accessibility: desktop), afterLocalRead: { pid, result in
            guard pid == -44000, result.result == .window(3000) else { return }
            let shouldHold = capture.withLock { state in
                guard state.armed else { return false }
                state.armed = false
                state.held = true
                return true
            }
            if shouldHold { _ = release.wait(timeout: .now() + 3) }
        })
        let tracker = await familyFocusTracker(desktop, reader: reader, frontmostPIDProvider: { -44000 })
        defer { release.signal(); tracker.stop() }
        tracker.setFrontmostPIDForTesting(-44000)
        desktop.state.withLock { $0.systemError = .cannotComplete }
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)

        capture.withLock { $0.armed = true }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { capture.withLock { $0.held } }
        desktop.state.withLock { $0.replacedHelperWindow = true }
        tracker.scheduleEventReadForTesting(pid: -44000, source: .titleChanged)
        let id = WindowID(rawValue: "cgw-3000")
        await waitForFocus { tracker.snapshot.windows[id]?.actionTarget?.element == AXElementKey(e: desktop.replacement) }
        release.signal()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)

        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)
    }

    func testLateLocalFocusCannotHighlightAReusedHelperProcessGeneration() async {
        let desktop = FamilyFocusAccessibility()
        let process = FamilyFocusProcess()
        let didCapture = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let reader = FamilyFocusReader(reader: AXWindowReader(accessibility: desktop), afterLocalRead: { pid, result in
            guard pid == -44000, result.result == .window(3000) else { return }
            let first = didCapture.withLock { captured in
                defer { captured = true }
                return !captured
            }
            if first { _ = release.wait(timeout: .now() + 3) }
        })
        let tracker = await familyFocusTracker(desktop, process: process, reader: reader, frontmostPIDProvider: { -44000 })
        defer { release.signal(); tracker.stop() }
        tracker.setFrontmostPIDForTesting(-44000)
        desktop.state.withLock { $0.systemError = .cannotComplete }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { didCapture.withLock { $0 } }

        process.generations.withLock { $0[-44000] = 11 }
        desktop.state.withLock { $0.localFocusUnavailable = true }
        tracker.handleAppTerminated(pid: -44000)
        let app = FamilyRunningApplication.family[2]
        tracker.runAdmissionForTesting(source: "seed", app: app, application: app.eligibility)
        let windowID = WindowID(rawValue: "cgw-3000")
        await waitForFocus { tracker.snapshot.windows[windowID]?.processGeneration?.seconds == 11 }
        release.signal()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)

        desktop.state.withLock { $0.localFocusUnavailable = false }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)
    }

    func testPeriodicReconcileRefreshesLocalHelperFocusWithoutUnneededInventoryReads() async {
        let desktop = FamilyFocusAccessibility(additionalHelperWindow: true)
        let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { -44000 })
        defer { tracker.stop() }
        tracker.setFrontmostPIDForTesting(-44000)
        for app in FamilyRunningApplication.family {
            tracker.setObserverActiveForTesting(pid: app.processIdentifier, active: true)
        }
        desktop.state.withLock { $0.systemError = .cannotComplete }
        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000, windowCount: 4)
        let inventoryReads = desktop.state.withLock { $0.inventoryReads }

        desktop.state.withLock { $0.localFocusUnavailable = true }
        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000, windowCount: 4)

        desktop.state.withLock { $0.localFocusUnavailable = false; $0.localFocusedHelperWindow = 3001 }
        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3001, windowCount: 4)
        XCTAssertEqual(desktop.state.withLock { $0.inventoryReads }, inventoryReads)
    }

    func testLateLocalFocusCannotPublishAfterOnlyTheLiveForegroundChanges() async {
        let desktop = FamilyFocusAccessibility()
        let frontmost = Mutex<pid_t>(-44000)
        let captured = Mutex(false)
        let release = DispatchSemaphore(value: 0)
        let reader = FamilyFocusReader(reader: AXWindowReader(accessibility: desktop), afterLocalRead: { pid, result in
            guard pid == -44000, result.result == .window(3000) else { return }
            let first = captured.withLock { value in
                defer { value = true }
                return !value
            }
            if first { _ = release.wait(timeout: .now() + 3) }
        })
        let tracker = await familyFocusTracker(desktop, reader: reader, frontmostPIDProvider: { frontmost.withLock { $0 } })
        defer { release.signal(); tracker.stop() }
        tracker.setFrontmostPIDForTesting(-44000)
        desktop.state.withLock { $0.systemError = .cannotComplete }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { captured.withLock { $0 } }

        frontmost.withLock { $0 = -41000 }
        release.signal()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)
    }

    func testLiveHelperForegroundCanRecoverAMissedActivationFromTheCachedHost() async {
        for refresh in [false, true] {
            let desktop = FamilyFocusAccessibility()
            let frontmost = Mutex<pid_t>(-41000)
            let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { frontmost.withLock { $0 } })
            defer { tracker.stop() }
            assertFamilyActions(tracker, active: 1001)
            desktop.state.withLock { $0.systemError = .cannotComplete }

            frontmost.withLock { $0 = -44000 }
            if refresh { tracker.refreshFrontmostWindow() }
            else { tracker.handleFocusedWindowChanged(pid: -44000) }
            await drainInventory(tracker)
            assertFamilyActions(tracker, active: 3000)
        }
    }

    func testLateExactSystemFocusCannotPublishAfterOnlyTheLiveForegroundLeavesTheFamily() async {
        let desktop = FamilyFocusAccessibility()
        let frontmost = Mutex<pid_t>(-41000)
        let state = Mutex((armed: false, captured: false))
        let release = DispatchSemaphore(value: 0)
        let reader = FamilyFocusReader(reader: AXWindowReader(accessibility: desktop), afterSystemRead: { result in
            guard result.result == .window(pid: -44000, windowID: 3000) else { return }
            let hold = state.withLock { values in
                guard values.armed else { return false }
                values.armed = false
                values.captured = true
                return true
            }
            if hold { _ = release.wait(timeout: .now() + 3) }
        })
        let tracker = await familyFocusTracker(desktop, reader: reader, frontmostPIDProvider: { frontmost.withLock { $0 } })
        defer { release.signal(); tracker.stop() }
        desktop.state.withLock { $0.focused = 3000 }
        state.withLock { $0.armed = true }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { state.withLock { $0.captured } }

        frontmost.withLock { $0 = -45000 }
        release.signal()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: nil)
    }

    func testSystemSelectedHelperCanMinimizeWhileOtherFamilyWindowsActivate() async {
        let desktop = FamilyFocusAccessibility()
        desktop.state.withLock { $0.focused = 3000 }
        let tracker = await familyFocusTracker(desktop)
        defer { tracker.stop() }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)
    }

    func testReplacingTheFocusedHelperElementRefreshesSystemFocusWithoutReadingOtherInventories() async {
        let desktop = FamilyFocusAccessibility()
        desktop.state.withLock { $0.focused = 3000 }
        let tracker = await familyFocusTracker(desktop)
        defer { tracker.stop() }
        assertFamilyActions(tracker, active: 3000)
        let reads = desktop.state.withLock { $0.inventoryReads }
        let id = WindowID(rawValue: "cgw-3000")
        let original = tracker.snapshot.windows[id]

        desktop.state.withLock {
            $0.replacedHelperWindow = true
            $0.focused = 2001
        }
        tracker.scheduleEventReadForTesting(pid: -44000, source: .titleChanged)
        await drainInventory(tracker)

        XCTAssertEqual(tracker.snapshot.windows[id]?.groupID, original?.groupID)
        XCTAssertEqual(tracker.snapshot.windows[id]?.actionTarget?.element, AXElementKey(e: desktop.replacement))
        assertFamilyActions(tracker, active: 2001)
        XCTAssertEqual(desktop.state.withLock { $0.inventoryReads[-41000] }, reads[-41000])
        XCTAssertEqual(desktop.state.withLock { $0.inventoryReads[-42000] }, reads[-42000])
    }

    func testLateSystemFocusCannotHighlightAReplacementHelperElement() async {
        let desktop = FamilyFocusAccessibility()
        let gateState = Mutex((armed: false, result: AXSystemFocusedWindowRead?.none, released: false))
        let release = DispatchSemaphore(value: 0)
        let reader = FamilyFocusReader(reader: AXWindowReader(accessibility: desktop), afterSystemRead: { result in
            let shouldHold = gateState.withLock { state in
                guard state.armed else { return false }
                state.armed = false
                state.result = result.result
                return true
            }
            guard shouldHold else { return }
            let released = release.wait(timeout: .now() + 5) == .success
            gateState.withLock { $0.released = released }
        })
        desktop.state.withLock { $0.focused = 3000 }
        let tracker = await familyFocusTracker(desktop, reader: reader)
        defer { release.signal(); tracker.stop() }
        assertFamilyActions(tracker, active: 3000)
        gateState.withLock { $0.armed = true }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { gateState.withLock { $0.result != nil } }
        XCTAssertEqual(gateState.withLock { $0.result }, .window(pid: -44000, windowID: 3000))

        desktop.state.withLock {
            $0.replacedHelperWindow = true
            $0.focused = 2001
        }
        let id = WindowID(rawValue: "cgw-3000")
        let replacement = AXElementKey(e: desktop.replacement)
        tracker.scheduleEventReadForTesting(pid: -44000, source: .titleChanged)
        await waitForFocus { tracker.snapshot.windows[id]?.actionTarget?.element == replacement }
        var replacementStatuses: [WindowStatus] = []
        let subscription = tracker.$snapshot.sink { snapshot in
            if let window = snapshot.windows[id], window.actionTarget?.element == replacement {
                replacementStatuses.append(window.status)
            }
        }
        defer { subscription.cancel() }
        release.signal()
        await drainInventory(tracker)

        XCTAssertTrue(gateState.withLock { $0.released })
        XCTAssertFalse(replacementStatuses.contains(.active))
        assertFamilyActions(tracker, active: 2001)
    }

    func testExcludedAndSelfApplicationActivationClearsThePreviousActiveHighlight() async {
        for excluded in [FamilyRunningApplication(pid: -45000, identifier: DockWindowEligibilityPolicy.selfBundleIdentifier,
                                                  policy: .regular, path: "/Applications/DeskMote.app"),
                         FamilyRunningApplication(pid: -46000, identifier: "test.Excluded", policy: .prohibited,
                                                  path: "/Applications/Excluded.app")] {
            let notifications = NotificationCenter()
            let tracker = focusTracker(FocusLifecycleReader(blockFirst: false), focused: 77, notifications: notifications)
            tracker.runAdmissionForTesting(source: "seed", app: excluded, application: excluded.eligibility)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            tracker.start()
            defer { tracker.stop() }
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            tracker.setFrontmostPIDForTesting(42)
            tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77, 88])
            XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.status, .active)
            notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: nil,
                               userInfo: [NSWorkspace.applicationUserInfoKey: excluded])
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.status, .inactive)
        }
    }

    func testFamilySystemFocusReadCoalescesABurstAndSnapshotBuildingDoesNotReadAX() async {
        let desktop = FamilyFocusAccessibility()
        let tracker = await familyFocusTracker(desktop)
        defer { desktop.gate.signal(); tracker.stop() }
        let originalReads = desktop.state.withLock { $0.systemReads }
        for _ in 0..<20 { tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 2001, 3000]) }
        XCTAssertEqual(desktop.state.withLock { $0.systemReads }, originalReads)
        desktop.state.withLock { $0.blockAtRead = originalReads + 1 }
        tracker.handleFocusedWindowChanged(pid: -44000)
        await waitForFocus { desktop.state.withLock { $0.systemReads == originalReads + 1 } }
        desktop.state.withLock { $0.focused = 3000 }
        for _ in 0..<20 { tracker.handleFocusedWindowChanged(pid: -44000) }
        desktop.gate.signal()
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)
        XCTAssertLessThanOrEqual(desktop.state.withLock { $0.systemReads } - originalReads, 4)
        XCTAssertFalse(desktop.state.withLock { $0.usedMainThread })
    }

    func testStablePeriodicHelperFocusDoesNotRepublishOrClearTheActiveSnapshot() async {
        let desktop = FamilyFocusAccessibility()
        desktop.state.withLock { $0.focused = 3000 }
        let tracker = await familyFocusTracker(desktop)
        defer { tracker.stop() }
        assertFamilyActions(tracker, active: 3000)
        var publications = 0
        let subscription = tracker.$snapshot.sink { _ in publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<5 {
            tracker.runPeriodicReconcileForTesting()
            await drainInventory(tracker)
            assertFamilyActions(tracker, active: 3000)
        }
        XCTAssertEqual(publications, 1)
    }

    func testPeriodicReconcileRefreshesHelperSystemFocusAfterMissedActivation() async {
        let desktop = FamilyFocusAccessibility()
        let livePID = Mutex<pid_t>(-45000)
        let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { livePID.withLock { $0 } })
        defer { tracker.stop() }
        tracker.setFrontmostPIDForTesting(-45000)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 2001, 3000])
        assertFamilyActions(tracker, active: nil)
        desktop.state.withLock { $0.focused = 3000 }
        livePID.withLock { $0 = -41000 }

        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)

        assertFamilyActions(tracker, active: 3000)
    }

    func testPeriodicReconcileRefreshesMissedSystemFocusChangeWhileAHelperStaysFrontmost() async {
        let desktop = FamilyFocusAccessibility()
        let tracker = await familyFocusTracker(desktop, frontmostPIDProvider: { -44000 })
        defer { tracker.stop() }
        desktop.state.withLock { $0.focused = 3000 }
        tracker.setFrontmostPIDForTesting(-44000)
        tracker.handleFocusedWindowChanged(pid: -44000)
        await drainInventory(tracker)
        assertFamilyActions(tracker, active: 3000)

        desktop.state.withLock { $0.focused = 2001 }
        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)

        assertFamilyActions(tracker, active: 2001)
    }

    func testLateFamilySystemFocusCannotPublishForAReplacedHelperOrHost() async {
        for replacedPID: pid_t in [-41000, -44000] {
            let desktop = FamilyFocusAccessibility()
            let process = FamilyFocusProcess()
            let tracker = await familyFocusTracker(desktop, process: process)
            defer { desktop.gate.signal(); tracker.stop() }
            let nextRead = desktop.state.withLock { $0.systemReads + 1 }
            desktop.state.withLock { $0.focused = 3000; $0.blockAtRead = nextRead }
            tracker.handleFocusedWindowChanged(pid: -44000)
            await waitForFocus { desktop.state.withLock { $0.systemReads == nextRead } }
            process.generations.withLock { $0[replacedPID] = 11 }
            desktop.gate.signal()
            await drainInventory(tracker)
            XCTAssertFalse(tracker.snapshot.windows.values.contains { $0.status == .active })
            XCTAssertNil(tracker.snapshot.windows[WindowID(rawValue: "cgw-3000")])
        }
    }

    func testLateFamilySystemFocusCannotRestoreHighlightAfterAFrontmostChangeOrStop() async {
        for stop in [false, true] {
            let desktop = FamilyFocusAccessibility()
            let tracker = await familyFocusTracker(desktop)
            defer { desktop.gate.signal(); tracker.stop() }
            let nextRead = desktop.state.withLock { $0.systemReads + 1 }
            desktop.state.withLock { $0.focused = 3000; $0.blockAtRead = nextRead }
            tracker.handleFocusedWindowChanged(pid: -44000)
            await waitForFocus { desktop.state.withLock { $0.systemReads == nextRead } }
            let pending = tracker.pendingInventoryWorkForTesting
            if stop { tracker.stop() }
            else {
                tracker.setFrontmostPIDForTesting(-45000)
                tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 2001, 3000])
            }
            desktop.gate.signal()
            for task in pending { await task.value }
            XCTAssertFalse(tracker.snapshot.windows.values.contains { $0.status == .active })
            if stop { XCTAssertTrue(tracker.snapshot.windows.isEmpty) }
        }
    }

    func testSystemFocusConfirmationCannotOutliveASeatMutation() async throws {
        for delayed in [false, true] {
            let desktop = FamilyFocusAccessibility()
            desktop.state.withLock { $0.focused = 3000 }
            let tracker = await familyFocusTracker(desktop)
            defer { desktop.gate.signal(); tracker.stop() }
            if delayed {
                let nextRead = desktop.state.withLock { $0.systemReads + 1 }
                desktop.state.withLock { $0.blockAtRead = nextRead }
                tracker.handleFocusedWindowChanged(pid: -44000)
                await waitForFocus { desktop.state.withLock { $0.systemReads == nextRead } }
            }
            var replacement = try XCTUnwrap(tracker.fixtureAppForTesting(pid: -44000))
            replacement.windowsByID[3000] = WindowEntry(cgWindowID: 3000, token: "replacement-native-seat", title: "Replacement",
                bounds: CGRect(x: 0, y: 30, width: 1920, height: 1050), isMinimized: false, isFocused: true)
            tracker.installFixtureForTesting(replacement)
            tracker.rebuildSnapshotForTesting(onScreenCGIDs: [1001, 2001, 3000])
            desktop.gate.signal()
            await drainInventory(tracker)
            assertFamilyActions(tracker, active: nil)
        }
    }

    func testSystemFocusReadResolvesAControlToItsNativeHelperWindowWithoutInventory() {
        let desktop = FamilyFocusAccessibility()
        desktop.state.withLock { $0.focused = 3000; $0.focusedControl = true }
        let result = AXWindowReader(accessibility: desktop).systemFocusedWindowRead(messagingTimeout: 0.05,
            cancellation: OperationCancellation())
        XCTAssertEqual(result.result, .window(pid: -44000, windowID: 3000))
        XCTAssertEqual(desktop.state.withLock { $0.attributes }, [kAXFocusedUIElementAttribute as String,
            kAXRoleAttribute as String, kAXWindowAttribute as String, kAXFocusedUIElementAttribute as String])
    }

    func testSystemFocusReadDoesNotChangeTheClientGlobalMessagingTimeout() {
        let desktop = FamilyFocusAccessibility()
        let result = AXWindowReader(accessibility: desktop).systemFocusedWindowRead(messagingTimeout: 0.05,
            cancellation: OperationCancellation())
        XCTAssertEqual(result.result, .window(pid: -41000, windowID: 1001))
        XCTAssertEqual(desktop.state.withLock { $0.systemTimeoutWrites }, 0)
    }

    func testSystemFocusValidatesTheOriginalControlBeforeConfirmingNoWindow() {
        for mode in ["stable", "changed", "cancelled"] {
            let desktop = FamilyFocusAccessibility()
            let cancellation = OperationCancellation()
            desktop.state.withLock {
                $0.focused = 3000
                $0.focusedControl = true
                $0.controlOwner = -44000
                $0.childError = .noValue
                $0.beforeRead = { [weak desktop] attribute in
                    guard attribute == kAXWindowAttribute as String else { return }
                    if mode == "changed" {
                        desktop?.state.withLock { $0.focused = 1001; $0.focusedControl = false }
                    }
                    if mode == "cancelled" { cancellation.cancel() }
                }
            }
            let result = AXWindowReader(accessibility: desktop).systemFocusedWindowRead(messagingTimeout: 0.05,
                cancellation: cancellation)
            switch mode {
            case "stable": XCTAssertEqual(result.result, .none)
            case "changed": XCTAssertEqual(result.result, .unread(.invalidUIElement))
            default: XCTAssertEqual(result.result, .unread(.cannotComplete))
            }
            XCTAssertNil(result.windowElement)
            XCTAssertEqual(desktop.state.withLock { $0.systemReads }, mode == "cancelled" ? 1 : 2)
        }
    }

    func testSystemFocusReadRejectsChangedFocusMismatchedOwnersAndCancellation() {
        for mode in ["changed", "owner", "cancel"] {
            let desktop = FamilyFocusAccessibility()
            let cancellation = OperationCancellation()
            desktop.state.withLock {
                $0.focused = 3000
                $0.focusedControl = true
                if mode == "owner" { $0.controlOwner = -42000 }
                $0.beforeRead = { [weak desktop] attribute in
                    guard attribute == kAXRoleAttribute as String else { return }
                    if mode == "changed" { desktop?.state.withLock { $0.focused = 1001 } }
                    if mode == "cancel" { cancellation.cancel() }
                }
            }
            let result = AXWindowReader(accessibility: desktop).systemFocusedWindowRead(messagingTimeout: 0.05,
                cancellation: cancellation)
            XCTAssertEqual(result.result, .unread(mode == "cancel" ? .cannotComplete : .invalidUIElement), mode)
            XCTAssertFalse(desktop.state.withLock { $0.attributes.contains(kAXWindowsAttribute as String) })
        }
    }

    private var embeddedApplication: AppTrackerWindowEligibility.Application {
        .init(bundleIdentifier: "test.Host.helper", appName: "Helper", activationPolicy: .accessory,
              executablePath: "/Applications/Host.app/Contents/MacOS/Frameworks/Helper.app/Contents/MacOS/Helper",
              bundleURL: URL(fileURLWithPath: "/Applications/Host.app/Contents/MacOS/Frameworks/Helper.app"))
    }

    func testSeedAndScanRequestOneOwnershipBatchAwayFromTheMainThread() async {
        for source in ["seed", "scan"] {
            let reader = AdmissionWindowReader()
            let process = OwnedApplicationProcess()
            let tracker = ownedTracker(reader: reader, process: process)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source, application: embeddedApplication)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            XCTAssertEqual(tracker.snapshot.windows.count, 1, source)
            XCTAssertEqual(process.batchLookups.withLock { $0 }, 1, source)
            XCTAssertEqual(process.lookups.withLock { $0 }, 1, source)
            XCTAssertFalse(process.usedMainThread.withLock { $0 }, source)
        }
    }

    func testBackgroundScanDiscoversARootWhenItsSameWindowNumberGainsParentEvidence() async {
        let reader = AdmissionWindowReader()
        reader.state.withLock {
            $0.subrole = kAXUnknownSubrole as String
            $0.isModal = false
            $0.isTopLevel = true
        }
        let pid: pid_t = 45321
        let app = FamilyRunningApplication(pid: pid, identifier: "test.scan", policy: .regular, path: "/Applications/Scan.app")
        let windowID: CGWindowID = 77
        let unknown = AppTrackerCGWindowSnapshot(allWindowIDs: [windowID], onScreenWindowIDs: [windowID],
            windowIDsByPID: [pid: [windowID]], alphaByWindowID: [windowID: 1])
        let knownRoot = AppTrackerCGWindowSnapshot(allWindowIDs: [windowID], onScreenWindowIDs: [windowID],
            windowIDsByPID: [pid: [windowID]], alphaByWindowID: [windowID: 1], parentWindowIDs: [windowID: 0])
        let capture = Mutex(unknown)
        let tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
            cgSnapshotProvider: { capture.withLock { $0 } }, onScreenWindowIDsProvider: { [windowID] },
            scanGateEnabled: true, uptimeProvider: { 1000 }, frontmostPIDProvider: { nil },
            makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "scan", app: app)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        tracker.runPeriodicReconcileForTesting()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)

        capture.withLock { $0 = knownRoot }
        tracker.runPeriodicReconcileForTesting()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(reader.state.withLock { $0.reads }, 3)
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Dashboard"])
    }

    func testBackgroundScanMemoizesAConclusiveRejectionWithUnchangedParentEvidence() async {
        let reader = AdmissionWindowReader(rejected: .utility)
        let pid: pid_t = 45321
        let app = FamilyRunningApplication(pid: pid, identifier: "test.scan", policy: .regular, path: "/Applications/Scan.app")
        let capture = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
            windowIDsByPID: [pid: [77]], alphaByWindowID: [77: 1], parentWindowIDs: [77: 0])
        let tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
            cgSnapshotProvider: { capture }, onScreenWindowIDsProvider: { [77] },
            scanGateEnabled: true, uptimeProvider: { 1000 }, frontmostPIDProvider: { nil },
            makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "scan", app: app)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        for _ in 0..<2 {
            tracker.runPeriodicReconcileForTesting()
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
        }
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
    }

    func testBackgroundScanCannotMemoizeNewRootEvidenceAgainstAnOlderEmptyAXRead() async {
        let reader = AdmissionWindowReader()
        reader.state.withLock { $0.windowID = nil }
        let pid: pid_t = 45321
        let app = FamilyRunningApplication(pid: pid, identifier: "test.scan", policy: .regular, path: "/Applications/Scan.app")
        let windowID: CGWindowID = 77
        let unknown = AppTrackerCGWindowSnapshot(allWindowIDs: [windowID], onScreenWindowIDs: [windowID],
            windowIDsByPID: [pid: [windowID]], alphaByWindowID: [windowID: 1])
        let knownRoot = AppTrackerCGWindowSnapshot(allWindowIDs: [windowID], onScreenWindowIDs: [windowID],
            windowIDsByPID: [pid: [windowID]], alphaByWindowID: [windowID: 1], parentWindowIDs: [windowID: 0])
        let capture = Mutex(unknown)
        let tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
            cgSnapshotProvider: { capture.withLock { $0 } }, onScreenWindowIDsProvider: { [windowID] },
            scanGateEnabled: true, uptimeProvider: { 1000 }, frontmostPIDProvider: { nil },
            makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
        let gate = LaunchInventoryReadGate()
        defer { gate.open(); tracker.stop() }
        tracker.runAdmissionForTesting(source: "scan", app: app)
        await drainInventory(tracker)
        reader.state.withLock { $0.returnGate = gate }
        tracker.runPeriodicReconcileForTesting()
        await waitForFocus { gate.isWaiting }
        XCTAssertTrue(gate.isWaiting)
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)

        reader.state.withLock {
            $0.returnGate = nil
            $0.windowID = windowID
            $0.subrole = kAXUnknownSubrole as String
            $0.isModal = false
            $0.isTopLevel = true
        }
        capture.withLock { $0 = knownRoot }
        tracker.runPeriodicReconcileForTesting()
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
        gate.open()
        await drainInventory(tracker)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)

        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)
        XCTAssertEqual(reader.state.withLock { $0.reads }, 3)
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Dashboard"])
    }

    private func ownedTracker(reader: any AppTrackerWindowReading, process: OwnedApplicationProcess,
                              pid: pid_t = NSRunningApplication.current.processIdentifier) -> AppTracker {
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
            windowIDsByPID: [pid: [77]], alphaByWindowID: [77: 1])
        return AppTracker(reader: reader, processProvider: process,
                          cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [77] }, frontmostPIDProvider: { -43000 },
                          makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
    }

    func testLateAdmissionCannotReplaceTheBindingOfAnAlreadyAdmittedHelper() async {
        let reader = LifecycleReader()
        let process = OwnedApplicationProcess()
        let tracker = ownedTracker(reader: reader, process: process)
        defer { reader.gates.forEach { $0.signal() }; tracker.stop() }
        process.parentGeneration.withLock { $0 = 9 }
        tracker.runAdmissionForTesting(source: "seed", application: embeddedApplication)
        await waitForRead(reader)
        process.parentGeneration.withLock { $0 = 10 }
        tracker.runAdmissionForTesting(source: "seed", application: embeddedApplication)
        await waitForRead(reader, count: 2)
        reader.gates[1].signal()
        await waitForFocus { tracker.snapshot.windows.count == 1 }
        XCTAssertEqual(tracker.snapshot.windows.values.first?.title, "Read 1")
        reader.gates[0].signal()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77])
        XCTAssertEqual(tracker.snapshot.windows.count, 1)
        XCTAssertEqual(tracker.snapshot.windows.values.first?.owningApplication?.generation,
                       ProcessGeneration(timeval(tv_sec: 10, tv_usec: 1)))
    }

    func testFrontmostHostRefreshIncludesItsOwnedHelper() async {
        let reader = AdmissionWindowReader()
        let process = OwnedApplicationProcess()
        let tracker = ownedTracker(reader: reader, process: process)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: embeddedApplication)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        tracker.setFrontmostPIDForTesting(-43000)
        reader.state.withLock { $0.focused = true }
        tracker.refreshFrontmostWindow()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .active)
        XCTAssertEqual(reader.state.withLock { $0.reads }, 2)
        XCTAssertEqual(process.lookups.withLock { $0 }, 1)
    }

    func testMainApplicationTerminationRetiresItsHelperInventory() async {
        let reader = AdmissionWindowReader()
        let process = OwnedApplicationProcess()
        let tracker = ownedTracker(reader: reader, process: process)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: embeddedApplication)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.count, 1)
        process.parentAlive.withLock { $0 = false }
        tracker.handleAppTerminated(pid: -43000)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty)
    }

    func testPeriodicReconcileDetachesHelpersFromDeadAndReplacedHostsAndReadmitsThem() async throws {
        for hostDied in [true, false] {
            let reader = AdmissionWindowReader()
            let process = OwnedApplicationProcess()
            let helper = FamilyRunningApplication.family[1]
            let tracker = ownedTracker(reader: reader, process: process, pid: helper.processIdentifier)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: "seed", app: helper, application: helper.eligibility)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let first = try XCTUnwrap(tracker.snapshot.windows.values.first)
            XCTAssertEqual(first.owningApplication?.generation, ProcessGeneration(timeval(tv_sec: 10, tv_usec: 1)))

            if hostDied {
                process.parentAlive.withLock { $0 = false }
            } else {
                process.parentGeneration.withLock { $0 = 11 }
            }
            tracker.runPeriodicReconcileForTesting()
            for task in tracker.pendingInventoryWorkForTesting { await task.value }

            if hostDied {
                XCTAssertNil(tracker.fixtureAppForTesting(pid: first.pid))
                XCTAssertTrue(tracker.snapshot.windows.isEmpty)
                process.parentGeneration.withLock { $0 = 11 }
                process.parentAlive.withLock { $0 = true }
                tracker.runPeriodicReconcileForTesting()
                for task in tracker.pendingInventoryWorkForTesting { await task.value }
            }
            let readmitted = try XCTUnwrap(tracker.snapshot.windows.values.first)
            XCTAssertEqual(readmitted.pid, first.pid)
            XCTAssertNotEqual(readmitted.groupID, first.groupID)
            XCTAssertEqual(readmitted.owningApplication?.generation,
                           ProcessGeneration(timeval(tv_sec: 11, tv_usec: 1)))
            XCTAssertFalse(process.usedMainThread.withLock { $0 })
        }
    }

    func testPeriodicReconcileRetainsHelperWhenAStillAliveHostGenerationIsUnread() async throws {
        let reader = AdmissionWindowReader()
        let process = OwnedApplicationProcess()
        let tracker = ownedTracker(reader: reader, process: process)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: embeddedApplication)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        let first = try XCTUnwrap(tracker.snapshot.windows.values.first)

        process.parentGeneration.withLock { $0 = nil }
        tracker.runPeriodicReconcileForTesting()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: first.pid)?.windowsByID[77]?.token, first.groupID)
        XCTAssertEqual(process.lookups.withLock { $0 }, 1)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [77])
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)

        process.parentGeneration.withLock { $0 = 10 }
        tracker.runPeriodicReconcileForTesting()
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.first?.groupID, first.groupID)
        XCTAssertEqual(tracker.snapshot.windows.values.first?.owningApplication, first.owningApplication)
        XCTAssertEqual(process.lookups.withLock { $0 }, 1)
    }

    func testVerifiedEmbeddedHelperIsAdmittedWithoutChangingItsWindowOwner() async {
        let pid = NSRunningApplication.current.processIdentifier
        for source in ["seed", "scan", "launchRetry"] {
            let reader = AdmissionWindowReader()
            let process = OwnedApplicationProcess()
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
                windowIDsByPID: [pid: [77]], alphaByWindowID: [77: 1])
            let tracker = AppTracker(reader: reader, processProvider: process,
                cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [77] })
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source, application: .init(
                bundleIdentifier: "test.Host.helper", appName: "Helper", activationPolicy: .accessory,
                executablePath: "/Applications/Host.app/Contents/MacOS/Frameworks/Helper.app/Contents/MacOS/Helper",
                bundleURL: URL(fileURLWithPath: "/Applications/Host.app/Contents/MacOS/Frameworks/Helper.app")))
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            XCTAssertEqual(StripItem.openWindows(from: tracker.snapshot).count, 1, source)
            XCTAssertEqual(tracker.snapshot.windows.values.first?.pid, pid, source)
            XCTAssertEqual(StripItem.openWindows(from: tracker.snapshot).first?.bundleIdentifier, "test.Host", source)
            XCTAssertEqual(tracker.snapshot.windows.values.first?.bundleIdentifier, "test.Host.helper", source)
            XCTAssertFalse(process.usedMainThread.withLock { $0 }, source)
            XCTAssertEqual(process.lookups.withLock { $0 }, 1, source)
        }
    }

    func testAdmissionDiscardsRowsWhenTheProcessChangesOnTheFinalIdentityRead() async {
        final class ReplacingProcess: AppTrackerProcessProviding, Sendable {
            let reader: AdmissionWindowReader
            let checks = Mutex(0)

            init(_ reader: AdmissionWindowReader) { self.reader = reader }
            func isAlive(pid: pid_t) -> Bool { true }
            func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
                let read = reader.state.withLock { $0.reads > 0 }
                let replacement = read && checks.withLock { count in
                    count += 1
                    return count > 1
                }
                return .init(pid: pid, startTimeSec: replacement ? 2 : 1, startTimeUsec: 0, bundleID: bundleID)
            }
        }

        for source in ["seed", "scan", "launchRetry"] {
            let reader = AdmissionWindowReader()
            let process = ReplacingProcess(reader)
            let pid = NSRunningApplication.current.processIdentifier
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
                windowIDsByPID: [pid: [77]], alphaByWindowID: [77: 1])
            let tracker = AppTracker(reader: reader, processProvider: process, cgSnapshotProvider: { cg },
                                     onScreenWindowIDsProvider: { [77] })
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            XCTAssertGreaterThanOrEqual(process.checks.withLock { $0 }, 2, source)
            XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty, source)
            XCTAssertTrue(tracker.snapshot.windows.isEmpty, source)
        }
    }

    func testAccessoryDashboardIsAdmittedBySeedScanAndLaunchRetry() async {
        for source in ["seed", "scan", "launchRetry"] {
            let reader = AdmissionWindowReader()
            let tracker = admissionTracker(reader: reader)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source, application: .init(
                bundleIdentifier: "eu.exelban.Stats", appName: "Stats", activationPolicy: .accessory,
                executablePath: "/Applications/Stats.app/Contents/MacOS/Stats",
                bundleURL: URL(fileURLWithPath: "/Applications/Stats.app")))
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let windows = StripItem.openWindows(from: tracker.snapshot)
            XCTAssertEqual(windows.map(\.title), ["Dashboard"], source)
            XCTAssertEqual(windows.map(\.bundleIdentifier), ["eu.exelban.Stats"], source)
            XCTAssertFalse(reader.state.withLock { $0.usedMainThread }, source)
        }
    }

    func testConfirmedEmptyTitleClearsAnAdmittedAccessoryWindow() async throws {
        let reader = AdmissionWindowReader()
        let tracker = admissionTracker(reader: reader)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: .init(
            bundleIdentifier: "eu.exelban.Stats", appName: "Stats", activationPolicy: .accessory,
            executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/Stats.app")))
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        let original = try XCTUnwrap(tracker.snapshot.windows.values.first)

        reader.state.withLock { $0.titleRead = .unread(.cannotComplete) }
        tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Dashboard"])

        reader.state.withLock { $0.titleRead = .empty }
        tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), [""])
        XCTAssertEqual(tracker.snapshot.windows.values.first?.groupID, original.groupID)
        XCTAssertEqual(tracker.snapshot.windows.values.first?.pid, original.pid)
    }

    func testUntitledAccessoryWindowRetainsIdentityAndAcceptsMinimizedAndFocusUpdates() async throws {
        let reader = AdmissionWindowReader()
        let tracker = admissionTracker(reader: reader)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: .init(
            bundleIdentifier: "eu.exelban.Stats", appName: "Stats", activationPolicy: .accessory,
            executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/Stats.app")))
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        let original = try XCTUnwrap(tracker.snapshot.windows.values.first)

        reader.state.withLock {
            $0.titleRead = .unread(.cannotComplete)
            $0.minimized = true
        }
        tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.first?.title, "Dashboard")
        XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .minimized)

        reader.state.withLock {
            $0.titleRead = .empty
            $0.minimized = true
            $0.additionalWindowID = 88
        }
        tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .minimized)
        XCTAssertEqual(tracker.snapshot.windows.values.first?.groupID, original.groupID)

        reader.state.withLock {
            $0.minimized = false
            $0.focused = true
        }
        tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        let restored = try XCTUnwrap(tracker.fixtureAppForTesting(pid: original.pid)?.windowsByID[77])
        XCTAssertEqual(restored.token, original.groupID)
        XCTAssertTrue(restored.isFocused)
        XCTAssertFalse(restored.isMinimized)
        XCTAssertEqual(restored.title, "")
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.cgWindowID), [77])
    }

    func testUnreadTitleRetainsFinderAndNonstandardWindowMetadataForTheSameElement() async throws {
        let fixtures: [(bundleID: String, subrole: String?)] = [
            (FinderWindowRules.bundleIdentifier, kAXStandardWindowSubrole as String),
            ("test.NonstandardWindow", nil)
        ]
        for fixture in fixtures {
            let reader = AdmissionWindowReader()
            reader.state.withLock { $0.subrole = fixture.subrole }
            let tracker = admissionTracker(reader: reader)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: "seed", application: .init(
                bundleIdentifier: fixture.bundleID, appName: "Files", activationPolicy: .regular,
                executablePath: nil))
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let original = try XCTUnwrap(tracker.snapshot.windows.values.first, fixture.bundleID)

            reader.state.withLock {
                $0.titleRead = .unread(.cannotComplete)
                $0.minimized = true
                $0.additionalWindowID = 88
                $0.additionalWindowTitleRead = .unread(.cannotComplete)
            }
            tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            XCTAssertEqual(tracker.snapshot.windows.values.first?.status, .minimized, fixture.bundleID)
            XCTAssertEqual(tracker.snapshot.windows.values.first?.title, "Dashboard", fixture.bundleID)
            XCTAssertEqual(tracker.snapshot.windows.values.map(\.cgWindowID), [77], fixture.bundleID)

            reader.state.withLock {
                $0.minimized = false
                $0.focused = true
            }
            tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let seat = try XCTUnwrap(tracker.fixtureAppForTesting(pid: original.pid)?.windowsByID[77])
            XCTAssertTrue(seat.isFocused, fixture.bundleID)
            XCTAssertFalse(seat.isMinimized, fixture.bundleID)
            XCTAssertEqual(seat.token, original.groupID, fixture.bundleID)

            reader.state.withLock {
                $0.elementPIDOffset = 1
                $0.minimized = true
            }
            tracker.scheduleEventReadForTesting(pid: original.pid, source: .titleChanged)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: original.pid)?.windowsByID[77]?.isMinimized,
                           false, fixture.bundleID)
        }
    }

    func testFilteredAXWindowCanLaterBeAdmittedWhileMinimizedAfterEachInitialRead() async throws {
        for source in ["seed", "scan", "launchRetry"] {
            let reader = AdmissionWindowReader()
            reader.state.withLock { $0.additionalWindowID = 88 }
            let tracker = admissionTracker(reader: reader)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source, application: .init(
                bundleIdentifier: "eu.exelban.Stats", appName: "Stats", activationPolicy: .accessory,
                executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/Stats.app")))
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
            let original = try XCTUnwrap(tracker.snapshot.windows.values.first)
            XCTAssertEqual(tracker.snapshot.windows.values.compactMap(\.cgWindowID), [77], source)

            reader.state.withLock { $0.additionalWindowIsTitled = true }
            tracker.scheduleEventReadForTesting(pid: original.pid, source: .windowCreated)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }

            XCTAssertEqual(Set(tracker.snapshot.windows.values.compactMap(\.cgWindowID)), [77, 88], source)
            XCTAssertEqual(tracker.snapshot.windows.values.first(where: { $0.cgWindowID == 88 })?.status,
                           .minimized, source)
        }
    }

    func testAccessoryWindowFiltersStillRejectUtilityAndInvisibleSurfaces() async {
        for source in ["seed", "scan", "launchRetry"] {
            for kind in AdmissionWindowReader.RejectedKind.allCases {
                let reader = AdmissionWindowReader(rejected: kind)
                let tracker = admissionTracker(reader: reader)
                defer { tracker.stop() }
                tracker.runAdmissionForTesting(source: source, application: .init(
                    bundleIdentifier: "test.menubar", appName: "MenuBar", activationPolicy: .accessory,
                    executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/MenuBar.app")))
                for task in tracker.pendingInventoryWorkForTesting { await task.value }
                XCTAssertTrue(StripItem.openWindows(from: tracker.snapshot).isEmpty, "\(source): \(kind)")
                XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty, "\(source): \(kind)")
            }
        }
    }

    func testCoreGraphicsOnlyCandidatesCannotAdmitAnApplication() async {
        let app = FamilyRunningApplication(pid: 40421, identifier: "test.CGOnly", policy: .regular,
                                           path: "/Applications/CGOnly.app")
        let ids = Set((100...159).map { CGWindowID($0) })
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids,
            windowIDsByPID: [app.processIdentifier: ids],
            alphaByWindowID: Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) }))

        for source in ["seed", "scan", "launchRetry"] {
            for readError in [nil, AXError.cannotComplete] {
                let reader = AdmissionWindowReader(rejected: .empty)
                reader.state.withLock { $0.readError = readError }
                let tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
                    cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { ids }, frontmostPIDProvider: { nil },
                    workspaceNotifications: NotificationCenter(), makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
                defer { tracker.stop() }

                tracker.runAdmissionForTesting(source: source, app: app, application: app.eligibility)
                for task in tracker.pendingInventoryWorkForTesting { await task.value }

                let context = "\(source), AX read error: \(String(describing: readError))"
                XCTAssertGreaterThan(reader.state.withLock { $0.reads }, 0, context)
                XCTAssertNil(tracker.fixtureAppForTesting(pid: app.processIdentifier), context)
                XCTAssertTrue(tracker.snapshot.windows.isEmpty, context)
            }
        }
    }

    func testAccessoryWindowCanReopenFromAnEventWithoutPeriodicAdmission() async {
        let reader = AdmissionWindowReader()
        let tracker = admissionTracker(reader: reader)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed", application: .init(
            bundleIdentifier: "eu.exelban.Stats", appName: "Stats", activationPolicy: .accessory,
            executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/Stats.app")))
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        let pid = NSRunningApplication.current.processIdentifier
        XCTAssertEqual(StripItem.openWindows(from: tracker.snapshot).count, 1)
        reader.state.withLock { $0.windowID = nil }
        tracker.destroyForTesting(pid: pid, cgWindowID: 77)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertTrue(StripItem.openWindows(from: tracker.snapshot).isEmpty)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pid))
        reader.state.withLock { $0.windowID = 78 }
        tracker.scheduleEventReadForTesting(pid: pid, source: .windowCreated)
        for task in tracker.pendingInventoryWorkForTesting { await task.value }
        XCTAssertEqual(StripItem.openWindows(from: tracker.snapshot).map(\.title), ["Dashboard"])
        XCTAssertEqual(tracker.snapshot.windows.values.compactMap(\.cgWindowID), [78])
    }

    func testProhibitedSelfAndEmbeddedHelpersCannotBeAdmitted() async {
        let applications: [AppTrackerWindowEligibility.Application] = [
            .init(bundleIdentifier: "test.background", appName: "Background", activationPolicy: .prohibited,
                  executablePath: nil),
            .init(bundleIdentifier: DockWindowEligibilityPolicy.selfBundleIdentifier, appName: "DeskMote",
                  activationPolicy: .accessory, executablePath: nil,
                  bundleURL: URL(fileURLWithPath: "/Applications/DeskMote.app")),
            .init(bundleIdentifier: "com.valvesoftware.steam.helper", appName: "Steam Helper",
                  activationPolicy: .accessory, executablePath: nil, bundleURL: URL(fileURLWithPath:
                    "/Application Support/Steam/Steam.AppBundle/Steam/Contents/Frameworks/Steam Helper.app")),
            .init(bundleIdentifier: "test.helper", appName: "Helper", activationPolicy: .accessory,
                  executablePath: nil, bundleURL: URL(fileURLWithPath: "/Applications/Host.app/Contents/Helpers/Helper.app")),
            .init(bundleIdentifier: "test.unbundled", appName: "Unbundled", activationPolicy: .accessory,
                  executablePath: nil)
        ]
        for source in ["seed", "scan", "launchRetry"] {
            for application in applications {
                let reader = AdmissionWindowReader()
                let tracker = admissionTracker(reader: reader)
                defer { tracker.stop() }
                tracker.runAdmissionForTesting(source: source, application: application)
                for task in tracker.pendingInventoryWorkForTesting { await task.value }
                XCTAssertTrue(StripItem.openWindows(from: tracker.snapshot).isEmpty, source)
                XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty, source)
            }
        }
    }

    private func admissionTracker(reader: AdmissionWindowReader) -> AppTracker {
        let pid = NSRunningApplication.current.processIdentifier
        return AppTracker(reader: reader, processProvider: LifecycleProcess(),
                          cgSnapshotProvider: {
                              let primary = Set(reader.state.withLock { $0.windowID.map { [$0] } ?? [] })
                              let additional = Set(reader.state.withLock { $0.additionalWindowID.map { [$0] } ?? [] })
                              let ids = primary.union(additional)
                              return .init(allWindowIDs: ids, onScreenWindowIDs: primary, windowIDsByPID: [pid: ids],
                                           alphaByWindowID: Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) }))
                          }, onScreenWindowIDsProvider: {
                              Set(reader.state.withLock { $0.windowID.map { [$0] } ?? [] })
                          })
    }

    private func tracker(reader: LifecycleReader, process: LifecycleProcess = LifecycleProcess()) -> AppTracker {
        let pid = NSRunningApplication.current.processIdentifier
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
            windowIDsByPID: [pid: [77]], alphaByWindowID: [77: 1])
        return AppTracker(reader: reader, processProvider: process,
                          cgSnapshotProvider: { cg }, onScreenWindowIDsProvider: { [77] })
    }

    private func waitForRead(_ reader: LifecycleReader, count: Int = 1) async {
        let deadline = ContinuousClock.now + .seconds(1)
        while reader.state.withLock({ $0.count }) < count, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertEqual(reader.state.withLock { $0.count }, count)
    }

    func testStopRejectsSeedScanAndRetryResultsAlreadyInFlight() async {
        for source in ["seed", "scan", "launchRetry"] {
            let reader = LifecycleReader()
            let tracker = tracker(reader: reader)
            tracker.runAdmissionForTesting(source: source)
            await waitForRead(reader)
            let pending = tracker.pendingInventoryWorkForTesting
            XCTAssertFalse(pending.isEmpty)
            tracker.stop()
            reader.gates[0].signal()
            for task in pending { await task.value }
            XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty, source)
            XCTAssertTrue(tracker.snapshot.windows.isEmpty, source)
            XCTAssertTrue(tracker.absenceProbeTimerPIDsForTesting.isEmpty)
        }
    }

    func testOldReadCannotOverwriteTheNextRun() async {
        for source in ["seed", "scan", "launchRetry"] {
            let reader = LifecycleReader()
            let tracker = tracker(reader: reader)
            defer { tracker.stop() }
            tracker.runAdmissionForTesting(source: source)
            await waitForRead(reader)
            let old = tracker.pendingInventoryWorkForTesting
            tracker.stop()
            tracker.runAdmissionForTesting(source: source)
            await waitForRead(reader, count: 2)
            let current = tracker.pendingInventoryWorkForTesting
            reader.gates[1].signal()
            for task in current { await task.value }
            XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Read 1"], source)
            reader.gates[0].signal()
            for task in old { await task.value }
            XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Read 1"], source)
        }
    }

    func testSeedLeavesMainActorAvailableWhileReading() async {
        let reader = LifecycleReader()
        let tracker = tracker(reader: reader)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed")
        await waitForRead(reader)
        XCTAssertFalse(reader.state.withLock { $0.usedMainThread })
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        let pending = tracker.pendingInventoryWorkForTesting
        reader.gates[0].signal()
        for task in pending { await task.value }
        XCTAssertEqual(tracker.snapshot.windows.values.map(\.title), ["Read 0"])
    }

    func testSeedRejectsAProcessReplacedDuringTheRead() async {
        let reader = LifecycleReader()
        let process = LifecycleProcess()
        let tracker = tracker(reader: reader, process: process)
        defer { tracker.stop() }
        tracker.runAdmissionForTesting(source: "seed")
        await waitForRead(reader)
        let pending = tracker.pendingInventoryWorkForTesting
        process.generation.withLock { $0 += 1 }
        reader.gates[0].signal()
        for task in pending { await task.value }
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertTrue(tracker.inventoryEntriesForTesting().isEmpty)
    }

    func testStopCancelsDelayedRetriesBeforeReading() async {
        let reader = LifecycleReader()
        let tracker = tracker(reader: reader)
        tracker.runAdmissionForTesting(source: "launchRetry", retryDelays: [60, 120])
        let pending = tracker.pendingInventoryWorkForTesting
        XCTAssertEqual(pending.count, 2)
        tracker.stop()
        for task in pending { await task.value }
        XCTAssertEqual(reader.state.withLock { $0.count }, 0)
    }

    func testEmptyAndUnreadLaunchRetriesDoNotCaptureTheWindowServerList() async {
        for readError in [nil, AXError.cannotComplete] {
            let reader = AdmissionWindowReader(rejected: .empty)
            reader.state.withLock { $0.readError = readError }
            let captures = Mutex(0)
            let tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
                cgSnapshotProvider: {
                    captures.withLock { $0 += 1 }
                    return .init(allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:])
                }, onScreenWindowIDsProvider: { [] })
            defer { tracker.stop() }

            tracker.runAdmissionForTesting(source: "launchRetry")
            for task in tracker.pendingInventoryWorkForTesting { await task.value }

            XCTAssertEqual(reader.state.withLock { $0.reads }, 1)
            XCTAssertTrue(tracker.snapshot.windows.isEmpty)
            XCTAssertEqual(captures.withLock { $0 }, 0)
        }
    }

    func testLaunchWindowCreatedPublishesTheExactButtonBeforeAXListsTheWindow() async throws {
        try await assertLaunchWindowCreatedPublishesButton(initiallyUnread: false)
    }

    func testWindowCreatedPublishesOmittedBackgroundWindowOfTrackedApplication() async throws {
        try await assertWindowCreatedPublishesBackgroundWindow(inventory: .omittedWindow)
    }

    func testBackgroundWindowStopsPollingAfterFourRetriesAndAcceptsCreationEvent() async throws {
        let pid: pid_t = 515124
        let numbers = Mutex<Set<CGWindowID>>([1001])
        let capture: @Sendable () -> AppTrackerCGWindowSnapshot = {
            let ids = numbers.withLock { $0 }
            return AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids,
                windowIDsByPID: [pid: ids], alphaByWindowID: [:],
                boundsByWindowID: Dictionary(uniqueKeysWithValues: ids.map {
                    ($0, CGRect(x: 120, y: 120, width: 900, height: 640))
                }), parentWindowIDs: Dictionary(uniqueKeysWithValues: ids.map { ($0, 0) }))
        }
        let fixture = LaunchInventoryFixture(initialWindows: [1001], editorPID: pid, cgSnapshotOverride: capture)

        func tick() async throws {
            let snapshot = CGWindowCapture.timedCapture(capture)
            fixture.tracker.acceptOnScreenInventory(snapshot, capturedAt: try XCTUnwrap(snapshot.capturedAt))
            await drainInventory(fixture.tracker)
        }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            await drainInventory(fixture.tracker)

            numbers.withLock { _ = $0.insert(1002) }
            let initialReads = fixture.inventoryReads
            let start = fixture.uptime
            let schedule: [(TimeInterval, Int)] = [
                (0, 1), (0.2, 1), (0.5, 2), (1.4, 2), (1.5, 3), (3.4, 3), (3.5, 4),
                (8.4, 4), (8.5, 5), (13.5, 5), (90, 5)
            ]
            for (elapsed, expected) in schedule {
                fixture.uptime = start + elapsed
                try await tick()
                XCTAssertEqual(fixture.inventoryReads - initialReads, expected, "After \(elapsed) seconds")
            }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])

            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001, 1002] }
            let receive = try XCTUnwrap(fixture.receive)
            receive(fixture.element(for: 1002), kAXWindowCreatedNotification as String)
            try await waitForLaunch { buttonIDs() == ["cgw-1001", "cgw-1002"] }

            let id = WindowID(rawValue: "cgw-1002")
            XCTAssertEqual(try XCTUnwrap(fixture.tracker.snapshot.windows[id]).status, .inactive)
            XCTAssertTrue(fixture.desktop.state.withLock { $0.processes.activationAttempts.isEmpty })
        }
    }

    func testWindowCreatedPublishesBackgroundWindowWhenInventoryIsUnreadable() async throws {
        try await assertWindowCreatedPublishesBackgroundWindow(inventory: .unreadable)
    }

    func testWindowCreatedPublishesBackgroundWindowDuringInventoryBackoff() async throws {
        try await assertWindowCreatedPublishesBackgroundWindow(inventory: .retryDeferred)
    }

    func testWindowCreatedRetiresPreviousOwnerOfReusedWindowIDWhenInventoryIsUnreadable() async throws {
        try await assertWindowCreatedPublishesBackgroundWindow(inventory: .reusedID)
    }

    private enum BackgroundWindowInventory {
        case omittedWindow, unreadable, retryDeferred, reusedID
    }

    private func assertWindowCreatedPublishesBackgroundWindow(inventory: BackgroundWindowInventory) async throws {
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], editorPID: 515124)
        let pid = fixture.app.processIdentifier
        let first = WindowID(rawValue: "cgw-1001")
        let second = WindowID(rawValue: "cgw-1002")
        fixture.desktop.state.withLock {
            $0.windows[1002]?.title = "Background video"
            $0.windows[1002]?.bounds = CGRect(x: 120, y: 120, width: 960, height: 663)
        }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch { fixture.session.attachments == 1 && buttonIDs() == [first.rawValue] }
            await drainInventory(fixture.tracker)
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[first])

            if inventory != .omittedWindow {
                fixture.desktop.state.withLock { _ = $0.readback.unreadInventories.insert(pid) }
            }
            if inventory == .retryDeferred {
                let reads = fixture.inventoryReads
                fixture.tracker.scheduleEventReadForTesting(pid: pid, source: .frontmostRefresh)
                await drainInventory(fixture.tracker)
                XCTAssertEqual(fixture.inventoryReads, reads + 1)
            }
            if inventory == .reusedID {
                fixture.tracker.installFixtureForTesting(inventoryApp(entries: [
                    inventorySeat(1002, token: "previous-owner", bounds: inventoryFrame)
                ]))
            }
            let readsBeforeCreation = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)
            if inventory == .retryDeferred {
                XCTAssertEqual(fixture.inventoryReads, readsBeforeCreation)
            }
            if inventory == .reusedID {
                XCTAssertEqual(fixture.tracker.fixtureAppForTesting(pid: inventoryPID)?.windowOrder, [])
            }
            let discovered = fixture.tracker.snapshot
            XCTAssertEqual(discovered.orderedWindowIDs, [first, second])
            let background = try XCTUnwrap(discovered.windows[second])
            try await waitForLaunch { buttonIDs() == [first.rawValue, second.rawValue] }
            XCTAssertEqual(background.actionTarget?.element, fixture.element(for: 1002))
            XCTAssertEqual(background.status, .inactive)
            XCTAssertTrue(fixture.desktop.state.withLock { $0.writes.isEmpty && $0.processes.activationAttempts.isEmpty })

            fixture.desktop.state.withLock { _ = $0.readback.unreadInventories.remove(pid) }
            fixture.uptime += 15
            fixture.tracker.scheduleEventReadForTesting(pid: pid, source: .frontmostRefresh)
            await drainInventory(fixture.tracker)
            XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [first, second])
            XCTAssertEqual(fixture.tracker.snapshot.windows[second]?.actionIdentity, background.actionIdentity)

            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001, 1002] }
            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)
            let listed = fixture.tracker.snapshot
            XCTAssertEqual(listed.orderedWindowIDs, [first, second])
            XCTAssertEqual(listed.windows[first]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(listed.windows[second]?.actionIdentity, background.actionIdentity)
        }
    }

    func testFinderWindowCreatedPublishesOmittedBackgroundWindow() async throws {
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true)
        fixture.desktop.state.withLock { $0.authorization.commandDenial = { _, _ in false } }
        let first = WindowID(rawValue: "cgw-1001")
        let second = WindowID(rawValue: "cgw-1002")
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch { fixture.session.attachments == 1 && buttonIDs() == [first.rawValue] }
            await drainInventory(fixture.tracker)
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[first])
            XCTAssertEqual(original.actionTarget?.element, fixture.element)

            let reads = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)
            let landed = fixture.tracker.snapshot
            try await waitForLaunch { buttonIDs() == landed.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), [first.rawValue, second.rawValue])
            XCTAssertEqual(landed.windows[first]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(landed.windows[first]?.actionTarget?.element, fixture.element)
            let madeFocusRequest = fixture.desktop.state.withLock { state in
                state.authorization.commandCalls.contains { call in
                    if case .focus = call { return true }
                    return false
                }
            }
            XCTAssertFalse(madeFocusRequest)
            XCTAssertTrue(fixture.desktop.state.withLock { $0.writes.isEmpty && $0.processes.activationAttempts.isEmpty })
            XCTAssertEqual(fixture.inventoryReads, reads + 1)
            guard let created = landed.windows[second] else { return }
            XCTAssertEqual(created.actionTarget?.element, fixture.element(for: 1002))
            XCTAssertEqual(created.status, .inactive)

            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [1001, 1002] }
            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)
            let listed = fixture.tracker.snapshot
            try await waitForLaunch { buttonIDs() == listed.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), [first.rawValue, second.rawValue])
            XCTAssertEqual(listed.windows[first]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(listed.windows[second]?.actionIdentity, created.actionIdentity)
            XCTAssertEqual(fixture.inventoryReads, reads + 2)
        }
    }

    func testFinderCreationPublishesReadyButtonBeforeRecoveringTheOtherButton() async throws {
        try await assertFinderCreationPublishesReadyButtonBeforeRecovery(afterFailureIn: .position)
    }

    func testFinderCreationPublishesReadyButtonBeforeRereadingTheRole() async throws {
        try await assertFinderCreationPublishesReadyButtonBeforeRecovery(afterFailureIn: .role)
    }

    func testFinderCreationPublishesReadyButtonBeforeRecoveringABatchedPosition() async throws {
        try await assertFinderCreationPublishesReadyButtonBeforeRecovery(afterFailureIn: .position, usesBatch: true)
    }

    func testFinderCreationPublishesReadyButtonBeforeRecoveringABatchedRole() async throws {
        try await assertFinderCreationPublishesReadyButtonBeforeRecovery(afterFailureIn: .role, usesBatch: true)
    }

    func testFinderCreationPublishesReadyButtonBeforeProbingRoleAfterAWholeBatchFailure() async throws {
        let roleProbe = LaunchInventoryReadGate()
        let batch = FinderCreationReads(field: .batch, attempts: [.init(error: .cannotComplete)])
        let role = FinderCreationReads(field: .role, attempts: [.init(gate: roleProbe)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: batch,
                                             additionalCreationReads: [role])
        let pid = fixture.app.processIdentifier
        var publications: [[String]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs.map(\.rawValue)) }
        defer { roleProbe.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001] }

            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { roleProbe.isWaiting }
            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue), ["cgw-1001"])

            roleProbe.open()
            await drainInventory(fixture.tracker)
            try await waitForLaunch { buttonIDs() == ["cgw-1001", "cgw-1002"] }
            XCTAssertEqual(publications.filter { $0.contains("cgw-1002") }, [["cgw-1001", "cgw-1002"]])
            XCTAssertEqual(batch.count, 2)
            XCTAssertEqual(role.count, 1)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
        }
    }

    func testFinderCreationDoesNotRereadAPersistentBatchedFailureAfterRecovery() async throws {
        let reads = FinderCreationReads(usesBatch: true, attempts: [.init(error: .cannotComplete), .init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             creationReads: reads)
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let inventoryReads = fixture.inventoryReads

            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
        }
    }

    private func assertFinderCreationPublishesReadyButtonBeforeRecovery(afterFailureIn field: FinderCreationReads.Field,
                                                                      usesBatch: Bool = false) async throws {
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(field: field, usesBatch: usesBatch,
                                       attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        let pid = fixture.app.processIdentifier
        var publications: [[String]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs.map(\.rawValue)) }
        defer { retry.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads > 0 }
            await drainInventory(fixture.tracker)
            XCTAssertTrue(buttonIDs().isEmpty)
            let inventoryReads = fixture.inventoryReads
            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001] }

            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch {
                retry.isWaiting || !fixture.tracker.hasPendingEventReadForTesting(pid: pid)
            }
            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            XCTAssertTrue(retry.isWaiting, "Finder did not start a targeted reread")
            XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue), ["cgw-1001"])

            retry.open()
            await drainInventory(fixture.tracker)
            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001", "cgw-1002"])
            XCTAssertEqual(publications.filter { $0.contains("cgw-1002") }, [["cgw-1001", "cgw-1002"]])
            XCTAssertEqual(fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1002")]?.actionTarget?.element,
                           fixture.element(for: 1002))
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
        }
    }

    func testFinderCreationRecoversTheFirstWindowAfterAnEmptyLaunchInventory() async throws {
        let reads = FinderCreationReads(windowID: 1001, attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(creationReads: reads)
        let pid = fixture.app.processIdentifier

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let observed = try XCTUnwrap(fixture.tracker.fixtureAppForTesting(pid: pid))
            fixture.tracker.installFixtureForTesting(AppEntry(pid: pid, bundleIdentifier: FinderWindowRules.bundleIdentifier,
                appName: "Finder", activationPolicy: observed.activationPolicy, executablePath: observed.executablePath,
                windowsByID: [:], windowOrder: [], isHidden: false, applicationOrigin: observed.applicationOrigin,
                processGeneration: observed.processGeneration))
            fixture.desktop.state.withLock { $0.windows[1001]?.title = "Applications" }
            XCTAssertTrue(buttonIDs().isEmpty)
            let inventoryReads = fixture.inventoryReads
            let captures = fixture.fullCaptures

            try await deliverStartupCreations([1001], fixture: fixture)
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
            XCTAssertEqual(fixture.fullCaptures, captures + 1)
        }
    }

    func testFinderCreationPublishesAQueuedReadyWindowBeforeRecovery() async throws {
        let first = LaunchInventoryReadGate()
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        defer { first.open(); retry.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            fixture.gateNextInventoryReads([first])
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { first.isWaiting }
            try await deliverStartupCreations([1001], fixture: fixture)
            first.open()
            try await waitForLaunch { retry.isWaiting }

            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            retry.open()
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == ["cgw-1001", "cgw-1002"] }
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
        }
    }

    func testFinderCreationPublishesALaterReadyWindowWhileRecoveryIsStillBlocked() async throws {
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        var publications: [[String]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs.map(\.rawValue)) }
        defer { retry.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { retry.isWaiting }
            try await deliverStartupCreations([1001], fixture: fixture)

            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue), ["cgw-1001"])

            retry.open()
            await drainInventory(fixture.tracker)
            try await waitForLaunch { buttonIDs() == ["cgw-1001", "cgw-1002"] }
            XCTAssertEqual(publications.filter { $0.contains("cgw-1002") }, [["cgw-1001", "cgw-1002"]])
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
        }
    }

    func testFinderCreationAppliesACompletedRecoveryAfterTheLaterReadyInventory() async throws {
        try await assertBufferedFinderCreation(expectedButtons: ["cgw-1001", "cgw-1002"])
    }

    func testFinderCreationDropsACompletedRecoveryWhenTheNewerCaptureOmitsTheWindow() async throws {
        try await assertBufferedFinderCreation(laterCGSnapshot: finderSnapshotWithoutRecoveryTarget(),
                                               expectedButtons: ["cgw-1001"])
    }

    func testFinderCreationKeepsTheFallbackForAFailedOrEarlierCapture() async throws {
        let earlier = CGWindowCapture.timedCapture { finderSnapshotWithoutRecoveryTarget() }
        for laterCGSnapshot in [AppTrackerCGWindowSnapshot.failed, earlier] {
            try await assertBufferedFinderCreation(laterCGSnapshot: laterCGSnapshot,
                                                   expectedButtons: ["cgw-1001", "cgw-1002"])
        }
    }

    func testFinderCreationKeepsTheFallbackWhenTheOriginalCaptureOmittedTheWindow() async throws {
        try await assertBufferedFinderCreation(originalCGIDs: [1001],
                                               laterCGSnapshot: finderSnapshotWithoutRecoveryTarget(),
                                               expectedButtons: ["cgw-1001", "cgw-1002"])
    }

    private func finderSnapshotWithoutRecoveryTarget() -> AppTrackerCGWindowSnapshot {
        .init(allWindowIDs: [1001], onScreenWindowIDs: [1001], windowIDsByPID: [-41000: [1001]],
              alphaByWindowID: [1001: 1], parentWindowIDs: [1001: 0])
    }

    private func assertBufferedFinderCreation(originalCGIDs: Set<CGWindowID> = [1001, 1002],
                                              laterCGSnapshot: AppTrackerCGWindowSnapshot? = nil,
                                              expectedButtons: [String], file: StaticString = #filePath,
                                              line: UInt = #line) async throws {
        let retry = LaunchInventoryReadGate()
        let ordinary = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let captureOverride = Mutex<AppTrackerCGWindowSnapshot?>(nil)
        let fixture = LaunchInventoryFixture(cgSamples: [originalCGIDs], isFinder: true, creationReads: reads,
                                             cgSnapshotOverride: { captureOverride.withLock { $0 } })
        var publications: [[String]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs.map(\.rawValue)) }
        defer { retry.open(); ordinary.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { retry.isWaiting }
            let recoveryWork = fixture.tracker.pendingInventoryWorkForTesting
            fixture.gateNextInventoryReads([ordinary])
            try await deliverStartupCreations([1001], fixture: fixture)
            try await waitForLaunch { ordinary.isWaiting }

            let captures = fixture.fullCaptures
            retry.open()
            for task in recoveryWork { await task.value }
            XCTAssertTrue(buttonIDs().isEmpty)
            XCTAssertTrue(fixture.tracker.snapshot.orderedWindowIDs.isEmpty)
            XCTAssertEqual(fixture.fullCaptures, captures + 1)

            if let laterCGSnapshot {
                captureOverride.withLock { $0 = laterCGSnapshot }
                fixture.desktop.state.withLock { _ = $0.readback.missingWindows.insert(1002) }
            }
            ordinary.open()
            await drainInventory(fixture.tracker)
            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), expectedButtons, file: file, line: line)
            XCTAssertTrue(publications.contains(["cgw-1001"]))
            XCTAssertEqual(publications.filter { $0.contains("cgw-1002") },
                           expectedButtons.contains("cgw-1002") ? [expectedButtons] : [], file: file, line: line)
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            XCTAssertEqual(fixture.fullCaptures, captures + 2)
        }
    }

    func testFinderCreationDropsQueuedRecoveryWhenNewerInventoryListsTheWindow() async throws {
        let first = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        let pid = fixture.app.processIdentifier
        defer { first.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            fixture.gateNextInventoryReads([first])
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { first.isWaiting }
            try await deliverStartupCreations([1001], fixture: fixture)
            fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001, 1002] }
            first.open()
            await drainInventory(fixture.tracker)

            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            try await waitForLaunch { Set(buttonIDs()) == ["cgw-1001", "cgw-1002"] }
        }
    }

    func testFinderCreationRecoversFromTheNextInventoryAfterAnEarlierRecoveryExhaustsItsBudget() async throws {
        let firstInventory = LaunchInventoryReadGate()
        let firstRecovery = LaunchInventoryReadGate()
        let uptime = Mutex<TimeInterval>(100)
        let budget = OperationReadBudget(maximumDuration: 10, cancellation: OperationCancellation(),
                                         uptime: { uptime.withLock { $0 } })
        let first = FinderCreationReads(windowID: 1001, attempts: [.init(error: .cannotComplete),
                                                                 .init(error: .cannotComplete, gate: firstRecovery)])
        let second = FinderCreationReads(windowID: 1002, attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: first,
                                             additionalCreationReads: [second], axReadBudget: budget)
        defer { firstInventory.open(); firstRecovery.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            fixture.gateNextInventoryReads([firstInventory])
            try await deliverStartupCreations([1001], fixture: fixture)
            try await waitForLaunch { firstInventory.isWaiting }
            try await deliverStartupCreations([1002], fixture: fixture)
            firstInventory.open()
            try await waitForLaunch { firstRecovery.isWaiting }
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            XCTAssertEqual(second.count, 1)

            uptime.withLock { $0 += 0.25 }
            firstRecovery.open()
            await drainInventory(fixture.tracker)

            XCTAssertEqual(first.count, 2)
            XCTAssertEqual(second.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1002"])
        }
    }

    func testFinderCreationDropsQueuedRecoveryWhenItsProcessRetires() async throws {
        try await assertFinderCreationDropsQueuedRecovery(retire: true)
    }

    func testFinderCreationDropsQueuedRecoveryWhenItsGenerationChanges() async throws {
        try await assertFinderCreationDropsQueuedRecovery(retire: false)
    }

    private func assertFinderCreationDropsQueuedRecovery(retire: Bool) async throws {
        let first = LaunchInventoryReadGate()
        let trailing = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        let pid = fixture.app.processIdentifier
        let unresolved = WindowID(rawValue: "cgw-1002")
        var published: Set<WindowID> = []
        let subscription = fixture.tracker.snapshots.sink { published.formUnion($0.orderedWindowIDs) }
        defer { first.open(); trailing.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startEmptyLaunchInventory(fixture)
            fixture.gateNextInventoryReads([first, trailing])
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { first.isWaiting }
            try await deliverStartupCreations([1001], fixture: fixture)
            first.open()
            try await waitForLaunch { trailing.isWaiting }
            XCTAssertEqual(reads.count, 1)

            fixture.process.generation.withLock { $0 += 1 }
            if retire {
                fixture.tracker.terminateForTesting(pid: pid)
                fixture.desktop.state.withLock { $0.readback.enumeratedWindows[pid] = [1001] }
                fixture.post(NSWorkspace.didLaunchApplicationNotification)
                try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            }
            trailing.open()
            await drainInventory(fixture.tracker)

            XCTAssertEqual(reads.count, 1)
            XCTAssertFalse(published.contains(unresolved))
            XCTAssertFalse(fixture.tracker.hasPendingEventReadForTesting(pid: pid))
            if !retire { XCTAssertTrue(buttonIDs().isEmpty) }
        }
    }

    func testFinderCreationDoesNotRetryAReadableHint() async throws {
        for listed in [true, false] {
            let reads = FinderCreationReads()
            let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                                 creationReads: reads)
            try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
                try await startFinderInventory(fixture)
                try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
                let inventoryReads = fixture.inventoryReads
                if listed {
                    fixture.desktop.state.withLock { $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [1001, 1002] }
                }

                try await deliverStartupCreations([1002], fixture: fixture)
                await drainInventory(fixture.tracker)

                try await waitForLaunch { buttonIDs() == ["cgw-1001", "cgw-1002"] }
                XCTAssertEqual(reads.count, 1, "listed: \(listed)")
                XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1, "listed: \(listed)")
            }
        }
    }

    func testFinderCreationRecoversWhenItsWindowIDCannotBeRead() async throws {
        try await assertFinderCreationAfterFirstRead(.windowID, error: .cannotComplete,
            expectedButtons: ["cgw-1001", "cgw-1002"], expectedReads: 2)
    }

    func testFinderCreationDoesNotRetryAnUnavailableWindowID() async throws {
        try await assertFinderCreationAfterFirstRead(.windowID, error: .noValue,
            expectedButtons: ["cgw-1001"], expectedReads: 1)
    }

    func testFinderCreationRecoversWhenItsTitleCannotBeRead() async throws {
        try await assertFinderCreationAfterFirstRead(.title, error: .cannotComplete,
            expectedButtons: ["cgw-1001", "cgw-1002"], expectedReads: 2)
    }

    private func assertFinderCreationAfterFirstRead(_ field: FinderCreationReads.Field, error: AXError,
        expectedButtons: [String], expectedReads: Int, file: StaticString = #filePath, line: UInt = #line) async throws {
        for listed in [true, false] {
            let reads = FinderCreationReads(field: field, attempts: [.init(error: error)])
            let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                                 creationReads: reads)
            try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
                try await startFinderInventory(fixture)
                let inventoryReads = fixture.inventoryReads
                if listed {
                    fixture.desktop.state.withLock { $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [1001, 1002] }
                }

                try await deliverStartupCreations([1002], fixture: fixture)
                await drainInventory(fixture.tracker)

                try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
                XCTAssertEqual(buttonIDs(), expectedButtons, "listed: \(listed)", file: file, line: line)
                XCTAssertEqual(reads.count, expectedReads, "listed: \(listed)", file: file, line: line)
                XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1, "listed: \(listed)", file: file, line: line)
            }
        }
    }

    func testFinderCreationDoesNotRetryPermanentAccessibilityErrors() async throws {
        for error in [AXError.invalidUIElement, .illegalArgument, .failure] {
            let reads = FinderCreationReads(attempts: [.init(error: error)])
            let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                                 creationReads: reads)
            try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
                try await startFinderInventory(fixture)
                let inventoryReads = fixture.inventoryReads

                try await deliverStartupCreations([1002], fixture: fixture)
                await drainInventory(fixture.tracker)

                try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
                XCTAssertEqual(buttonIDs(), ["cgw-1001"], "\(error)")
                XCTAssertEqual(reads.count, 1, "\(error)")
                XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1, "\(error)")
            }
        }
    }

    func testFinderCreationDoesNotRereadATemporarilyUnreadableChild() async throws {
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             cgParents: [1002: 1001], creationReads: reads)
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let inventoryReads = fixture.inventoryReads

            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])
            XCTAssertEqual(reads.count, 1)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
        }
    }

    func testFinderCreationRereadsOnlyOnceDuringDuplicateNotifications() async throws {
        let first = LaunchInventoryReadGate()
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete, gate: first),
                                                  .init(error: .cannotComplete, gate: retry)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             creationReads: reads)
        let pid = fixture.app.processIdentifier
        defer { first.open(); retry.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { first.isWaiting }
            try await deliverStartupCreations([1002, 1002], fixture: fixture)
            first.open()
            try await waitForLaunch { retry.isWaiting || !fixture.tracker.hasPendingEventReadForTesting(pid: pid) }
            XCTAssertTrue(retry.isWaiting, "Finder did not start a targeted reread")
            try await deliverStartupCreations([1002], fixture: fixture)
            retry.open()
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])
            XCTAssertEqual(reads.count, 2)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 1)
        }
    }

    func testFinderCreationRereadRejectsDuplicateCGWindowID() async throws {
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             creationReads: reads)
        let pid = fixture.app.processIdentifier
        defer { retry.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")])
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { retry.isWaiting || !fixture.tracker.hasPendingEventReadForTesting(pid: pid) }
            XCTAssertTrue(retry.isWaiting, "Finder did not start a targeted reread")
            fixture.desktop.state.withLock { $0.readback.nativeWindowIDOverrides[1002] = 1001 }
            retry.open()
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001"])
            XCTAssertEqual(fixture.tracker.snapshot.windows[original.id]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(reads.count, 2)
        }
    }

    func testFinderCreationRereadCannotPublishAfterProcessRetiresAndReusesItsPID() async throws {
        let retry = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             creationReads: reads)
        let pid = fixture.app.processIdentifier
        var published: Set<WindowID> = []
        let subscription = fixture.tracker.snapshots.sink { published.formUnion($0.orderedWindowIDs) }
        defer { retry.open(); subscription.cancel() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")])
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { retry.isWaiting || !fixture.tracker.hasPendingEventReadForTesting(pid: pid) }
            XCTAssertTrue(retry.isWaiting, "Finder did not start a targeted reread")

            fixture.tracker.terminateForTesting(pid: pid)
            fixture.process.generation.withLock { $0 += 1 }
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch {
                fixture.tracker.snapshot.windows[original.id]?.processGeneration != nil &&
                    fixture.tracker.snapshot.windows[original.id]?.processGeneration != original.processGeneration
            }
            retry.open()
            await drainInventory(fixture.tracker)

            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }
            XCTAssertFalse(published.contains(WindowID(rawValue: "cgw-1002")))
            XCTAssertEqual(reads.count, 2)
        }
    }

    func testStopDiscardsBufferedFinderRecoveryAndItsDeferredInventoryRead() async throws {
        let retry = LaunchInventoryReadGate()
        let inventory = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry)])
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], isFinder: true, creationReads: reads)
        let tracker = fixture.tracker
        let pid = fixture.app.processIdentifier
        var published: [WindowID] = []
        let subscription = tracker.snapshots.sink { published.append(contentsOf: $0.orderedWindowIDs) }
        defer { retry.open(); inventory.open(); subscription.cancel(); tracker.stop() }
        try await startEmptyLaunchInventory(fixture)
        try await deliverStartupCreations([1002], fixture: fixture)
        try await waitForLaunch { retry.isWaiting }
        let recovering = tracker.pendingInventoryWorkForTesting
        fixture.gateNextInventoryReads([inventory])
        try await deliverStartupCreations([1001], fixture: fixture)
        try await waitForLaunch { inventory.isWaiting }
        tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
        retry.open()
        for task in recovering { await task.value }
        XCTAssertEqual(reads.count, 2)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pid))

        let pending = tracker.pendingInventoryWorkForTesting
        let inventoryReads = fixture.inventoryReads
        tracker.stop()
        inventory.open()
        for task in pending { await task.value }

        XCTAssertTrue(published.isEmpty)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pid))
        XCTAssertEqual(fixture.inventoryReads, inventoryReads)
    }

    func testFinderCreationProcessesAFreshNotificationAfterRecoveryIsSuperseded() async throws {
        let retry = LaunchInventoryReadGate()
        let fresh = LaunchInventoryReadGate()
        let reads = FinderCreationReads(attempts: [.init(error: .cannotComplete), .init(gate: retry), .init(gate: fresh)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
                                             creationReads: reads)
        let pid = fixture.app.processIdentifier
        defer { retry.open(); fresh.open() }

        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            let inventoryReads = fixture.inventoryReads
            try await deliverStartupCreations([1002], fixture: fixture)
            try await waitForLaunch { retry.isWaiting }

            fixture.tracker.minimizeForTesting(pid: pid, cgWindowID: 1001)
            try await deliverStartupCreations([1002], fixture: fixture)
            retry.open()
            try await waitForLaunch { fresh.isWaiting || !fixture.tracker.hasPendingEventReadForTesting(pid: pid) }
            XCTAssertTrue(fresh.isWaiting, "The fresh notification did not start a read")
            XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue), ["cgw-1001"])

            fresh.open()
            await drainInventory(fixture.tracker)
            try await waitForLaunch { buttonIDs() == fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), ["cgw-1001", "cgw-1002"])
            XCTAssertEqual(reads.count, 3)
            XCTAssertEqual(fixture.inventoryReads, inventoryReads + 2)
        }
    }

    func testFinderCreationRetainsHintAcrossUnreadInventoryBackoff() async throws {
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true)
        let pid = fixture.app.processIdentifier
        let first = WindowID(rawValue: "cgw-1001")
        let second = WindowID(rawValue: "cgw-1002")
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            try await waitForLaunch { buttonIDs() == [first.rawValue] }
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[first])
            let reads = fixture.inventoryReads

            fixture.desktop.state.withLock { _ = $0.readback.unreadInventories.insert(pid) }
            try await deliverStartupCreations([1002], fixture: fixture)
            await drainInventory(fixture.tracker)
            let unread = fixture.tracker.snapshot
            try await waitForLaunch { buttonIDs() == unread.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), [first.rawValue])
            XCTAssertEqual(unread.windows[first]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(fixture.inventoryReads, reads + 1)

            fixture.desktop.state.withLock { _ = $0.readback.unreadInventories.remove(pid) }
            fixture.uptime += 0.49
            fixture.tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
            await drainInventory(fixture.tracker)
            XCTAssertEqual(fixture.inventoryReads, reads + 1)

            fixture.uptime += 0.02
            fixture.tracker.scheduleEventReadForTesting(pid: pid, source: .titleChanged)
            await drainInventory(fixture.tracker)
            let recovered = fixture.tracker.snapshot
            try await waitForLaunch { buttonIDs() == recovered.orderedWindowIDs.map(\.rawValue) }
            XCTAssertEqual(buttonIDs(), [first.rawValue, second.rawValue])
            XCTAssertEqual(recovered.windows[first]?.actionIdentity, original.actionIdentity)
            XCTAssertEqual(recovered.windows[second]?.actionTarget?.element, fixture.element(for: 1002))
            XCTAssertEqual(fixture.inventoryReads, reads + 2)
        }
    }

    func testFinderCreationRejectsInvalidForeignAndChildWindowElements() async throws {
        let reads = FinderCreationReads(windowID: 2001, attempts: [.init(error: .cannotComplete)])
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002, 2001]], isFinder: true,
            cgParents: [1002: 1001], creationReads: reads)
        let first = WindowID(rawValue: "cgw-1001")
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            try await startFinderInventory(fixture)
            try await waitForLaunch { buttonIDs() == [first.rawValue] }
            let original = try XCTUnwrap(fixture.tracker.snapshot.windows[first])
            let application = AXElementKey(e: fixture.desktop.application(fixture.app.processIdentifier))
            let invalid = AXElementKey(e: AXUIElementCreateApplication(-49000))
            let elements = [application, invalid, fixture.element(for: 2001), fixture.element(for: 1002)]

            for element in elements {
                let reads = fixture.inventoryReads
                try await deliverWindowCreations([element], fixture: fixture)
                await drainInventory(fixture.tracker)
                let landed = fixture.tracker.snapshot
                try await waitForLaunch { buttonIDs() == landed.orderedWindowIDs.map(\.rawValue) }
                XCTAssertEqual(buttonIDs(), [first.rawValue])
                XCTAssertEqual(landed.windows[first]?.actionIdentity, original.actionIdentity)
                XCTAssertEqual(fixture.inventoryReads, reads + 1)
            }
            XCTAssertEqual(reads.count, 0)
        }
    }

    func testFinderCreationReadCannotPublishAfterProcessRetires() async throws {
        let gate = LaunchInventoryReadGate()
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true)
        let pid = fixture.app.processIdentifier
        let second = WindowID(rawValue: "cgw-1002")
        defer { gate.open(); fixture.tracker.stop() }
        try await startFinderInventory(fixture)
        fixture.desktop.state.withLock { state in
            let beforeInventoryRead = state.readback.beforeInventoryRead
            state.readback.beforeInventoryRead = { pid in
                beforeInventoryRead?(pid)
                gate.wait()
            }
        }
        var published: Set<WindowID> = []
        let subscription = fixture.tracker.snapshots.sink { published.formUnion($0.orderedWindowIDs) }
        defer { subscription.cancel() }

        try await deliverStartupCreations([1002], fixture: fixture)
        try await waitForLaunch { gate.isWaiting && fixture.tracker.hasPendingEventReadForTesting(pid: pid) }
        let pending = fixture.tracker.pendingInventoryWorkForTesting
        fixture.tracker.terminateForTesting(pid: pid)
        gate.open()
        for task in pending { await task.value }
        await drainInventory(fixture.tracker)
        XCTAssertFalse(published.contains(second))
        XCTAssertTrue(fixture.tracker.snapshot.windows.isEmpty)
    }

    func testFinderCreationReadIncludesDueAbsenceProbeAndSettles() async throws {
        let prober = InventoryDormantProber()
        let fixture = LaunchInventoryFixture(initialWindows: [1001], cgSamples: [[1001, 1002]], isFinder: true,
            absentSeatProber: prober)
        let tracker = fixture.tracker
        let pid = fixture.app.processIdentifier
        defer { tracker.stop() }
        try await startFinderInventory(fixture)
        var app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pid))
        app.windowsByID[1001]?.absentProbe = AbsentSeatProbeState(nextProbeUptime: fixture.uptime)
        tracker.installFixtureForTesting(app)
        tracker.setSubscribedElementForTesting(pid: pid, cgWindowID: 1001, element: fixture.element.e, instanceID: 17)
        let reads = fixture.inventoryReads

        try await deliverStartupCreations([1002], fixture: fixture)
        await drainInventory(tracker)
        XCTAssertEqual(prober.calls.withLock { $0 }, 1)
        XCTAssertEqual(fixture.inventoryReads, reads + 1)
        XCTAssertEqual(tracker.snapshot.orderedWindowIDs.map(\.rawValue), ["cgw-1001", "cgw-1002"])
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pid))
    }

    private func startFinderInventory(_ fixture: LaunchInventoryFixture) async throws {
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            fixture.session.attachments == 1 && fixture.tracker.snapshot.orderedWindowIDs.map(\.rawValue) == ["cgw-1001"]
        }
        await drainInventory(fixture.tracker)
    }

    private func startEmptyLaunchInventory(_ fixture: LaunchInventoryFixture) async throws {
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads > 0 }
        await drainInventory(fixture.tracker)
    }

    func testLaunchWindowCreatedPublishesTheExactButtonAfterAnUnreadProbe() async throws {
        try await assertLaunchWindowCreatedPublishesButton(initiallyUnread: true)
    }

    func testActivationWindowCreatedPublishesTheExactButtonBeforeLaunchNotification() async throws {
        try await assertLaunchWindowCreatedPublishesButton(initiallyUnread: true,
            notification: NSWorkspace.didActivateApplicationNotification)
    }

    func testLaunchRetryConfirmsFocusAfterFirstSeatWasAlreadyAdmitted() async throws {
        let retry = LaunchRetryGate()
        let fixture = LaunchInventoryFixture(retry: retry, initialWindows: [1001], frontmost: true)
        defer { retry.open(); fixture.tracker.stop() }
        fixture.session.applicationResults.withLock { $0[kAXWindowCreatedNotification] = [.notificationUnsupported] }
        let id = WindowID(rawValue: "cgw-1001")
        let pid = fixture.app.processIdentifier

        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            retry.isWaiting && fixture.tracker.snapshot.windows[id] != nil &&
                !fixture.tracker.hasPendingEventReadForTesting(pid: pid)
        }
        let first = try XCTUnwrap(fixture.tracker.snapshot.windows[id])
        XCTAssertEqual(first.status, .inactive)
        XCTAssertEqual(first.actionTarget?.element, fixture.element)
        let inventoryReads = fixture.inventoryReads

        fixture.desktop.state.withLock { $0.focused = 1001 }
        retry.open()

        try await waitForLaunch { fixture.tracker.snapshot.windows[id]?.status == .active }
        XCTAssertEqual(fixture.tracker.snapshot.windows[id]?.actionIdentity, first.actionIdentity)
        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [id])
        XCTAssertEqual(fixture.inventoryReads, inventoryReads)
    }

    func testLaunchRetryConfirmsFocusWhenActivationAdmittedFirstSeatBeforeLaunchNotification() async throws {
        let retry = LaunchRetryGate()
        let fixture = LaunchInventoryFixture(retry: retry, initialWindows: [1001], frontmost: true)
        defer { retry.open(); fixture.tracker.stop() }
        fixture.session.applicationResults.withLock { $0[kAXWindowCreatedNotification] = [.notificationUnsupported] }
        let id = WindowID(rawValue: "cgw-1001")
        let pid = fixture.app.processIdentifier

        fixture.post(NSWorkspace.didActivateApplicationNotification)
        try await waitForLaunch {
            fixture.tracker.snapshot.windows[id]?.status == .inactive &&
                !fixture.tracker.hasPendingEventReadForTesting(pid: pid)
        }
        let first = try XCTUnwrap(fixture.tracker.snapshot.windows[id])
        XCTAssertEqual(first.actionTarget?.element, fixture.element)

        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { retry.isWaiting }
        fixture.desktop.state.withLock { $0.focused = 1001 }
        retry.open()

        try await waitForLaunch { fixture.tracker.snapshot.windows[id]?.status == .active }
        XCTAssertEqual(fixture.tracker.snapshot.windows[id]?.actionIdentity, first.actionIdentity)
        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [id])
    }

    func testExactLaunchFocusStopsRemainingStartupRetries() async throws {
        let retry = LaunchRetryGate()
        let fixture = LaunchInventoryFixture(retry: retry, initialWindows: [1001], frontmost: true)
        fixture.session.applicationResults.withLock { $0[kAXWindowCreatedNotification] = [.notificationUnsupported] }
        let desktop = fixture.desktop
        let pid = fixture.app.processIdentifier
        desktop.state.withLock { _ = $0.focus.unreadFocusedWindows.insert(pid) }
        defer { retry.open(); fixture.tracker.stop() }
        fixture.tracker.start()
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        let id = WindowID(rawValue: "cgw-1001")
        try await waitForLaunch {
            retry.isWaiting && fixture.tracker.snapshot.windows[id]?.status == .inactive
                && !fixture.tracker.hasPendingEventReadForTesting(pid: pid)
        }
        let previousReads = fixture.inventoryReads
        desktop.state.withLock {
            _ = $0.focus.unreadFocusedWindows.remove(pid)
            $0.focused = 1001
        }
        retry.open()
        try await waitForLaunch { fixture.tracker.snapshot.windows[id]?.status == .active }
        XCTAssertEqual(fixture.inventoryReads, previousReads)
        XCTAssertTrue(desktop.state.withLock { $0.writes.isEmpty })
    }

    private func assertLaunchWindowCreatedPublishesButton(initiallyUnread: Bool,
        notification: Notification.Name = NSWorkspace.didLaunchApplicationNotification) async throws {
        let fixture = LaunchInventoryFixture(unread: initiallyUnread)
        try await withDetachedLaunchTaskbar(fixture) { buttonIDs in
            fixture.post(notification)
            try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads > 0 }
            await drainInventory(fixture.tracker)
            XCTAssertTrue(fixture.tracker.snapshot.windows.isEmpty)
            XCTAssertTrue(buttonIDs().isEmpty)
            let capturesBeforeCreation = fixture.fullCaptures
            let receive = try XCTUnwrap(fixture.receive)
            XCTAssertTrue(fixture.session.applicationNotifications.withLock { $0.contains(kAXWindowCreatedNotification) })
            receive(fixture.element, kAXWindowCreatedNotification)
            try await waitForLaunch { buttonIDs() == ["cgw-1001"] }

            let record = try XCTUnwrap(fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")])
            XCTAssertEqual(record.actionTarget?.element, fixture.element)
            XCTAssertEqual(record.status, .inactive)
            XCTAssertEqual(capturesBeforeCreation, 0)
            XCTAssertEqual(fixture.fullCaptures, 1)
        }
    }

    private func withDetachedLaunchTaskbar(_ fixture: LaunchInventoryFixture,
        _ exercise: @MainActor (_ buttonIDs: () -> [String]) async throws -> Void) async throws {
        let runtime = AppRuntime(tracker: fixture.tracker, actionExecutor: PlatformActionExecutor(
            reader: AXWindowReader(accessibility: fixture.desktop), system: fixture.desktop.workspace, focusBackend: fixture.desktop.focus))
        let spaces = TaskbarSpaceStore(read: { requests in
            WindowSpaceSnapshot(layouts: ["left": .init(orderedSpaceIDs: [1], fullscreenSpaceIDs: [], currentSpaceID: 1)],
                memberships: Dictionary(uniqueKeysWithValues: requests.map { ($0.identity, [1]) }))
        }, notifications: NotificationCenter())
        let topology = DisplayTopologyStore(initialSnapshot: ScreenTopologySnapshot(
            physicalDisplayCount: 1, identifiedDisplayUUIDs: ["left"], attributionTable: fixture.table))
        let domain = "DeskMote.LaunchInventory.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 800, height: 32))
        let presenter = TaskbarPresenter(view: view, runtime: runtime, ordering: StripOrderStore(defaults: defaults),
            topology: topology, spaces: spaces, displayUUID: "left", backgroundMenu: { _, _ in },
            contextMenuVisibilityChanged: { _ in },
            icons: AppIconResolver(notifications: fixture.notifications, applicationURL: { _ in nil },
                imageForFile: { _ in NSImage(size: .zero) }, fallbackImage: { NSImage(size: .zero) }, stampAtPath: { _ in nil }),
            system: fixture.desktop.workspace)
        runtime.start()
        spaces.start(snapshots: runtime.$snapshot.eraseToAnyPublisher())
        defer {
            spaces.stop()
            runtime.stop()
            defaults.removePersistentDomain(forName: domain)
            withExtendedLifetime(presenter) {}
        }
        try await exercise {
            view.taskbarContent.groups.flatMap(\.windows).map(\.item.actionWindowID)
        }
    }

    func testLaunchRechecksAfterWindowCreatedSubscriptionCoversTheSetupGap() async throws {
        let fixture = LaunchInventoryFixture()
        fixture.session.blockedApplicationNotification.withLock { $0 = kAXWindowCreatedNotification }
        defer { fixture.session.gate.signal(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            fixture.session.applicationCalls.withLock { $0.contains(kAXWindowCreatedNotification) } &&
                fixture.inventoryReads == 1
        }
        await drainInventory(fixture.tracker)
        XCTAssertTrue(fixture.tracker.snapshot.windows.isEmpty)
        XCTAssertEqual(fixture.fullCaptures, 0)
        fixture.desktop.state.withLock { $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [1001] }
        XCTAssertEqual(fixture.session.attachments, 0)
        fixture.session.gate.signal()
        try await waitForLaunch { fixture.tracker.snapshot.orderedWindowIDs == [WindowID(rawValue: "cgw-1001")] }

        XCTAssertEqual(fixture.session.attachments, 1)
        XCTAssertEqual(fixture.inventoryReads, 2)
        XCTAssertEqual(fixture.fullCaptures, 1)
    }

    func testLaunchAttachmentRecheckSurvivesExactAdmissionOfAnotherWindow() async throws {
        let emptyReturn = LaunchInventoryReadGate()
        let fixture = LaunchInventoryFixture(cgSamples: [[1001, 1002]], firstEmptyReturn: emptyReturn)
        fixture.session.blockedApplicationNotification.withLock { $0 = kAXWindowCreatedNotification }
        defer { emptyReturn.open(); fixture.session.gate.signal(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            emptyReturn.isWaiting && fixture.session.applicationCalls.withLock { $0.contains(kAXWindowCreatedNotification) }
        }
        XCTAssertEqual(fixture.session.attachments, 0)
        XCTAssertEqual(fixture.fullCaptures, 0)
        fixture.desktop.state.withLock {
            $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [1001]
            $0.windows[1002]?.bounds = CGRect(x: 100, y: 100, width: 700, height: 500)
        }
        fixture.session.gate.signal()
        try await waitForLaunch { fixture.session.attachments == 1 }
        try await deliverStartupCreations([1002], fixture: fixture)
        var publications: [[WindowID]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs) }
        defer { subscription.cancel() }

        emptyReturn.open()
        await drainInventory(fixture.tracker)

        let preAttach = WindowID(rawValue: "cgw-1001")
        let exact = WindowID(rawValue: "cgw-1002")
        XCTAssertEqual(publications, [[], [exact], [exact, preAttach]])
        XCTAssertEqual(Set(StripItem.openWindows(from: fixture.tracker.snapshot).map(\.title)), ["editor-a", "editor-b"])
        XCTAssertEqual(fixture.tracker.snapshot.windows[preAttach]?.actionTarget?.element, fixture.element(for: 1001))
        XCTAssertEqual(fixture.tracker.snapshot.windows[exact]?.actionTarget?.element, fixture.element(for: 1002))
        XCTAssertEqual(fixture.inventoryReads, 2)
        XCTAssertEqual(fixture.uptime, 100)
    }

    func testLaunchAttachmentRecheckSurvivesExactAdmissionThroughInventoryBackoff() async throws {
        let fixture = LaunchInventoryFixture(unread: true, cgSamples: [[1001, 1002]])
        fixture.session.blockedApplicationNotification.withLock { $0 = kAXWindowCreatedNotification }
        defer { fixture.session.gate.signal(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            fixture.inventoryReads == 1 && fixture.session.applicationCalls.withLock { $0.contains(kAXWindowCreatedNotification) }
        }
        await drainInventory(fixture.tracker)
        fixture.desktop.state.withLock {
            let pid = fixture.app.processIdentifier
            $0.readback.unreadInventories.remove(pid)
            $0.readback.enumeratedWindows[pid] = [1001]
            $0.windows[1002]?.bounds = CGRect(x: 100, y: 100, width: 700, height: 500)
        }
        fixture.session.gate.signal()
        try await waitForLaunch { fixture.session.attachments == 1 }
        try await deliverStartupCreations([1002], fixture: fixture)
        await drainInventory(fixture.tracker)

        let preAttach = WindowID(rawValue: "cgw-1001")
        let exact = WindowID(rawValue: "cgw-1002")
        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [exact])
        XCTAssertEqual(fixture.inventoryReads, 1)
        fixture.uptime = 100.49
        fixture.tracker.runPeriodicBatchForTesting(cgSnapshot: .failed)
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.inventoryReads, 1)
        fixture.uptime = 100.5
        fixture.tracker.runPeriodicBatchForTesting(cgSnapshot: .failed)
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [exact, preAttach])
        XCTAssertEqual(fixture.inventoryReads, 2)
        XCTAssertFalse(fixture.tracker.hasPendingEventReadForTesting(pid: fixture.app.processIdentifier))
    }

    func testLaunchReusesTheObserverAlreadyStartedByActivation() async throws {
        let fixture = LaunchInventoryFixture()
        defer { fixture.tracker.stop() }
        fixture.post(NSWorkspace.didActivateApplicationNotification)
        try await waitForLaunch { fixture.session.attachments == 1 }
        await drainInventory(fixture.tracker)
        let readsBeforeLaunch = fixture.inventoryReads
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { fixture.inventoryReads == readsBeforeLaunch + 1 }
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.session.attachments, 1)

        let receive = try XCTUnwrap(fixture.receive)
        receive(fixture.element, kAXWindowCreatedNotification)
        try await waitForLaunch { !fixture.tracker.snapshot.windows.isEmpty }
        XCTAssertEqual(fixture.tracker.snapshot.windows.count, 1)
    }

    func testReusedPIDDoesNotReadACreationFromThePreviousLaunch() async throws {
        let fixture = LaunchInventoryFixture()
        defer { fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads > 0 }
        await drainInventory(fixture.tracker)
        let receive = try XCTUnwrap(fixture.receive)
        let reads = fixture.inventoryReads
        fixture.process.generation.withLock { $0 += 1 }
        receive(fixture.element, kAXWindowCreatedNotification)
        try await waitForLaunch { fixture.session.detachments == 1 }
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.inventoryReads, reads)
        XCTAssertTrue(fixture.tracker.snapshot.windows.isEmpty)
    }

    func testLaunchRescueRespectsFullInventoryBackoffAfterActivationUnread() async throws {
        let retry = LaunchRetryGate()
        let fixture = LaunchInventoryFixture(unread: true, retry: retry)
        defer { retry.open(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didActivateApplicationNotification)
        try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads == 1 }
        await drainInventory(fixture.tracker)
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { retry.isWaiting }
        retry.open()
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.inventoryReads, 1)

        let receive = try XCTUnwrap(fixture.receive)
        receive(fixture.element, kAXWindowCreatedNotification)
        try await waitForLaunch { fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")] != nil }
        let reads = fixture.inventoryReads
        for (early, due) in [(100.49, 100.5), (101.49, 101.5), (103.49, 103.5)] {
            fixture.uptime = early
            fixture.tracker.scheduleEventReadForTesting(pid: fixture.app.processIdentifier, source: .frontmostRefresh)
            await drainInventory(fixture.tracker)
            let unchanged = fixture.inventoryReads
            fixture.uptime = due
            fixture.tracker.scheduleEventReadForTesting(pid: fixture.app.processIdentifier, source: .frontmostRefresh)
            await drainInventory(fixture.tracker)
            XCTAssertEqual(fixture.inventoryReads, unchanged + 1)
        }
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(fixture.inventoryReads, 4)
        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [WindowID(rawValue: "cgw-1001")])
        fixture.uptime = 120
        fixture.tracker.scheduleEventReadForTesting(pid: fixture.app.processIdentifier, source: .frontmostRefresh)
        await drainInventory(fixture.tracker)
        XCTAssertEqual(fixture.inventoryReads, 4)
    }

    func testLaunchRescueDoesNotRetryRegistrationOnAReusedPIDWithAPendingRead() async throws {
        let retry = LaunchRetryGate()
        let inventoryGate = LaunchInventoryReadGate()
        let fixture = LaunchInventoryFixture(retry: retry, firstRead: inventoryGate)
        fixture.session.applicationResults.withLock { $0[kAXWindowCreatedNotification] = [.cannotComplete, .success] }
        defer { inventoryGate.open(); retry.open(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch {
            retry.isWaiting && inventoryGate.isWaiting && fixture.session.attachments == 1
        }
        let oldObserver = try XCTUnwrap(fixture.observers.first)
        for task in oldObserver.pendingWorkForTesting { await task.value }
        let createdCalls = fixture.session.applicationCalls.withLock { $0.filter { $0 == kAXWindowCreatedNotification }.count }
        XCTAssertEqual(createdCalls, 1)
        fixture.process.generation.withLock { $0 += 1 }
        fixture.uptime = 101
        retry.open()
        try await waitForLaunch { fixture.session.detachments == 1 }
        XCTAssertEqual(fixture.session.applicationCalls.withLock { $0.filter { $0 == kAXWindowCreatedNotification }.count }, 1)
        XCTAssertEqual(fixture.inventoryReads, 1)

        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { fixture.observers.count == 2 && fixture.session.attachments == 2 }
        XCTAssertFalse(fixture.observers[1] === oldObserver)
        XCTAssertEqual(fixture.session.applicationCalls.withLock { $0.filter { $0 == kAXWindowCreatedNotification }.count }, 2)
        inventoryGate.open()
        await drainInventory(fixture.tracker)
    }

    func testStartupCoalescingKeepsEarlierEligibleCreationWhenLaterCreationIsFiltered() async throws {
        let gate = LaunchInventoryReadGate()
        let fixture = LaunchInventoryFixture(firstRead: gate, cgSamples: [[1001, 1002]])
        fixture.desktop.state.withLock { $0.readback.subroles[1002] = kAXFloatingWindowSubrole }
        defer { gate.open(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { gate.isWaiting && fixture.session.attachments == 1 }
        try await deliverStartupCreations([1001, 1002], fixture: fixture)
        gate.open()
        await drainInventory(fixture.tracker)

        XCTAssertEqual(fixture.tracker.snapshot.orderedWindowIDs, [WindowID(rawValue: "cgw-1001")])
        XCTAssertEqual(fixture.tracker.snapshot.windows[WindowID(rawValue: "cgw-1001")]?.actionTarget?.element, fixture.element)
    }

    func testQueuedCreationAfterFirstFullAdmissionAddsWithoutRemovingUnobservedWindow() async throws {
        let gate = LaunchInventoryReadGate()
        let fixture = LaunchInventoryFixture(firstRead: gate, initialWindows: [1001],
            cgSamples: [[1001], [1002], [1001, 1002]])
        defer { gate.open(); fixture.tracker.stop() }
        fixture.post(NSWorkspace.didLaunchApplicationNotification)
        try await waitForLaunch { gate.isWaiting && fixture.session.attachments == 1 }
        fixture.desktop.state.withLock { $0.readback.enumeratedWindows[fixture.app.processIdentifier] = [] }
        try await deliverStartupCreations([1002], fixture: fixture)
        var publications: [[WindowID]] = []
        let subscription = fixture.tracker.snapshots.sink { publications.append($0.orderedWindowIDs) }
        defer { subscription.cancel() }
        gate.open()
        await drainInventory(fixture.tracker)

        let first = WindowID(rawValue: "cgw-1001")
        let second = WindowID(rawValue: "cgw-1002")
        XCTAssertEqual(publications, [[], [first], [first, second]])
        XCTAssertEqual(fixture.tracker.snapshot.windows[second]?.actionTarget?.element, fixture.element(for: 1002))
        XCTAssertEqual(fixture.inventoryReads, 2, "Only the initial and attachment inventory reads are performed")
    }

    func testCreatedUntitledCustomWindowUsesOnlyMatchingConfirmedFocus() async throws {
        for focusedWindow: CGWindowID in [1001, 2001] {
            let pid: pid_t = 515123
            let fixture = LaunchInventoryFixture(unread: true, cgSamples: [[2001]], browserPID: pid)
            let id = WindowID(rawValue: "cgw-2001")
            fixture.desktop.state.withLock {
                $0.windows[2001]?.title = ""
                $0.readback.subroles[2001] = kAXUnknownSubrole
                $0.readback.modalWindows[2001] = false
                _ = $0.readback.topLevelWindows.insert(2001)
                $0.focus.publishedFocusedWindows[pid] = focusedWindow
            }
            defer { fixture.tracker.stop() }
            fixture.post(NSWorkspace.didLaunchApplicationNotification)
            try await waitForLaunch { fixture.session.attachments == 1 && fixture.inventoryReads == 1 }
            await drainInventory(fixture.tracker)
            fixture.tracker.handleFocusedWindowChanged(pid: pid)
            await drainInventory(fixture.tracker)
            try await deliverStartupCreations([2001], fixture: fixture)
            await drainInventory(fixture.tracker)

            if focusedWindow == 2001 {
                XCTAssertEqual(fixture.tracker.snapshot.windows[id]?.actionTarget?.element, fixture.element(for: 2001))
            } else {
                XCTAssertTrue(fixture.tracker.snapshot.windows.isEmpty)
            }
            XCTAssertEqual(fixture.inventoryReads, 1)
        }
    }

    private func deliverStartupCreations(_ ids: [CGWindowID], fixture: LaunchInventoryFixture) async throws {
        try await deliverWindowCreations(ids.map { fixture.element(for: $0) }, fixture: fixture)
    }

    private func deliverWindowCreations(_ elements: [AXElementKey], fixture: LaunchInventoryFixture) async throws {
        let observer = try XCTUnwrap(fixture.observers.first)
        let receive = try XCTUnwrap(fixture.receive)
        let handle = try XCTUnwrap(observer.onWindowCreated)
        var delivered: [AXElementKey] = []
        observer.onWindowCreated = { pid, element in
            handle(pid, element)
            XCTAssertEqual(pid, fixture.app.processIdentifier)
            delivered.append(element)
        }
        defer { observer.onWindowCreated = handle }
        for (index, element) in elements.enumerated() {
            receive(element, kAXWindowCreatedNotification)
            try await waitForLaunch { delivered.count == index + 1 }
        }
        XCTAssertEqual(delivered, elements)
    }

    private func waitForLaunch(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !predicate(), ContinuousClock.now < deadline { await Task.yield() }
        _ = try XCTUnwrap(predicate() ? true : nil, "The launch event did not complete", file: file, line: line)
    }
}

@MainActor
private final class LaunchInventoryFixture {
    private final class Signals: Sendable {
        let inventoryReads = Mutex(0)
        let fullCaptures = Mutex(0)
        let callback = Mutex<(@Sendable (AXElementKey, String) -> Void)?>(nil)
        let uptime = Mutex<TimeInterval>(100)
    }

    private final class Observers {
        var values: [AppWindowObserver] = []
    }

    let app: FamilyRunningApplication
    let desktop: BehaviorDesktop
    let process = LifecycleProcess()
    let session = ObservationFixture()
    let notifications = NotificationCenter()
    private let signals = Signals()
    private let observationState = Observers()
    let table = WindowDisplayAttribution.Table(displays: [
        .init(uuid: "left", cgFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
    ], primaryUUID: "left")
    let tracker: AppTracker
    var element: AXElementKey { element(for: 1001) }
    func element(for id: CGWindowID) -> AXElementKey {
        guard let element = desktop.elements[id] else {
            XCTFail("Missing accessibility fixture for window \(id)")
            return AXElementKey(e: AXUIElementCreateApplication(-1))
        }
        return AXElementKey(e: element)
    }
    var inventoryReads: Int { signals.inventoryReads.withLock { $0 } }
    var fullCaptures: Int { signals.fullCaptures.withLock { $0 } }
    var receive: (@Sendable (AXElementKey, String) -> Void)? { signals.callback.withLock { $0 } }
    var observers: [AppWindowObserver] { observationState.values }
    var uptime: TimeInterval {
        get { signals.uptime.withLock { $0 } }
        set { signals.uptime.withLock { $0 = newValue } }
    }

    init(unread: Bool = false, retry: LaunchRetryGate? = nil, firstRead: LaunchInventoryReadGate? = nil,
         initialWindows: [CGWindowID] = [], cgSamples: [Set<CGWindowID>] = [[1001]], browserPID: pid_t? = nil,
         editorPID: pid_t = -41000,
         firstEmptyReturn: LaunchInventoryReadGate? = nil, frontmost: Bool = false, isFinder: Bool = false,
         cgParents: [CGWindowID: CGWindowID] = [:], absentSeatProber: any AbsentSeatProbing = LiveAbsentSeatProber(),
         creationReads: FinderCreationReads? = nil, additionalCreationReads: [FinderCreationReads] = [],
         axReadBudget: OperationReadBudget? = nil,
         cgSnapshotOverride: (@Sendable () -> AppTrackerCGWindowSnapshot?)? = nil) {
        let bundleID = isFinder ? FinderWindowRules.bundleIdentifier : "test.Editor"
        app = FamilyRunningApplication(pid: browserPID ?? editorPID, identifier: bundleID, policy: .regular,
            path: isFinder ? "/System/Library/CoreServices/Finder.app" : "/Applications/Editor.app")
        desktop = BehaviorDesktop(browserPID: browserPID ?? -42000, editorBundleIdentifier: bundleID, editorPID: editorPID)
        let pid = app.processIdentifier
        let signals = signals
        let secondFrame = CGRect(x: 120, y: 120, width: 900, height: 640)
        desktop.state.withLock {
            $0.focused = nil
            $0.readback.enumeratedWindows[pid] = initialWindows
            if isFinder {
                $0.windows[1001]?.title = "Applications"
                $0.windows[1002]?.title = "Documents"
                $0.windows[1002]?.bounds = secondFrame
            }
            if unread { $0.readback.unreadInventories.insert(pid) }
            $0.readback.beforeInventoryRead = { _ in
                let first = signals.inventoryReads.withLock { count in
                    count += 1
                    return count == 1
                }
                if first { firstRead?.wait() }
            }
        }
        let session = session
        let table = table
        let desktop = desktop
        let observationState = observationState
        let targetReads = (creationReads.map { [$0] } ?? []) + additionalCreationReads
        let accessibility: any AccessibilityOperations = targetReads.isEmpty ? desktop
            : FinderCreationAccessibility(desktop: desktop, reads: targetReads)
        let nativeReader = AXWindowReader(accessibility: accessibility)
        let reader = axReadBudget.map { nativeReader.withOperationBudget($0) } ?? nativeReader
        let inventoryReader: any AppTrackerWindowReading
        if let firstEmptyReturn {
            inventoryReader = LaunchInventoryReturnGate(reader: reader, firstEmptyReturn: firstEmptyReturn)
        } else {
            inventoryReader = reader
        }
        tracker = AppTracker(reader: inventoryReader, processProvider: process,
            cgSnapshotProvider: {
                let capture = signals.fullCaptures.withLock { count in
                    defer { count += 1 }
                    return count
                }
                if let snapshot = cgSnapshotOverride?() { return snapshot }
                let ids = cgSamples[min(capture, cgSamples.count - 1)]
                let idsByPID = isFinder && ids.contains(2001) ? [pid: ids.subtracting([2001]), -42000: [2001]] : [pid: ids]
                return .init(allWindowIDs: ids, onScreenWindowIDs: ids, windowIDsByPID: idsByPID,
                    alphaByWindowID: Dictionary(uniqueKeysWithValues: ids.map { ($0, 1) }),
                    boundsByWindowID: Dictionary(uniqueKeysWithValues: ids.map { id in
                        (id, isFinder && id == 1002 ? secondFrame : CGRect(x: 0, y: 30, width: 1920, height: 1050))
                    }),
                    parentWindowIDs: Dictionary(uniqueKeysWithValues: ids.map { ($0, cgParents[$0, default: 0]) }))
            }, onScreenWindowIDsProvider: { cgSamples.last ?? [] }, cgSnapshotReuseEnabled: false,
            absentSeatProber: absentSeatProber,
            uptimeProvider: { signals.uptime.withLock { $0 } },
            frontmostPIDProvider: { frontmost ? pid : nil },
            displayTableProvider: { table }, workspaceNotifications: notifications,
            makeWindowObserver: { pid in
                let observer = AppWindowObserver(pid: pid, clock: { signals.uptime.withLock { $0 } }, makeSession: { _, receive in
                    signals.callback.withLock { $0 = receive }
                    return session
                })
                observationState.values.append(observer)
                return observer
            }, launchRetryDelays: retry == nil ? [] : [0.2], waitForLaunchRetry: { _ in await retry?.wait() })
        tracker.subscribeWorkspaceNotifications()
    }

    func post(_ notification: Notification.Name) {
        notifications.post(name: notification, object: nil, userInfo: [NSWorkspace.applicationUserInfoKey: app])
    }

    func gateNextInventoryReads(_ gates: [LaunchInventoryReadGate]) {
        let index = Mutex(0)
        desktop.state.withLock { state in
            let read = state.readback.beforeInventoryRead
            state.readback.beforeInventoryRead = { pid in
                read?(pid)
                let next = index.withLock { value in
                    defer { value += 1 }
                    return value
                }
                if gates.indices.contains(next) { gates[next].wait() }
            }
        }
    }
}

private final class FinderCreationReads: Sendable {
    enum Field { case batch, position, role, title, windowID }

    struct Attempt: Sendable {
        var error: AXError? = nil
        var gate: LaunchInventoryReadGate? = nil
    }

    private let windowID: CGWindowID
    private let field: Field
    private let attempts: [Attempt]
    private let calls = Mutex(0)
    let usesBatch: Bool
    var count: Int { calls.withLock { $0 } }

    init(windowID: CGWindowID = 1002, field: Field = .position, usesBatch: Bool = false, attempts: [Attempt] = []) {
        self.windowID = windowID
        self.field = field
        self.usesBatch = usesBatch
        self.attempts = attempts
    }

    func error(for windowID: CGWindowID?, field: Field) -> AXError? {
        guard windowID == self.windowID, field == self.field else { return nil }
        let index = calls.withLock { count in
            defer { count += 1 }
            return count
        }
        guard attempts.indices.contains(index) else { return nil }
        let attempt = attempts[index]
        attempt.gate?.wait()
        return attempt.error
    }
}

private struct FinderCreationAccessibility: AccessibilityOperations {
    let desktop: BehaviorDesktop
    let reads: [FinderCreationReads]

    func application(_ pid: pid_t) -> AXUIElement { desktop.application(pid) }
    func pid(_ element: AXUIElement) -> pid_t? { desktop.pid(element) }
    func windowID(_ element: AXUIElement) -> CGWindowID? { windowIDResult(element).1 }
    func windowIDResult(_ element: AXUIElement) -> (AXError, CGWindowID?) {
        if let error = error(for: desktop.number(element), field: .windowID) { return (error, nil) }
        return desktop.windowIDResult(element)
    }
    func setTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError { desktop.setTimeout(element, timeout) }
    func isSettable(_ element: AXUIElement, _ attribute: CFString) -> (AXError, Bool) { desktop.isSettable(element, attribute) }
    func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError { desktop.set(element, attribute, value) }
    func perform(_ element: AXUIElement, _ action: CFString) -> AXError { desktop.perform(element, action) }

    func copyAttributes(_ element: AXUIElement, _ attributes: [String]) -> (AXError, [CFTypeRef]?) {
        if let status = error(for: desktop.number(element), field: .batch) { return (status, nil) }
        guard reads.contains(where: \.usesBatch) else { return desktop.copyAttributes(element, attributes) }
        return (.success, attributes.map { name in
            let (status, value) = copy(element, name as CFString)
            if status == .success { return value ?? kCFNull }
            var error = status
            return checkedAXValue(unsafe AXValueCreate(.axError, &error))
        })
    }

    func copy(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        let field: FinderCreationReads.Field?
        switch attribute as String {
        case kAXPositionAttribute: field = .position
        case kAXRoleAttribute: field = .role
        case kAXTitleAttribute: field = .title
        default: field = nil
        }
        if let field, let error = error(for: desktop.number(element), field: field) { return (error, nil) }
        return desktop.copy(element, attribute)
    }

    private func error(for windowID: CGWindowID?, field: FinderCreationReads.Field) -> AXError? {
        for read in reads {
            if let error = read.error(for: windowID, field: field) { return error }
        }
        return nil
    }
}

private final class LaunchInventoryReturnGate: AppTrackerWindowReading, Sendable {
    let reader: AXWindowReader
    let firstEmptyReturn: LaunchInventoryReadGate
    private let seenFirstEmpty = Mutex(false)

    init(reader: AXWindowReader, firstEmptyReturn: LaunchInventoryReadGate) {
        self.reader = reader
        self.firstEmptyReturn = firstEmptyReturn
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { reader.windows(forPID: pid) }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { reader.windowReadResult(forPID: pid) }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        inventoryWindows(forPID: pid, messagingTimeout: messagingTimeout, cancellation: OperationCancellation())
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval,
                          cancellation: OperationCancellation) -> AXWindowReadResult {
        let result = reader.inventoryWindows(forPID: pid, messagingTimeout: messagingTimeout, cancellation: cancellation)
        if case .success(let windows) = result, windows.isEmpty {
            let shouldHold = seenFirstEmpty.withLock { seen in
                defer { seen = true }
                return !seen
            }
            if shouldHold { firstEmptyReturn.wait() }
        }
        return result
    }

    func createdWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                        cancellation: OperationCancellation) -> [AXWindowSnapshot] {
        reader.createdWindows(forPID: pid, elements: elements, messagingTimeout: messagingTimeout, cancellation: cancellation)
    }
}

private final class LaunchInventoryReadGate: Sendable {
    private let waiting = Mutex(false)
    private let gate = DispatchSemaphore(value: 0)
    var isWaiting: Bool { waiting.withLock { $0 } }

    func wait() {
        waiting.withLock { $0 = true }
        _ = gate.wait(timeout: .now() + 4)
    }

    func open() { gate.signal() }
}

private final class LaunchRetryGate: Sendable {
    private struct State {
        var continuation: CheckedContinuation<Void, Never>?
        var opened = false
    }
    private let state = Mutex(State())
    var isWaiting: Bool { state.withLock { $0.continuation != nil } }

    func wait() async {
        await withCheckedContinuation { continuation in
            let alreadyOpened = state.withLock {
                guard !$0.opened else { return true }
                $0.continuation = continuation
                return false
            }
            if alreadyOpened { continuation.resume() }
        }
    }

    func open() {
        let continuation = state.withLock {
            $0.opened = true
            defer { $0.continuation = nil }
            return $0.continuation
        }
        continuation?.resume()
    }
}

private final class AdmissionWindowReader: AppTrackerWindowReading, Sendable {
    enum RejectedKind: CaseIterable {
        case empty, untitled, tiny, utility
    }
    struct State {
        var usedMainThread = false
        var windowID: CGWindowID? = 77
        var readError: AXError?
        var titleRead: AXWindowTitleRead = .value("Dashboard")
        var additionalWindowID: CGWindowID?
        var additionalWindowIsTitled = false
        var additionalWindowTitleRead: AXWindowTitleRead?
        var subrole: String? = kAXStandardWindowSubrole as String
        var isModal: Bool?
        var isTopLevel: Bool?
        var returnGate: LaunchInventoryReadGate?
        var elementPIDOffset: pid_t = 0
        var focused = false
        var minimized = false
        var reads = 0
    }
    let state = Mutex(State())
    let rejected: RejectedKind?

    init(rejected: RejectedKind? = nil) { self.rejected = rejected }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { read(pid).windowsOrEmpty }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { read(pid) }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult { read(pid) }
    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        state.withLock {
            guard !cancellation.isCancelled else { return .init(result: .unread(.cannotComplete)) }
            guard $0.focused, let id = $0.windowID else { return .init(result: .none) }
            let pid = NSRunningApplication.current.processIdentifier
            return .init(result: .window(pid: pid, windowID: id),
                         windowElement: AXElementKey(e: AXUIElementCreateApplication(pid + $0.elementPIDOffset)))
        }
    }

    private func read(_ pid: pid_t) -> AXWindowReadResult {
        let values = state.withLock {
            $0.usedMainThread = $0.usedMainThread || Thread.isMainThread
            $0.reads += 1
            return $0
        }
        values.returnGate?.wait()
        if let error = values.readError { return .unread(error) }
        guard rejected != .empty, let windowID = values.windowID else { return .success([]) }
        var windows = [AXWindowSnapshot(pid: pid, cgWindowID: windowID,
            titleRead: rejected == .untitled ? .empty : values.titleRead,
            bounds: rejected == .tiny ? CGRect(x: 0, y: 0, width: 10, height: 10)
                : CGRect(x: 40, y: 40, width: 850, height: 780),
            role: kAXWindowRole as String,
            subrole: rejected == .utility ? kAXFloatingWindowSubrole as String : values.subrole,
            isMinimized: values.minimized, isFocusedWindow: values.focused,
            element: AXUIElementCreateApplication(pid + values.elementPIDOffset),
            isMinimizedRead: values.minimized, focusReadUptime: ProcessInfo.processInfo.systemUptime,
            isModal: values.isModal, isTopLevel: values.isTopLevel)]
        if let additional = values.additionalWindowID {
            windows.append(AXWindowSnapshot(pid: pid, cgWindowID: additional,
                titleRead: values.additionalWindowTitleRead ?? (values.additionalWindowIsTitled ? .value("Second Window") : .empty),
                bounds: CGRect(x: 100, y: 60, width: 850, height: 780), role: kAXWindowRole as String,
                subrole: values.subrole, isMinimized: values.additionalWindowIsTitled,
                isFocusedWindow: false, element: AXUIElementCreateApplication(pid)))
        }
        return .success(windows)
    }
}

extension AppTracker {
    func terminateForTesting(pid: pid_t) { handleAppTerminated(pid: pid) }
}

@MainActor
private final class ControlledInventoryLifecycle: WindowInventoryTracking {
    let tracker: AppTracker
    var snapshots: AnyPublisher<DockSnapshot, Never> { tracker.snapshots }
    init(_ tracker: AppTracker) { self.tracker = tracker }
    func start() {}
    func stop() { tracker.stop() }
}

private final class FocusInventoryGate: Sendable {
    struct State {
        var inventoryReads = 0
        var entered = Set<Int>()
    }
    let state = Mutex(State())
    let gates = (0..<2).map { _ in DispatchSemaphore(value: 0) }
    func read(_ attribute: String) {
        if attribute == kAXWindowsAttribute as String { state.withLock { $0.inventoryReads += 1 } }
        guard attribute == kAXTitleAttribute as String else { return }
        let index = state.withLock { value -> Int? in
            let index = value.inventoryReads - 1
            guard gates.indices.contains(index), value.entered.insert(index).inserted else { return nil }
            return index
        }
        if let index { _ = gates[index].wait(timeout: .now() + 3) }
    }
}

private final class FocusLifecycleReader: AppTrackerWindowReading, Sendable {
    struct State {
        var reads = 0
        var result: AXFocusedWindowRead = .window(77)
        var usedMainThread = false
    }
    let state = Mutex(State())
    let gate = DispatchSemaphore(value: 0)
    let blockFirst: Bool
    init(blockFirst: Bool = true) { self.blockFirst = blockFirst }
    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { .unread(.cannotComplete) }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult { .unread(.cannotComplete) }
    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        let observedAt = ProcessInfo.processInfo.systemUptime
        let (index, result) = state.withLock { value in
            value.reads += 1
            value.usedMainThread = value.usedMainThread || Thread.isMainThread
            return (value.reads, value.result)
        }
        if blockFirst && index == 1 { _ = gate.wait(timeout: .now() + 3) }
        return AXFocusedWindowObservation(result: result, observedAt: observedAt)
    }
}

private final class FocusListGate: Sendable {
    let entered = Mutex(false)
    let release = DispatchSemaphore(value: 0)
    func read(_ attribute: String) {
        guard attribute == kAXWindowsAttribute as String else { return }
        entered.withLock { $0 = true }
        _ = release.wait(timeout: .now() + 3)
    }
}

private final class CustomFocusGate: Sendable {
    struct State {
        var lists = 0
        var heldFirst = false
        var heldSecond = false
    }
    let state = Mutex(State())
    let first = DispatchSemaphore(value: 0)
    let second = DispatchSemaphore(value: 0)
    func read(_ attribute: String) {
        let hold = state.withLock { value -> Int in
            if attribute == kAXWindowsAttribute as String {
                value.lists += 1
                if value.lists == 2 { value.heldSecond = true; return 2 }
            }
            if attribute == kAXMinimizedAttribute as String, !value.heldFirst {
                value.heldFirst = true
                return 1
            }
            return 0
        }
        if hold == 1 { _ = first.wait(timeout: .now() + 3) }
        if hold == 2 { _ = second.wait(timeout: .now() + 3) }
    }
}

private final class FamilyRunningApplication: NSRunningApplication, @unchecked Sendable {
    let fixturePID: pid_t
    let eligibility: AppTrackerWindowEligibility.Application
    init(pid: pid_t, identifier: String, policy: NSApplication.ActivationPolicy, path: String) {
        fixturePID = pid
        eligibility = .init(bundleIdentifier: identifier, appName: "Family", activationPolicy: policy,
            executablePath: path + "/Contents/MacOS/Executable", bundleURL: URL(fileURLWithPath: path))
        super.init()
    }
    override var processIdentifier: pid_t { fixturePID }
    override var bundleIdentifier: String? { eligibility.bundleIdentifier }
    override var localizedName: String? { eligibility.appName }
    override var activationPolicy: NSApplication.ActivationPolicy { eligibility.activationPolicy }
    override var bundleURL: URL? { eligibility.bundleURL }
    override var executableURL: URL? { eligibility.executablePath.map { URL(fileURLWithPath: $0) } }
    override var isHidden: Bool { false }
    override var isTerminated: Bool { false }

    static var family: [FamilyRunningApplication] {
        [FamilyRunningApplication(pid: -41000, identifier: "test.Host", policy: .regular, path: "/Applications/Host.app"),
         FamilyRunningApplication(pid: -42000, identifier: "test.HelperA", policy: .accessory,
                                  path: "/Applications/Host.app/Contents/Frameworks/HelperA.app"),
         FamilyRunningApplication(pid: -44000, identifier: "test.HelperB", policy: .accessory,
                                  path: "/Applications/Host.app/Contents/Frameworks/HelperB.app")]
    }
}

private final class FamilyFocusProcess: AppTrackerProcessProviding, Sendable {
    let generations = Mutex<[pid_t: Int64]>([:])
    func isAlive(pid: pid_t) -> Bool { true }
    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        .init(pid: pid, startTimeSec: generations.withLock { $0[pid] ?? 10 }, startTimeUsec: 1, bundleID: bundleID)
    }
    func applicationOwner(pid: pid_t) -> ApplicationOwnerRead? {
        guard pid == -42000 || pid == -44000 else { return nil }
        return (identity(pid: -41000, bundleID: "test.Host"), FamilyRunningApplication.family[0].eligibility)
    }
}

private struct FamilyFocusReader: AppTrackerWindowReading {
    let reader: AXWindowReader
    let afterSystemRead: @Sendable (AXSystemFocusedWindowObservation) -> Void
    let afterLocalRead: (@Sendable (pid_t, AXFocusedWindowObservation) -> Void)?

    init(reader: AXWindowReader, afterLocalRead: (@Sendable (pid_t, AXFocusedWindowObservation) -> Void)? = nil,
         afterSystemRead: @escaping @Sendable (AXSystemFocusedWindowObservation) -> Void = { _ in }) {
        self.reader = reader
        self.afterLocalRead = afterLocalRead
        self.afterSystemRead = afterSystemRead
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { reader.windows(forPID: pid) }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { reader.windowReadResult(forPID: pid) }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        reader.inventoryWindows(forPID: pid, messagingTimeout: messagingTimeout)
    }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXWindowReadResult {
        reader.inventoryWindows(forPID: pid, messagingTimeout: messagingTimeout, cancellation: cancellation)
    }
    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        let result = reader.focusedWindowRead(forPID: pid, messagingTimeout: messagingTimeout, cancellation: cancellation)
        afterLocalRead?(pid, result)
        return result
    }
    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        let result = reader.systemFocusedWindowRead(messagingTimeout: messagingTimeout, cancellation: cancellation)
        afterSystemRead(result)
        return result
    }
}

private final class FamilyFocusAccessibility: AccessibilityOperations {
    struct State {
        var focused: CGWindowID? = 1001
        var systemError: AXError?
        var childError: AXError?
        var systemReads = 0
        var blockAtRead: Int?
        var usedMainThread = false
        var focusedControl = false
        var controlOwner: pid_t?
        var attributes: [String] = []
        var beforeRead: (@Sendable (String) -> Void)?
        var systemTimeoutWrites = 0
        var replacedHelperWindow = false
        var localFocusUnavailable = false
        var localFocusedHelperWindow: CGWindowID = 3000
        var inventoryReads: [pid_t: Int] = [:]
    }
    let state = Mutex(State())
    let gate = DispatchSemaphore(value: 0)
    let desktop: BehaviorDesktop
    private let systemKey = AXElementKey(e: AXUIElementCreateApplication(-47000))
    private let controlKey = AXElementKey(e: AXUIElementCreateApplication(-48000))
    private let replacementKey = AXElementKey(e: AXUIElementCreateApplication(-49000))
    private let applications = FixtureElements(Dictionary(uniqueKeysWithValues: [-41000, -42000, -44000].map {
        (pid_t($0), AXUIElementCreateApplication(pid_t($0)))
    }))
    var system: AXUIElement { systemKey.e }
    var control: AXUIElement { controlKey.e }
    var replacement: AXUIElement { replacementKey.e }

    init(additionalHelperWindow: Bool = false) {
        desktop = BehaviorDesktop(additionalWindows: additionalHelperWindow ? 2 : 1)
        desktop.state.withLock {
            $0.windows.removeValue(forKey: 1002)
            for id: CGWindowID in [3000, 3001] {
                guard let old = $0.windows[id] else { continue }
                $0.windows[id] = WindowRecord(id: old.id, appID: AppID(rawValue: "HelperB"), pid: -44000,
                    bundleIdentifier: "test.HelperB", title: old.title, bounds: old.bounds, status: .inactive, cgWindowID: id)
            }
        }
    }

    func systemWide() -> AXUIElement? { system }
    func application(_ pid: pid_t) -> AXUIElement { applications[pid] ?? desktop.application(pid) }
    func pid(_ element: AXUIElement) -> pid_t? {
        if CFEqual(element, replacement) { return -44000 }
        if CFEqual(element, control) {
            return state.withLock { value in
                value.controlOwner ?? value.focused.flatMap { desktop.elements[$0] }.flatMap { desktop.pid($0) }
            }
        }
        return applications.id(for: element) ?? desktop.pid(element)
    }
    func windowID(_ element: AXUIElement) -> CGWindowID? {
        CFEqual(element, replacement) ? 3000 : desktop.windowID(element)
    }
    private func windowElement(_ id: CGWindowID, replaced: Bool) -> AXUIElement? {
        id == 3000 && replaced ? replacement : desktop.elements[id]
    }
    func setTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError {
        if CFEqual(element, system) { state.withLock { $0.systemTimeoutWrites += 1 } }
        return .success
    }
    func isSettable(_ element: AXUIElement, _ attribute: CFString) -> (AXError, Bool) { (.success, true) }
    func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError { .failure }
    func perform(_ element: AXUIElement, _ action: CFString) -> AXError { .failure }

    func copy(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        let name = attribute as String
        let beforeRead = state.withLock { $0.attributes.append(name); return $0.beforeRead }
        beforeRead?(name)
        if CFEqual(element, system) {
            let (result, block) = state.withLock { value -> ((AXError, CFTypeRef?), Bool) in
                value.usedMainThread = value.usedMainThread || Thread.isMainThread
                value.systemReads += 1
                let block = value.systemReads == value.blockAtRead
                if let error = value.systemError { return ((error, nil), block) }
                guard name == kAXFocusedUIElementAttribute as String, let focused = value.focused else { return ((.noValue, nil), block) }
                return ((.success, value.focusedControl ? control : windowElement(focused, replaced: value.replacedHelperWindow)), block)
            }
            if block { _ = gate.wait(timeout: .now() + 3) }
            return result
        }
        if CFEqual(element, control) {
            if name == kAXRoleAttribute as String { return (.success, kAXTextFieldRole as CFString) }
            if name == kAXWindowAttribute as String {
                return state.withLock { value in
                    if let error = value.childError { return (error, nil) }
                    return (.success, value.focused.flatMap { windowElement($0, replaced: value.replacedHelperWindow) })
                }
            }
            return (.noValue, nil)
        }
        if let pid = applications.id(for: element) {
            let windows = desktop.state.withLock { $0.windows(for: pid).map(\.number) }
            if name == kAXWindowsAttribute as String {
                let replaced = state.withLock { value in
                    value.inventoryReads[pid, default: 0] += 1
                    return value.replacedHelperWindow
                }
                return (.success, windows.compactMap { windowElement($0, replaced: replaced) } as CFArray)
            }
            if name == kAXFocusedWindowAttribute as String {
                let (replaced, unread, focused) = state.withLock {
                    ($0.replacedHelperWindow, $0.localFocusUnavailable && pid == -44000, $0.localFocusedHelperWindow)
                }
                if unread { return (.cannotComplete, nil) }
                let window = pid == -44000 ? windows.first { $0 == focused } : windows.first
                return (.success, window.flatMap { windowElement($0, replaced: replaced) })
            }
            if name == kAXMainWindowAttribute as String {
                let replaced = state.withLock { $0.replacedHelperWindow }
                return (.success, windows.first.flatMap { windowElement($0, replaced: replaced) })
            }
            if name == kAXRoleAttribute as String { return (.success, kAXApplicationRole as CFString) }
            return (.noValue, nil)
        }
        if CFEqual(element, replacement), let original = desktop.elements[3000] { return desktop.copy(original, attribute) }
        return desktop.copy(element, attribute)
    }
}

private final class OwnedApplicationProcess: AppTrackerProcessProviding, Sendable {
    let parentAlive = Mutex(true)
    let parentGeneration = Mutex<Int64?>(10)
    let lookups = Mutex(0)
    let batchLookups = Mutex(0)
    let usedMainThread = Mutex(false)
    func applicationOwners(for pids: Set<pid_t>, cancellation: OperationCancellation) -> [pid_t: ApplicationOwnerRead] {
        batchLookups.withLock { $0 += 1 }
        return Dictionary(uniqueKeysWithValues: pids.compactMap { pid in
            applicationOwner(pid: pid).map { (pid, $0) }
        })
    }
    func isAlive(pid: pid_t) -> Bool { pid != -43000 || parentAlive.withLock { $0 } }
    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        .init(pid: pid, startTimeSec: isAlive(pid: pid) ? (pid == -43000 ? parentGeneration.withLock { $0 } : 10) : nil, startTimeUsec: 1, bundleID: bundleID)
    }
    func applicationOwner(pid: pid_t) -> (identity: ScanAdmissionDecision.ProcessIdentity, application: AppTrackerWindowEligibility.Application)? {
        lookups.withLock { $0 += 1 }
        usedMainThread.withLock { $0 = $0 || Thread.isMainThread }
        return (identity(pid: -43000, bundleID: "test.Host"),
         .init(bundleIdentifier: "test.Host", appName: "Host", activationPolicy: .regular,
               executablePath: "/Applications/Host.app/Contents/MacOS/Host", bundleURL: URL(fileURLWithPath: "/Applications/Host.app")))
    }
}


extension InventoryLifecycleTests {
    func testIndependentOffSpaceWindowWithMatchingFrameRetainsItsSeat() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "independent-other-space", bounds: inventoryFrame),
            inventorySeat(88, token: "independent-current-space", bounds: inventoryFrame)
        ]))
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [88],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: inventoryFrame], parentWindowIDs: [77: 0, 88: 0])
        let element = AXUIElementCreateApplication(inventoryPID)
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77, element: element, instanceID: 17)
        let request = AbsentSeatProbeRequest(cgWindowID: 77, seatToken: "independent-other-space",
            element: AXElementKey(e: element), instanceID: 17, probeCount: 1)
        let evidence = AbsentSeatProbeEvidence(request: request, element: .alive(minimized: false),
            windowSpaceIDs: [2], currentSpaceIDs: [1])
        XCTAssertEqual(evidence.spaces, .includesNonCurrent)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: evidence])
        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [77, 88])
        XCTAssertEqual(after.windowsByID[77]?.token, "independent-other-space")
        XCTAssertEqual(after.windowsByID[88]?.token, "independent-current-space")
        XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [])
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [88])
        XCTAssertEqual(Set(tracker.snapshot.windows.values.compactMap(\.cgWindowID)), [77, 88])
    }

    func testUnrelatedOffSpaceWindowIsHeldWhenFrameDiffersOrCandidateRemainsOnScreen() throws {
        for onScreen in [Set<CGWindowID>([77, 88]), Set<CGWindowID>([88])] {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            let candidateFrame = onScreen.contains(77) ? inventoryFrame : inventoryFrame.offsetBy(dx: 10, dy: 0)
            tracker.installFixtureForTesting(inventoryApp(entries: [
                inventorySeat(77, token: "independent-other-space", bounds: candidateFrame),
                inventorySeat(88, token: "independent-current-space", bounds: inventoryFrame)
            ]))
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: onScreen,
                windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
                boundsByWindowID: [77: candidateFrame, 88: inventoryFrame], parentWindowIDs: [77: 0, 88: 0])
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [77, 88])
            XCTAssertEqual(after.windowsByID[77]?.token, "independent-other-space")
            XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [])
        }
    }
}


extension InventoryLifecycleTests {
    func testIndependentMinimizedStartupWindowSurvivesAReadableSiblingAndLongAXOmission() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: []))
        let siblingFrame = inventoryFrame.offsetBy(dx: 300, dy: 0)
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: siblingFrame], parentWindowIDs: [77: 0, 88: 0])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 100), eligible: [
                inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                inventoryWindow(88, bounds: siblingFrame, minimized: true)
            ], readOutcome: .success, rawAXCgIDs: [77, 88])
        let original = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        let originalToken = try XCTUnwrap(original.windowsByID[77]?.token)
        XCTAssertEqual(original.windowOrder, [77, 88])
        XCTAssertEqual(original.windowsByID[77]?.everSeenVisible, false)
        XCTAssertEqual(original.windowsByID[88]?.priorTabWindowNumbers, [])
        let element = AXUIElementCreateApplication(inventoryPID)
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77, element: element, instanceID: 23)
        let request = AbsentSeatProbeRequest(cgWindowID: 77, seatToken: originalToken,
            element: AXElementKey(e: element), instanceID: 23, probeCount: 1)
        let evidence = AbsentSeatProbeEvidence(request: request, element: .alive(minimized: true),
            windowSpaceIDs: [1], currentSpaceIDs: [1])
        for time: TimeInterval in [101, 112, 125] {
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
                now: Date(timeIntervalSince1970: time), eligible: [inventoryWindow(88, bounds: siblingFrame, minimized: true)],
                readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: evidence])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [77, 88])
            XCTAssertEqual(after.windowsByID[77]?.token, originalToken)
            XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [])
        }
    }
}

extension InventoryLifecycleTests {
    func testDormantNativeTabMergeReleasesItsSeatAndLearnsItsOwner() throws {
        let cases: [(AbsentSeatReleaseDecision.ElementState, [Int])] = [
            (.dead, [1]), (.dead, []), (.alive(minimized: false), [])
        ]
        for (state, spaces) in cases {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            installMissingInventorySeat(tracker, minimizedStartup: false)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88],
                absenceEvidence: [77: missingInventoryEvidence(state, spaces: spaces)])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [88])
            XCTAssertEqual(after.windowsByID[88]?.token, "owner-seat")
            XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [77])
        }
    }

    func testValidatedAbsenceProbePublishesNewMinimizedStateForItsRetainedSeat() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        installMissingInventorySeat(tracker, minimizedStartup: false)
        let cg = missingInventoryCG()
        let sibling = inventoryWindow(88, bounds: inventoryFrame)
        let positive = missingInventoryEvidence(.alive(minimized: true))
        let wrongInstance = missingInventoryEvidence(.alive(minimized: true), instanceID: 18)

        let rejectedEvidence: [(Set<CGWindowID>, AbsentSeatProbeEvidence)] = [
            ([88], wrongInstance), ([77, 88], positive)
        ]
        for (rawIDs, evidence) in rejectedEvidence {
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: Date(),
                eligible: [sibling], readOutcome: .success,
                rawAXCgIDs: rawIDs, absenceEvidence: [77: evidence])
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.isMinimized, false)
        }

        XCTAssertTrue(tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: Date(),
            eligible: [sibling], readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: positive]))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: [88])

        let record = try XCTUnwrap(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")])
        XCTAssertEqual(record.status, .minimized)
        XCTAssertEqual(record.groupID, "missing-seat")
        XCTAssertNil(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.absentProbe)
    }

    func testUnknownAXMinimizedRetainsAConfirmedProbeUntilTheSameWindowRestores() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        installMissingInventorySeat(tracker, minimizedStartup: false)
        let cg = missingInventoryCG()
        let sibling = inventoryWindow(88, bounds: inventoryFrame)
        let element = AXUIElementCreateApplication(inventoryPID)
        func returningWindow(minimizedRead: Bool?) -> AXWindowSnapshot {
            AXWindowSnapshot(pid: inventoryPID, cgWindowID: 77, titleRead: .value("Returning window"),
                bounds: inventoryFrame, role: kAXWindowRole as String, subrole: kAXStandardWindowSubrole as String,
                isMinimized: false, isFocusedWindow: false, element: element, isMinimizedRead: minimizedRead)
        }
        reconcileInventory(tracker, eligible: [returningWindow(minimizedRead: false), sibling], cg: cg)
        let evidence = missingInventoryEvidence(.alive(minimized: true))
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: Date(),
            eligible: [sibling], readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: evidence])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.isMinimized, true)

        reconcileInventory(tracker, eligible: [returningWindow(minimizedRead: nil), sibling], cg: cg)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.isMinimized, true)

        reconcileInventory(tracker, eligible: [returningWindow(minimizedRead: false), sibling], cg: cg)
        let restored = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77])
        XCTAssertFalse(restored.isMinimized)
        XCTAssertEqual(restored.token, "missing-seat")
    }

    func testDormantStartupTabPhantomStillHealsAfterItsAbsenceGrace() throws {
        let cases: [(AbsentSeatReleaseDecision.ElementState, [Int])] = [
            (.dead, [1]), (.dead, []), (.alive(minimized: false), [])
        ]
        for (state, spaces) in cases {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            installMissingInventorySeat(tracker, minimizedStartup: true)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88],
                absenceEvidence: [77: missingInventoryEvidence(state, spaces: spaces)])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [88])
            XCTAssertEqual(after.windowsByID[88]?.token, "owner-seat")
            XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [77])
        }
    }

    func testDormantIndependentStartupWindowDoesNotBecomeASiblingsTabWhenItReturns() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        installMissingInventorySeat(tracker, minimizedStartup: true)
        let independentFrame = inventoryFrame.offsetBy(dx: 240, dy: 0)
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [88],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: independentFrame, 88: inventoryFrame], parentWindowIDs: [77: 0, 88: 0])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88],
            absenceEvidence: [77: missingInventoryEvidence(.alive(minimized: false), spaces: [])])
        let absent = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(absent.windowOrder, [77, 88])
        XCTAssertEqual(absent.windowsByID[77]?.token, "missing-seat")
        XCTAssertEqual(absent.windowsByID[88]?.priorTabWindowNumbers, [])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 101), eligible: [
                inventoryWindow(77, bounds: independentFrame, minimized: true),
                inventoryWindow(88, bounds: inventoryFrame)
            ], readOutcome: .success, rawAXCgIDs: [77, 88])
        let returned = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(returned.windowOrder, [77, 88])
        XCTAssertEqual(returned.windowsByID[77]?.token, "missing-seat")
        XCTAssertEqual(returned.windowsByID[88]?.token, "owner-seat")
        XCTAssertEqual(returned.windowsByID[88]?.priorTabWindowNumbers, [])
        XCTAssertNotEqual(returned.windowsByID[77]?.token, "owner-seat")
    }

    func testMissingIndependentSeatsRequireCurrentDormantEvidenceBeforeMergeOrHealing() throws {
        let cases: [(String, AbsentSeatProbeEvidence?, Set<CGWindowID>?, Bool, Bool)] = [
            ("noProbe", nil, [88], true, false),
            ("unknownElement", missingInventoryEvidence(.unknown(errorCode: AXError.cannotComplete.rawValue)), [88], true, false),
            ("unknownMinimized", missingInventoryEvidence(.alive(minimized: nil), spaces: []), [88], true, false),
            ("minimized", missingInventoryEvidence(.alive(minimized: true), spaces: []), [88], true, false),
            ("liveCurrent", missingInventoryEvidence(.alive(minimized: false)), [88], true, false),
            ("otherSpace", missingInventoryEvidence(.dead, spaces: [2]), [88], true, false),
            ("unknownSpace", missingInventoryEvidence(.dead, spaces: nil), [88], true, false),
            ("unknownCurrentSpaces", missingInventoryEvidence(.dead, spaces: [], currentSpaces: nil), [88], true, false),
            ("staleInstance", missingInventoryEvidence(.dead, instanceID: 99), [88], true, false),
            ("staleSeat", missingInventoryEvidence(.dead, token: "retired-seat"), [88], true, false),
            ("staleCG", missingInventoryEvidence(.dead, cgID: 99), [88], true, false),
            ("staleElement", missingInventoryEvidence(.dead, elementPID: 45455), [88], true, false),
            ("missingRoot", missingInventoryEvidence(.dead), [88], false, false),
            ("failedCG", missingInventoryEvidence(.dead), [88], true, true),
            ("rawAXPresent", missingInventoryEvidence(.dead), [77, 88], true, false),
            ("unknownRawAX", missingInventoryEvidence(.dead), nil, true, false)
        ]
        for minimized in [false, true] {
            for (name, evidence, rawAX, rootKnown, captureFailed) in cases {
                let tracker = inventoryTracker()
                defer { tracker.stop() }
                installMissingInventorySeat(tracker, minimizedStartup: minimized)
                tracker.reconcileFixtureForTesting(pid: inventoryPID,
                    cgSnapshot: captureFailed ? .failed : missingInventoryCG(rootKnown: rootKnown),
                    now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                    readOutcome: .success, rawAXCgIDs: rawAX,
                    absenceEvidence: evidence.map { [77: $0] } ?? [:])
                let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
                XCTAssertEqual(after.windowOrder, [77, 88], "\(name), minimized=\(minimized)")
                XCTAssertEqual(after.windowsByID[77]?.token, "missing-seat", name)
                XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [], name)
            }
        }
    }

    func testMissingStartupMinimizedSeatUsesTheBoundedBackgroundProbeBudget() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        installMissingInventorySeat(tracker, minimizedStartup: true)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88])
        XCTAssertEqual(tracker.takeDueAbsenceProbesForTesting(pid: inventoryPID).map(\.cgWindowID), [77])
        XCTAssertTrue(tracker.takeDueAbsenceProbesForTesting(pid: inventoryPID).isEmpty)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.absentProbe?.probeCount, 1)
    }

    func testLateDormantProbeCannotMergeSeatsOfAReplacementProcessGeneration() async throws {
        let reader = InventoryDormantReader()
        let process = LifecycleProcess()
        let prober = InventoryDormantProber()
        let cg = missingInventoryCG()
        let tracker = AppTracker(reader: reader, processProvider: process, cgSnapshotProvider: { cg },
            onScreenWindowIDsProvider: { [88] }, absentSeatProber: prober)
        defer { reader.release.signal(); tracker.stop() }
        installMissingInventorySeat(tracker, minimizedStartup: false)
        var app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        app.windowsByID[77]?.absentProbe = AbsentSeatProbeState(nextProbeUptime: 0)
        tracker.installFixtureForTesting(app)
        tracker.scheduleEventReadForTesting(pid: inventoryPID, source: .absenceProbe)
        for _ in 0..<2_000 where !reader.entered.withLock({ $0 }) {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(reader.entered.withLock { $0 })
        let pending = tracker.pendingInventoryWorkForTesting
        tracker.terminateForTesting(pid: inventoryPID)
        process.generation.withLock { $0 += 1 }
        installMissingInventorySeat(tracker, minimizedStartup: false)
        reader.release.signal()
        for task in pending { await task.value }
        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.processGeneration?.seconds, 2)
        XCTAssertEqual(after.windowOrder, [77, 88])
        XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [])
        XCTAssertEqual(prober.calls.withLock { $0 }, 1)
        XCTAssertFalse(reader.timedOut.withLock { $0 })
    }

    private func installMissingInventorySeat(_ tracker: AppTracker, minimizedStartup: Bool) {
        var missing = inventorySeat(77, token: "missing-seat", bounds: inventoryFrame.offsetBy(dx: 100, dy: 0),
                                    minimized: minimizedStartup)
        missing.everSeenVisible = !minimizedStartup
        missing.minAbsentSince = Date(timeIntervalSince1970: 80)
        tracker.installFixtureForTesting(inventoryApp(entries: [missing,
            inventorySeat(88, token: "owner-seat", bounds: inventoryFrame)]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
            element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
    }

    private func missingInventoryCG(rootKnown: Bool = true) -> AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [88],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [77: 1, 88: 1],
            boundsByWindowID: [77: inventoryFrame, 88: inventoryFrame],
            parentWindowIDs: rootKnown ? [77: 0, 88: 0] : [88: 0])
    }

    private func missingInventoryEvidence(_ element: AbsentSeatReleaseDecision.ElementState,
        spaces: [Int]? = [1], currentSpaces: Set<Int>? = [1], instanceID: UInt64 = 17,
        token: String = "missing-seat", cgID: CGWindowID = 77, elementPID: pid_t = 45454
    ) -> AbsentSeatProbeEvidence {
        AbsentSeatProbeEvidence(request: AbsentSeatProbeRequest(cgWindowID: cgID, seatToken: token,
            element: AXElementKey(e: AXUIElementCreateApplication(elementPID)), instanceID: instanceID, probeCount: 1),
            element: element, windowSpaceIDs: spaces, currentSpaceIDs: currentSpaces)
    }
}

private final class InventoryDormantReader: AppTrackerWindowReading, Sendable {
    let entered = Mutex(false)
    let timedOut = Mutex(false)
    let release = DispatchSemaphore(value: 0)
    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { .unread(.cannotComplete) }
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        entered.withLock { $0 = true }
        if release.wait(timeout: .now() + 5) == .timedOut { timedOut.withLock { $0 = true } }
        return .success([AXWindowSnapshot(pid: pid, cgWindowID: 88, titleRead: .value("Owner"),
            bounds: CGRect(x: 60, y: 40, width: 800, height: 600), role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String, isMinimized: false, isFocusedWindow: false,
            element: AXUIElementCreateApplication(pid))])
    }
}

private final class InventoryDormantProber: AbsentSeatProbing, Sendable {
    let calls = Mutex(0)
    func probe(_ request: AbsentSeatProbeRequest, messagingTimeout: TimeInterval,
               cancellation: OperationCancellation) -> AbsentSeatProbeEvidence? {
        calls.withLock { $0 += 1 }
        return AbsentSeatProbeEvidence(request: request, element: .alive(minimized: false),
            windowSpaceIDs: [], currentSpaceIDs: [1])
    }
}

extension InventoryLifecycleTests {
    func testDormantSeatInheritsOnlyAnUnambiguousSameFrameReplacement() throws {
        let members: [CGWindowID?] = [nil, 99]
        for member in members {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            var source = inventorySeat(77, token: "dormant-seat", bounds: inventoryFrame)
            source.priorTabWindowNumbers = Set(member.map { [$0] } ?? [])
            tracker.installFixtureForTesting(inventoryApp(entries: [source]))
            tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
            let ids: Set<CGWindowID> = [77, 88, 99]
            let frameByID = Dictionary(uniqueKeysWithValues: ids.map { ($0, inventoryFrame) })
            let parentByID: [CGWindowID: CGWindowID] = [77: 0, 88: 0, 99: 0]
            let cg = AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: [88, 99],
                windowIDsByPID: [inventoryPID: ids], alphaByWindowID: [:],
                boundsByWindowID: frameByID, parentWindowIDs: parentByID)
            let evidence = missingInventoryEvidence(.alive(minimized: false), spaces: [], token: source.token)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg, now: Date(),
                eligible: [inventoryWindow(88, bounds: inventoryFrame), inventoryWindow(99, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88, 99], absenceEvidence: [77: evidence])

            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertNotEqual(after.windowsByID[88]?.token, source.token)
            if let member {
                XCTAssertEqual(after.windowsByID[member]?.token, source.token)
                XCTAssertNil(after.windowsByID[77])
            } else {
                XCTAssertEqual(after.windowsByID[77]?.token, source.token)
                XCTAssertNotEqual(after.windowsByID[99]?.token, source.token)
            }
        }
    }

    func testDelayedFirstTabSwitchEvidenceKeepsTheOriginalSeatAndHistoryThroughRecoveryAndMinimize() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        var seat = inventorySeat(77, token: "original-native-seat", bounds: inventoryFrame)
        seat.priorTabWindowNumbers = [66]
        tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
            element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: [66, 77, 88], onScreenWindowIDs: [88],
            windowIDsByPID: [inventoryPID: [66, 77, 88]], alphaByWindowID: [66: 1, 77: 1, 88: 1],
            boundsByWindowID: [66: inventoryFrame, 77: inventoryFrame, 88: inventoryFrame],
            parentWindowIDs: [66: 0, 77: 0, 88: 0])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88])
        let awaitingEvidence = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(awaitingEvidence.windowOrder, [77, 88])
        XCTAssertEqual(awaitingEvidence.windowsByID[77]?.token, "original-native-seat")
        XCTAssertEqual(awaitingEvidence.windowsByID[77]?.priorTabWindowNumbers, [66])
        XCTAssertNotEqual(awaitingEvidence.windowsByID[88]?.token, "original-native-seat")
        let due = tracker.takeDueAbsenceProbesForTesting(pid: inventoryPID)
        XCTAssertEqual(due.map(\.cgWindowID), [77])
        let evidence = AbsentSeatProbeEvidence(request: try XCTUnwrap(due.first),
            element: .alive(minimized: false), windowSpaceIDs: [], currentSpaceIDs: [1])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 101), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: evidence])
        let confirmed = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(confirmed.windowOrder, [88])
        XCTAssertEqual(confirmed.windowsByID[88]?.token, "original-native-seat")
        XCTAssertEqual(confirmed.windowsByID[88]?.priorTabWindowNumbers, [66, 77])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: .failed,
            now: Date(timeIntervalSince1970: 102), eligible: [inventoryWindow(77, bounds: inventoryFrame)],
            readOutcome: .success, rawAXCgIDs: [77])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowOrder, [77])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.token, "original-native-seat")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.priorTabWindowNumbers, [66, 88])
        let moved = inventoryFrame.offsetBy(dx: 240, dy: 120)
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
            now: Date(timeIntervalSince1970: 103), eligible: [
                inventoryWindow(66, bounds: inventoryFrame, minimized: true),
                inventoryWindow(77, bounds: moved, minimized: true),
                inventoryWindow(88, bounds: inventoryFrame, minimized: true)
            ], readOutcome: .success, rawAXCgIDs: [66, 77, 88])
        let minimized = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(minimized.windowOrder, [77])
        XCTAssertEqual(minimized.windowsByID[77]?.token, "original-native-seat")
        XCTAssertEqual(minimized.windowsByID[77]?.priorTabWindowNumbers, [66, 88])
        XCTAssertEqual(minimized.windowsByID[77]?.bounds, moved)
        XCTAssertEqual(minimized.windowsByID[77]?.isMinimized, true)
    }

    func testDelayedDormantEvidenceForTwoPreexistingSeatsKeepsTheDestinationSeatIdentity() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: "source-independent-seat", bounds: inventoryFrame),
            inventorySeat(88, token: "destination-independent-seat", bounds: inventoryFrame)
        ]))
        tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
            element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
        for time: TimeInterval in [100, 101] {
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: time), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: time == 101
                    ? [77: missingInventoryEvidence(.alive(minimized: false), spaces: [], token: "source-independent-seat")]
                    : [:])
        }
        let merged = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(merged.windowOrder, [88])
        XCTAssertEqual(merged.windowsByID[88]?.token, "destination-independent-seat")
        XCTAssertEqual(merged.windowsByID[88]?.priorTabWindowNumbers, [77])
    }

    func testNoncurrentSpaceEvidencePreventsLateTransferOfAnIndependentSeatsIdentity() throws {
        for noncurrentOnFirstRead in [false, true] {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            tracker.installFixtureForTesting(inventoryApp(entries: [
                inventorySeat(77, token: "independent-other-space", bounds: inventoryFrame)
            ]))
            tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
            let noncurrent = missingInventoryEvidence(.alive(minimized: false), spaces: [2], token: "independent-other-space")
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88],
                absenceEvidence: noncurrentOnFirstRead ? [77: noncurrent] : [:])
            let provisionalToken = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[88]?.token)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 101), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88], absenceEvidence: [77: noncurrent])
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowOrder, [77, 88])
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[77]?.token, "independent-other-space")
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[88]?.token, provisionalToken)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 102), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88],
                absenceEvidence: [77: missingInventoryEvidence(.alive(minimized: false), spaces: [], token: "independent-other-space")])
            let merged = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(merged.windowOrder, [88])
            XCTAssertEqual(merged.windowsByID[88]?.token, provisionalToken)
        }
    }

    func testDelayedTabIdentityTransferRejectsExpiredMovedReappearedAndReplacedCandidates() throws {
        for change in ["expired", "sourceSubscription", "candidateElement", "candidateMoved", "sourceReappeared", "processReplacement"] {
            let clock = Mutex<TimeInterval>(1_000)
            let tracker = inventoryTracker(uptime: { clock.withLock { $0 } })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(inventoryApp(entries: [
                inventorySeat(77, token: "original-seat", bounds: inventoryFrame)
            ]))
            tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: [88])
            let targetToken = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID)?.windowsByID[88]?.token)
            var target = inventoryWindow(88, bounds: inventoryFrame)
            var instance: UInt64 = 17
            switch change {
            case "expired":
                clock.withLock { $0 = 1_011 }
            case "sourceSubscription":
                instance = 23
                tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                    element: AXUIElementCreateApplication(inventoryPID), instanceID: instance)
            case "candidateElement":
                target = inventoryWindow(88, bounds: inventoryFrame, element: AXUIElementCreateApplication(inventoryPID + 1))
            case "candidateMoved", "sourceReappeared":
                let intermediate = change == "candidateMoved"
                    ? [inventoryWindow(88, bounds: inventoryFrame.offsetBy(dx: 20, dy: 0))]
                    : [inventoryWindow(77, bounds: inventoryFrame), inventoryWindow(88, bounds: inventoryFrame)]
                tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                    now: Date(timeIntervalSince1970: 101), eligible: intermediate,
                    readOutcome: .success, rawAXCgIDs: Set(intermediate.compactMap(\.cgWindowID)))
            case "processReplacement":
                tracker.terminateForTesting(pid: inventoryPID)
                tracker.installFixtureForTesting(inventoryApp(entries: [
                    inventorySeat(77, token: "original-seat", bounds: inventoryFrame),
                    inventorySeat(88, token: targetToken, bounds: inventoryFrame)
                ]))
                tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                    element: AXUIElementCreateApplication(inventoryPID), instanceID: instance)
            default:
                XCTFail(change)
            }
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 102), eligible: [target],
                readOutcome: .success, rawAXCgIDs: [88],
                absenceEvidence: [77: missingInventoryEvidence(.alive(minimized: false), spaces: [],
                    instanceID: instance, token: "original-seat")])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [88], change)
            XCTAssertEqual(after.windowsByID[88]?.token, targetToken, change)
            XCTAssertNotEqual(after.windowsByID[88]?.token, "original-seat", change)
        }
    }

    func testNewSameFrameWindowCannotConsumeAnOffSpaceOrUnconfirmedIndependentSeat() throws {
        let token = "independent-other-space"
        let cases: [(String, AbsentSeatProbeEvidence?, Set<CGWindowID>?)] = [
            ("liveOtherSpace", missingInventoryEvidence(.alive(minimized: false), spaces: [2], token: token), [88]),
            ("deadOtherSpace", missingInventoryEvidence(.dead, spaces: [2], token: token), [88]),
            ("unknownElement", missingInventoryEvidence(.unknown(errorCode: AXError.cannotComplete.rawValue), token: token), [88]),
            ("unknownMembership", missingInventoryEvidence(.alive(minimized: false), spaces: nil, token: token), [88]),
            ("unknownCurrentSpaces", missingInventoryEvidence(.alive(minimized: false), spaces: [], currentSpaces: nil, token: token), [88]),
            ("noProbe", nil, [88]),
            ("unknownRawAX", missingInventoryEvidence(.dead, token: token), nil)
        ]
        for (name, evidence, rawAX) in cases {
            let tracker = inventoryTracker()
            defer { tracker.stop() }
            tracker.installFixtureForTesting(inventoryApp(entries: [
                inventorySeat(77, token: token, bounds: inventoryFrame)
            ]))
            tracker.setSubscribedElementForTesting(pid: inventoryPID, cgWindowID: 77,
                element: AXUIElementCreateApplication(inventoryPID), instanceID: 17)
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                readOutcome: .success, rawAXCgIDs: rawAX,
                absenceEvidence: evidence.map { [77: $0] } ?? [:])
            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(after.windowOrder, [77, 88], name)
            XCTAssertEqual(after.windowsByID[77]?.token, token, name)
            XCTAssertNotEqual(after.windowsByID[88]?.token, token, name)
            XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [], name)
            XCTAssertFalse(after.shadowTabCgIDs.contains(77), name)
            let siblingToken = after.windowsByID[88]?.token
            tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: missingInventoryCG(),
                now: Date(timeIntervalSince1970: 101), eligible: [
                    inventoryWindow(77, bounds: inventoryFrame, minimized: true),
                    inventoryWindow(88, bounds: inventoryFrame)
                ], readOutcome: .success, rawAXCgIDs: [77, 88])
            let returned = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
            XCTAssertEqual(returned.windowOrder, [77, 88], name)
            XCTAssertEqual(returned.windowsByID[77]?.token, token, name)
            XCTAssertEqual(returned.windowsByID[88]?.token, siblingToken, name)
            XCTAssertEqual(returned.windowsByID[88]?.priorTabWindowNumbers, [], name)
            XCTAssertFalse(returned.shadowTabCgIDs.contains(77), name)
        }
    }

    func testObservedMemberSwitchDoesNotRequireFreshDormantProbeEvidence() throws {
        let rawSets: [Set<CGWindowID>?] = [[88], nil]
        for rawAX in rawSets {
            for cg in [missingInventoryCG(), .failed] {
                let tracker = inventoryTracker()
                defer { tracker.stop() }
                var seat = inventorySeat(77, token: "confirmed-native-tab-seat", bounds: inventoryFrame)
                seat.priorTabWindowNumbers = [88]
                tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
                tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: cg,
                    now: Date(timeIntervalSince1970: 100), eligible: [inventoryWindow(88, bounds: inventoryFrame)],
                    readOutcome: .success, rawAXCgIDs: rawAX)
                let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
                XCTAssertEqual(after.windowOrder, [88])
                XCTAssertEqual(after.windowsByID[88]?.token, "confirmed-native-tab-seat")
                XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [77])
            }
        }
    }

    func testFailedCGCapturePreservesMovedIndependentWindowIdentityThroughRecovery() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        let token = "independent-window"
        let moved = inventoryFrame.offsetBy(dx: 300, dy: 0)
        tracker.installFixtureForTesting(inventoryApp(entries: [
            inventorySeat(77, token: token, bounds: inventoryFrame)
        ]))
        let windows = [inventoryWindow(77, bounds: moved, title: "Moved window"),
                       inventoryWindow(88, bounds: inventoryFrame)]

        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: .failed,
            now: Date(timeIntervalSince1970: 100), eligible: windows,
            readOutcome: .success, rawAXCgIDs: [77, 88])

        let afterFailure = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(afterFailure.windowOrder, [77, 88])
        XCTAssertEqual(afterFailure.windowsByID[77]?.token, token)
        XCTAssertEqual(afterFailure.windowsByID[77]?.bounds, moved)
        XCTAssertEqual(afterFailure.windowsByID[77]?.title, "Moved window")
        let newToken = try XCTUnwrap(afterFailure.windowsByID[88]?.token)
        XCTAssertNotEqual(newToken, token)
        XCTAssertEqual(afterFailure.windowsByID[77]?.priorTabWindowNumbers, [])
        XCTAssertEqual(afterFailure.windowsByID[88]?.priorTabWindowNumbers, [])

        let recovered = AppTrackerCGWindowSnapshot(allWindowIDs: [77, 88], onScreenWindowIDs: [77, 88],
            windowIDsByPID: [inventoryPID: [77, 88]], alphaByWindowID: [:],
            boundsByWindowID: [77: moved, 88: inventoryFrame], parentWindowIDs: [77: 0, 88: 0])
        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: recovered,
            now: Date(timeIntervalSince1970: 101), eligible: windows,
            readOutcome: .success, rawAXCgIDs: [77, 88])

        let afterRecovery = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(afterRecovery.windowOrder, [77, 88])
        XCTAssertEqual(afterRecovery.windowsByID[77]?.token, token)
        XCTAssertEqual(afterRecovery.windowsByID[88]?.token, newToken)
    }

    func testFailedCGCaptureStillAllowsAPositivelyObservedNativeTabTearOut() throws {
        let tracker = inventoryTracker()
        defer { tracker.stop() }
        let token = "confirmed-native-tab-seat"
        var seat = inventorySeat(77, token: token, bounds: inventoryFrame)
        seat.priorTabWindowNumbers = [88]
        tracker.installFixtureForTesting(inventoryApp(entries: [seat]))
        let moved = inventoryFrame.offsetBy(dx: 300, dy: 0)

        tracker.reconcileFixtureForTesting(pid: inventoryPID, cgSnapshot: .failed,
            now: Date(timeIntervalSince1970: 100), eligible: [
                inventoryWindow(77, bounds: moved), inventoryWindow(88, bounds: inventoryFrame)
            ], readOutcome: .success, rawAXCgIDs: [77, 88])

        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: inventoryPID))
        XCTAssertEqual(after.windowOrder, [88, 77])
        XCTAssertEqual(after.windowsByID[88]?.token, token)
        XCTAssertNotEqual(after.windowsByID[77]?.token, token)
        XCTAssertEqual(after.windowsByID[77]?.bounds, moved)
        XCTAssertEqual(after.windowsByID[88]?.priorTabWindowNumbers, [])
    }
}

extension InventoryLifecycleTests {
    @MainActor
    private final class FloatingWindowScan {
        let reader = AdmissionWindowReader()
        final class Measurements: Sendable {
            let uptime = Mutex(1000.0)
            let captures = Mutex(0)
        }

        let measurements = Measurements()
        var captureCount: Int { measurements.captures.withLock { $0 } }
        let window: AppTrackerCGWindowSnapshot
        let tracker: AppTracker
        let app = FamilyRunningApplication(pid: 45321, identifier: "test.scan", policy: .regular, path: "/Applications/Scan.app")

        init() {
            let snapshot = AppTrackerCGWindowSnapshot(allWindowIDs: [77], onScreenWindowIDs: [77],
                windowIDsByPID: [45321: [77]], alphaByWindowID: [77: 1], parentWindowIDs: [77: 0])
            window = snapshot
            tracker = AppTracker(reader: reader, processProvider: LifecycleProcess(),
                cgSnapshotProvider: { [measurements] in
                    measurements.captures.withLock { $0 += 1 }
                    return snapshot
                }, onScreenWindowIDsProvider: { [77] }, scanGateEnabled: true,
                uptimeProvider: { [measurements] in measurements.uptime.withLock { $0 } }, frontmostPIDProvider: { nil },
                makeWindowObserver: { AppWindowObserver(pid: $0, makeSession: { _, _ in nil }) })
        }

        func poll(after interval: Double, snapshot: AppTrackerCGWindowSnapshot? = nil) async {
            measurements.uptime.withLock { $0 += interval }
            let sample = CGWindowCapture.timedCapture { snapshot ?? window }
            guard let time = sample.capturedAt else { return XCTFail("Missing capture time") }
            tracker.acceptOnScreenInventory(sample, capturedAt: time)
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
        }
    }

    func testStableFloatingWindowSkipsRedundantPollReadsUntilRevalidation() async {
        let scan = FloatingWindowScan()
        defer { scan.tracker.stop() }
        scan.reader.state.withLock { $0.subrole = kAXFloatingWindowSubrole as String }
        scan.tracker.runAdmissionForTesting(source: "scan", app: scan.app)
        await drainInventory(scan.tracker)
        scan.tracker.runPeriodicReconcileForTesting()
        await drainInventory(scan.tracker)
        let captures = scan.captureCount
        let reads = scan.reader.state.withLock { $0.reads }
        for interval in [0.2, 0.2, 0.4, 1, 2, 5, 5] { await scan.poll(after: interval) }
        XCTAssertEqual(scan.captureCount, captures)
        XCTAssertEqual(scan.reader.state.withLock { $0.reads }, reads)
        XCTAssertTrue(scan.tracker.snapshot.windows.isEmpty)
        scan.reader.state.withLock { $0.subrole = kAXStandardWindowSubrole as String }
        await scan.poll(after: 47)
        XCTAssertEqual(scan.tracker.snapshot.windows.values.first?.cgWindowID, 77)
    }

    func testReusedWindowNumberIsEligibleAfterFloatingWindowLeavesScreen() async {
        let scan = FloatingWindowScan()
        defer { scan.tracker.stop() }
        scan.reader.state.withLock { $0.subrole = kAXFloatingWindowSubrole as String }
        scan.tracker.runAdmissionForTesting(source: "scan", app: scan.app)
        await drainInventory(scan.tracker)
        await scan.poll(after: 0.2)
        let reads = scan.reader.state.withLock { $0.reads }
        await scan.poll(after: 1)
        XCTAssertEqual(scan.reader.state.withLock { $0.reads }, reads)
        await scan.poll(after: 0.2, snapshot: .init(allWindowIDs: [], onScreenWindowIDs: [],
            windowIDsByPID: [:], alphaByWindowID: [:]))
        scan.reader.state.withLock {
            $0.subrole = kAXStandardWindowSubrole as String
            $0.elementPIDOffset = 1
        }
        await scan.poll(after: 0.2)
        XCTAssertEqual(scan.tracker.snapshot.windows.values.first?.cgWindowID, 77)
    }

    func testFirstWindowRetriesAreBoundedUntilTheWindowReappears() async {
        for error: AXError? in [nil, .cannotComplete] {
            let scan = FloatingWindowScan()
            defer { scan.tracker.stop() }
            scan.reader.state.withLock {
                $0.windowID = nil
                $0.readError = error
            }
            scan.tracker.runAdmissionForTesting(source: "scan", app: scan.app)
            await drainInventory(scan.tracker)
            let reads = scan.reader.state.withLock { $0.reads }
            for interval in [0.2, 0.2, 0.4, 1, 2, 5, 5, 60] {
                await scan.poll(after: interval)
            }
            await scan.poll(after: 0.2, snapshot: .failed)
            await scan.poll(after: 0.2)
            XCTAssertEqual(scan.reader.state.withLock { $0.reads }, reads + 5)
            XCTAssertTrue(scan.tracker.snapshot.windows.isEmpty)
            scan.reader.state.withLock {
                $0.windowID = 77
                $0.readError = nil
            }
            await scan.poll(after: 0.2, snapshot: .init(allWindowIDs: [], onScreenWindowIDs: [],
                windowIDsByPID: [:], alphaByWindowID: [:]))
            await scan.poll(after: 0.2)
            XCTAssertEqual(scan.tracker.snapshot.windows.values.first?.cgWindowID, 77)
        }
    }

    func testEmptyOrUnreadObservationCannotSuppressLateWindowDiscovery() async {
        for error: AXError? in [nil, .cannotComplete] {
            let scan = FloatingWindowScan()
            defer { scan.tracker.stop() }
            scan.reader.state.withLock {
                $0.windowID = nil
                $0.readError = error
            }
            scan.tracker.runAdmissionForTesting(source: "scan", app: scan.app)
            await drainInventory(scan.tracker)
            scan.tracker.runPeriodicReconcileForTesting()
            await drainInventory(scan.tracker)
            XCTAssertTrue(scan.tracker.snapshot.windows.isEmpty)
            scan.reader.state.withLock {
                $0.windowID = 77
                $0.readError = nil
            }
            await scan.poll(after: 0.6)
            XCTAssertEqual(scan.tracker.snapshot.windows.values.first?.cgWindowID, 77)
        }
    }
}

extension InventoryLifecycleTests {
    func testOlderPeriodicFloatingReadCannotSuppressAnOnScreenReplacement() async {
        let scan = FloatingWindowScan()
        let gate = LaunchInventoryReadGate()
        defer { gate.open(); scan.tracker.stop() }
        scan.reader.state.withLock { $0.subrole = kAXFloatingWindowSubrole as String }
        scan.tracker.runAdmissionForTesting(source: "scan", app: scan.app)
        await drainInventory(scan.tracker)
        scan.reader.state.withLock { $0.returnGate = gate }
        scan.tracker.runPeriodicReconcileForTesting()
        await waitForFocus { gate.isWaiting }
        XCTAssertTrue(gate.isWaiting)
        let empty = CGWindowCapture.timedCapture {
            AppTrackerCGWindowSnapshot(allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:])
        }
        if let time = empty.capturedAt { scan.tracker.acceptOnScreenInventory(empty, capturedAt: time) }
        scan.reader.state.withLock {
            $0.returnGate = nil
            $0.subrole = kAXStandardWindowSubrole as String
            $0.elementPIDOffset = 1
        }
        gate.open()
        await drainInventory(scan.tracker)
        await scan.poll(after: 0.2)
        XCTAssertEqual(scan.tracker.snapshot.windows.values.first?.cgWindowID, 77)
    }
}
