import ApplicationServices
import CoreGraphics
import Synchronization
import XCTest

@MainActor
final class AppTrackerPeriodicBatchTests: XCTestCase {
    private let pidA: pid_t = 4242
    private let pidB: pid_t = 4343
    private let cgWindowA: CGWindowID = 77
    private let cgWindowB: CGWindowID = 88

    func testPeriodicReadKeepsConfirmedMinimizeWhenKnownWindowFrameIsUnread() async throws {
        try await assertConfirmedMinimizeWithUnreadFrame(subrole: nil)
        try await assertConfirmedMinimizeWithUnreadFrame(subrole: kAXStandardWindowSubrole as String)
    }

    func testPeriodicReadKeepsConfirmedMinimizeWhenCGCaptureFails() async throws {
        try await assertConfirmedMinimizeWithUnreadFrame(subrole: nil, minimizedCG: .failed)
    }

    func testPeriodicReadKeepsConfirmedMinimizeWhenCGOmitsWindow() async throws {
        let emptyCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:]
        )
        try await assertConfirmedMinimizeWithUnreadFrame(subrole: nil, minimizedCG: emptyCG)
    }

    func testPeriodicReadRetainsMinimizedSeatWithExactAXPresenceAndNoCGID() async throws {
        let visible = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([visible])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
            onScreenWindowIDsProvider: { [] })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        let original = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        tracker.minimizeForTesting(pid: pidA, cgWindowID: cgWindowA)

        let minimized = AXWindowSnapshot(pid: pidA, cgWindowID: nil, titleRead: .value("Renamed while minimized"),
            bounds: nil, role: visible.role, subrole: visible.subrole, isMinimized: true,
            isFocusedWindow: false, element: visible.element, isMinimizedRead: true)
        let capture = AppTrackerCGWindowSnapshot(
            allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:])
        reader.setResult(.success([minimized]), for: pidA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: capture)
        await drainInventory(tracker)
        let retained = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        XCTAssertEqual(retained.token, original.token)
        XCTAssertEqual(retained.actionTarget?.id, original.actionTarget?.id)
        XCTAssertEqual(retained.bounds, original.bounds)
        XCTAssertEqual(retained.title, "Renamed while minimized")
        XCTAssertTrue(retained.isMinimized)
        XCTAssertNil(retained.minAbsentSince)
        XCTAssertNil(retained.absentProbe)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.title, retained.title)

        reader.setResult(.success([]), for: pidA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: capture)
        await drainInventory(tracker)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
    }

    func testPeriodicReadRestoresMinimizedSeatWhenExactAXAndVisibleCGAgreeWithoutAXNumber() async throws {
        let element = AXUIElementCreateApplication(pidA)
        let window = AXWindowSnapshot(pid: pidA, cgWindowID: nil, titleRead: .value("Restored"),
            bounds: CGRect(x: 30, y: 40, width: 600, height: 400), role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String, isMinimized: false, isFocusedWindow: false,
            element: element, isMinimizedRead: false)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([window])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(), frontmostPIDProvider: { nil })
        defer { tracker.stop() }
        let target = WindowActionTarget(element: AXElementKey(e: element))
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.actionTarget = target
        app.windowsByID[cgWindowA]?.isMinimized = true
        tracker.installFixtureForTesting(app)
        let parked = AppTrackerCGWindowSnapshot(allWindowIDs: [], onScreenWindowIDs: [],
            windowIDsByPID: [:], alphaByWindowID: [:])
        tracker.runPeriodicBatchForTesting(cgSnapshot: parked)
        await drainInventory(tracker)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.isMinimized, true)

        let visible = AppTrackerCGWindowSnapshot(allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [cgWindowA: 1], parentWindowIDs: [cgWindowA: 0])
        tracker.runPeriodicBatchForTesting(cgSnapshot: visible)
        await drainInventory(tracker)
        let restored = try XCTUnwrap(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")])
        XCTAssertEqual(restored.status, .inactive)
        XCTAssertEqual(restored.title, "Restored")
        XCTAssertEqual(restored.bounds, window.bounds)
        XCTAssertEqual(restored.actionTarget, target)
    }

    func testPeriodicReadRejectsExplicitModalElementsWithoutAnAXWindowNumber() async {
        for subrole in [kAXDialogSubrole, kAXUnknownSubrole] {
            let element = AXUIElementCreateApplication(pidA)
            let modal = AXWindowSnapshot(pid: pidA, cgWindowID: nil, titleRead: .value("Modal"),
                bounds: nil, role: kAXWindowRole as String, subrole: subrole as String,
                isMinimized: true, isFocusedWindow: false, element: element, isMinimizedRead: true,
                isModal: true, isTopLevel: true)
            let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([modal])])
            let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(), frontmostPIDProvider: { nil })
            defer { tracker.stop() }
            var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
            app.windowsByID[cgWindowA]?.actionTarget = WindowActionTarget(element: AXElementKey(e: element))
            app.windowsByID[cgWindowA]?.isMinimized = true
            tracker.installFixtureForTesting(app)
            tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(allWindowIDs: [], onScreenWindowIDs: [],
                windowIDsByPID: [:], alphaByWindowID: [:]))
            await drainInventory(tracker)
            XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA], subrole as String)
        }
    }

    func testPeriodicReadKeepsSeatWhenTheSameAXWindowChangesCGID() async throws {
        let siblingID: CGWindowID = 99
        let initial = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")
        let sibling = makeSnapshot(pid: pidA, cgWindowID: siblingID, title: "Sibling",
            element: AXUIElementCreateApplication(pidB))
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([initial, sibling])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider())
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, siblingID], onScreenWindowIDs: [cgWindowA, siblingID],
            windowIDsByPID: [pidA: [cgWindowA, siblingID]], alphaByWindowID: [:],
            parentWindowIDs: [cgWindowA: 0, siblingID: 0]
        ))
        await drainInventory(tracker)
        let before = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowOrder, [cgWindowA, siblingID])

        let moved = makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Moved window",
            element: AXUIElementCreateApplication(pidA), bounds: CGRect(x: 600, y: 80, width: 500, height: 400))
        XCTAssertTrue(CFEqual(initial.element, moved.element))
        reader.setResult(.success([sibling, moved]), for: pidA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, siblingID], onScreenWindowIDs: [cgWindowB, siblingID],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB, siblingID]], alphaByWindowID: [:],
            parentWindowIDs: [cgWindowA: 0, cgWindowB: 0, siblingID: 0]
        ))
        await drainInventory(tracker)

        let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA))
        XCTAssertEqual(app.windowOrder, [cgWindowB, siblingID])
        XCTAssertNil(app.windowsByID[cgWindowA])
        XCTAssertEqual(app.windowsByID[cgWindowB]?.token, before.token)
        XCTAssertEqual(app.windowsByID[cgWindowB]?.actionTarget?.id, before.actionTarget?.id)
        XCTAssertEqual(app.windowsByID[cgWindowB]?.priorTabWindowNumbers, [])
        XCTAssertEqual(app.windowsByID[cgWindowB]?.bounds, moved.bounds)
        XCTAssertNil(AXElementCache.shared.element(pid: pidA, cgWindowID: cgWindowA))
    }

    func testPeriodicReadDoesNotTransferSeatToAnAmbiguousCGID() async throws {
        let sameElement = makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Previous window")
        let differentElement = makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Different window",
            element: AXUIElementCreateApplication(pidB))
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([sameElement, differentElement])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider())
        defer { tracker.stop() }
        var previous = makeApp(pid: pidA, cgWindowID: cgWindowA)
        let target = WindowActionTarget(element: AXElementKey(e: sameElement.element))
        previous.windowsByID[cgWindowA]?.actionTarget = target
        tracker.installFixtureForTesting(previous)
        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]], alphaByWindowID: [:],
            parentWindowIDs: [cgWindowA: 0, cgWindowB: 0]
        ))
        await drainInventory(tracker)

        let app = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA))
        XCTAssertEqual(app.windowOrder, [cgWindowA, cgWindowB])
        XCTAssertEqual(app.windowsByID[cgWindowA]?.actionTarget?.id, target.id)
        XCTAssertNotEqual(app.windowsByID[cgWindowB]?.actionTarget?.id, target.id)
    }

    func testPeriodicReadPrefersKnownAXElementAmongSameCGCandidates() async throws {
        let initial = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([initial])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider())
        defer { tracker.stop() }
        let capture = cgSnapshot()
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.runPeriodicBatchForTesting(cgSnapshot: capture)
        await drainInventory(tracker)
        let before = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        XCTAssertTrue(before.matchesAXElement(initial.element))

        let alias = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Focused alias",
            element: AXUIElementCreateApplication(pidB))
        for aliasFirst in [true, false] {
            let title = aliasFirst ? "Alias first" : "Alias last"
            let updated = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: title)
            let observations = aliasFirst ? [alias, updated] : [updated, alias]
            reader.setResult(.success(observations), for: pidA)
            tracker.runPeriodicBatchForTesting(cgSnapshot: capture)
            await drainInventory(tracker)

            let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
            XCTAssertEqual(after.token, before.token)
            XCTAssertEqual(after.title, title)
            XCTAssertEqual(after.actionTarget?.id, before.actionTarget?.id)
        }
    }

    private func assertConfirmedMinimizeWithUnreadFrame(
        subrole: String?, minimizedCG: AppTrackerCGWindowSnapshot? = nil
    ) async throws {
        let visible = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([visible])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider())
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [:], parentWindowIDs: [cgWindowA: 0]
        ))
        await drainInventory(tracker)
        let before = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        XCTAssertTrue(before.matchesAXElement(visible.element))

        let minimized = AXWindowSnapshot(pid: pidA, cgWindowID: cgWindowA, titleRead: .unread(.cannotComplete),
            bounds: nil, role: visible.role, subrole: subrole, isMinimized: true,
            isFocusedWindow: false, element: visible.element, isMinimizedRead: true)
        let unknown = AXWindowSnapshot(pid: pidA, cgWindowID: cgWindowB, titleRead: .value("Unknown"),
            bounds: nil, role: visible.role, subrole: nil, isMinimized: true,
            isFocusedWindow: false, element: visible.element, isMinimizedRead: true)
        reader.setResult(.success([minimized, unknown]), for: pidA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: minimizedCG ?? AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]], alphaByWindowID: [:],
            parentWindowIDs: [cgWindowA: 0, cgWindowB: 0]
        ))
        await drainInventory(tracker)

        let after = try XCTUnwrap(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        XCTAssertTrue(after.isMinimized)
        XCTAssertEqual(after.token, before.token)
        XCTAssertEqual(after.bounds, before.bounds)
        XCTAssertEqual(after.title, before.title)
        XCTAssertEqual(after.actionTarget?.id, before.actionTarget?.id)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        let cached = try XCTUnwrap(AXElementCache.shared.element(pid: pidA, cgWindowID: cgWindowA))
        XCTAssertTrue(CFEqual(cached, visible.element))
    }

    func testStalePeriodicCaptureCannotRetireNewOwnerAfterUnreadAX() async {
        await assertNewOwnerSurvivesStalePeriodicCapture(readable: false)
    }

    func testStalePeriodicCaptureRejectsReusedIDAndAppliesOtherAXUpdates() async {
        await assertNewOwnerSurvivesStalePeriodicCapture(readable: true)
    }

    func testStaleFailedPeriodicCaptureCannotOverrideNewerConfirmedOwnership() async {
        await assertNewOwnerSurvivesStalePeriodicCapture(readable: true, captureFailed: true)
    }

    func testOlderPeriodicCaptureCannotRetireAnOwnerUpdatedWithFailedCG() async {
        await assertNewOwnerSurvivesStalePeriodicCapture(readable: true, newerCaptureFailed: true)
    }

    func testStalePeriodicForeignOwnerCannotRemoveASeatConfirmedByNewerCapture() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Updated A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Updated B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        let oldCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidB: [cgWindowA, cgWindowB]], alphaByWindowID: [:]
        )
        tracker.runPeriodicBatchForTesting(cgSnapshot: oldCG)
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.scheduleEventReadForTesting(pid: pidB, source: .titleChanged)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "Updated B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title, "Updated B")

        reader.release()
        await drainInventory(tracker)
        let seat = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]
        XCTAssertEqual(seat?.title, "Updated A")
        XCTAssertEqual(seat?.token, "tabgrp-4242-s1")
    }

    private func assertNewOwnerSurvivesStalePeriodicCapture(
        readable: Bool, captureFailed: Bool = false, newerCaptureFailed: Bool = false
    ) async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Updated A"),
                   makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Stale A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "New B")]
        ], unreadPIDs: readable ? [] : [pidA], returnsAllSnapshots: true)
        let newCG = newerCaptureFailed ? .failed : cgSnapshot()
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { newCG })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        let oldCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]], alphaByWindowID: [:]
        )
        tracker.runPeriodicBatchForTesting(cgSnapshot: captureFailed ? .failed : oldCG)
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.scheduleEventReadForTesting(pid: pidB, source: .titleChanged)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "New B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.pid, pidB)

        reader.release()
        await drainInventory(tracker)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.pid, pidB)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidB)?.windowsByID[cgWindowB]?.title, "New B")
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title,
                       readable ? "Updated A" : "Window")
    }

    func testLaterPIDEventDoesNotWaitForEarlierBlockedPeriodicRead() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Periodic A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Event B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.scheduleEventReadForTesting(pid: pidB, source: .titleChanged)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "Event B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title, "Event B")
        XCTAssertEqual(reader.reads(for: pidB), 1)

        reader.release()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        await waitUntil(timeoutNanoseconds: 100_000_000) { reader.reads(for: self.pidB) > 1 }
        XCTAssertEqual(reader.reads(for: pidB), 1)
    }

    func testQueuedPeriodicReadUsesLatestMutationGenerationAtAdmission() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Periodic A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Latest B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.minimizeForTesting(pid: pidB, cgWindowID: cgWindowB)
        reader.release()
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "Latest B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title, "Latest B")
        XCTAssertEqual(reader.reads(for: pidB), 1)
    }

    func testQueuedPeriodicReadIsNotDuplicatedAcrossBatches() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Periodic A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Periodic B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil(timeoutNanoseconds: 100_000_000) { reader.reads(for: self.pidB) > 0 }
        XCTAssertEqual(reader.reads(for: pidB), 0)
        reader.release()
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "Periodic B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title, "Periodic B")
        XCTAssertEqual(reader.reads(for: pidB), 1)
    }

    func testStoppingBatchDoesNotStartQueuedPIDRead() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Periodic A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Periodic B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.stop()
        reader.release()
        await waitUntil { reader.finishedBlockedRead }
        XCTAssertTrue(reader.finishedBlockedRead)
        await waitUntil(timeoutNanoseconds: 100_000_000) { reader.reads(for: self.pidB) > 0 }
        XCTAssertEqual(reader.reads(for: pidB), 0)
        XCTAssertEqual(tracker.snapshot, .empty)
    }

    func testReplacedQueuedProcessIsNotReadByTheOldBatch() async {
        let reader = SelectivePeriodicReader(blockedPID: pidA, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Periodic A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Old B")]
        ])
        let process = BatchMutableProcessProvider()
        let tracker = AppTracker(reader: reader, processProvider: process,
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)

        tracker.terminateForTesting(pid: pidB)
        process.advanceGeneration()
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        reader.release()
        await waitUntil { reader.finishedBlockedRead }
        XCTAssertTrue(reader.finishedBlockedRead)
        await waitUntil(timeoutNanoseconds: 100_000_000) { reader.reads(for: self.pidB) > 0 }
        XCTAssertEqual(reader.reads(for: pidB), 0)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidB)?.windowsByID[cgWindowB]?.title, "Window")
    }

    func testReadyPIDPublishesAndConsumesItsNextEventWhileAnotherPIDIsBlocked() async {
        let reader = SelectivePeriodicReader(blockedPID: pidB, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Ready A"),
                   makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Follow-up A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Ready B")]
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title == "Ready A" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Ready A")
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pidA))
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidB))

        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title == "Follow-up A" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Follow-up A")
        XCTAssertEqual(reader.reads(for: pidA), 2)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidB))

        reader.release()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidB) }
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title == "Ready B" }
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-88")]?.title, "Ready B")
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Follow-up A")
    }

    func testQueuedTrailingEventCompletesBeforeAnotherPeriodicPIDReturns() async {
        let reader = SelectivePeriodicReader(blockedPID: pidB, results: [
            pidA: [makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Ready A"),
                   makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Queued follow-up A")],
            pidB: [makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Ready B")]
        ], firstReadGatePID: pidA)
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { reader.releaseFirstRead(); reader.release(); tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { reader.isFirstReadBlocked }
        XCTAssertTrue(reader.isFirstReadBlocked)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        reader.releaseFirstRead()
        await waitUntil { reader.isBlocked }
        XCTAssertTrue(reader.isBlocked)
        await waitUntil { tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title == "Queued follow-up A" }

        XCTAssertEqual(reader.reads(for: pidA), 2)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Queued follow-up A")
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pidA))
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidB))
    }

    func testBatchReadsEachTrackedPidOnceAndAppliesResult() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Renamed A")]),
            pidB: .success([makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Renamed B")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidB))

        await waitUntil {
            !tracker.hasPendingEventReadForTesting(pid: self.pidA)
                && !tracker.hasPendingEventReadForTesting(pid: self.pidB)
        }

        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Renamed A")
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidB)?.windowsByID[cgWindowB]?.title, "Renamed B")
    }

    func testInFlightEventReadSuppressesPeriodicBatchForThatPid() async {
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])],
            blocksTimedReads: true
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())

        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)
    }

    func testGenerationBumpMidFlightDiscardsBatchLanding() async {
        let provider = BatchMutableProcessProvider()
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Renamed A")])],
            blocksTimedReads: true
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: provider
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        provider.advanceGeneration()
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.title, "Window")
    }

    func testUnreadBatchRoundLeavesSeatStateUntouched() async {
        let absence = Date(timeIntervalSince1970: 10)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.isMinimized = true
        app.windowsByID[cgWindowA]?.minAbsentSince = absence
        app.shadowTabCgIDs = [91, 92]
        tracker.installFixtureForTesting(app)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        let after = tracker.fixtureAppForTesting(pid: pidA)
        XCTAssertEqual(after?.windowOrder, [cgWindowA])
        XCTAssertEqual(after?.windowsByID[cgWindowA]?.title, "Window")
        XCTAssertEqual(after?.windowsByID[cgWindowA]?.minAbsentSince, absence)
        XCTAssertEqual(after?.shadowTabCgIDs, [91, 92])
        XCTAssertEqual(reader.readCount, 1)
    }


    func testQuiescentPidIsSkippedOnSecondBatch() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pidA))
        await waitUntil(timeoutNanoseconds: 300_000_000) { reader.readCount > 1 }
        XCTAssertEqual(reader.readCount, 1)
    }

    func testMinimizeEventReopensGate() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        tracker.minimizeForTesting(pid: pidA, cgWindowID: cgWindowA)
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testNativeParentChangeReopensGateWithoutAWindowIDChange() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])
        ])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)
        let child = AppTrackerCGWindowSnapshot(allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [cgWindowA: 1], parentWindowIDs: [cgWindowA: 999])
        tracker.runPeriodicBatchForTesting(cgSnapshot: child)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertTrue(tracker.snapshot.windows.isEmpty)
    }

    func testCGSetChangeReopensGate() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        let grown = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB, 99],
            onScreenWindowIDs: [cgWindowA, cgWindowB, 99],
            windowIDsByPID: [pidA: [cgWindowA, 99], pidB: [cgWindowB]],
            alphaByWindowID: [:]
        )
        tracker.runPeriodicBatchForTesting(cgSnapshot: grown)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testAbsenceClockKeepsReadingEveryBatch() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([])])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.isMinimized = true
        app.windowsByID[cgWindowA]?.isFocused = false
        app.windowsByID[cgWindowA]?.minAbsentSince = Date(timeIntervalSince1970: 10)
        tracker.installFixtureForTesting(app)
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testRefreshDueForcesReadAfterMaxSkipInterval() async {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            uptimeProvider: { uptime.value }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        XCTAssertEqual(reader.readCount, 1)

        uptime.value = 1031
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 2)
    }

    func testCannotCompleteSharesBackoffAcrossReadSources() async {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot },
            onScreenWindowIDsProvider: { [id = cgWindowA] in [id] },
            uptimeProvider: { uptime.value }
        )
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)

        uptime.value = 1000.49
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)

        uptime.value = 1000.5
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)

        uptime.value = 1001.49
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)

        uptime.value = 1001.5
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)

        uptime.value = 1003.49
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)

        uptime.value = 1003.5
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 4)

        uptime.value = 1005
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 4)

        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 5)
    }

    func testSuccessfulInventoryResetsTimeoutBackoff() async {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot },
                                 onScreenWindowIDsProvider: { [id = cgWindowA] in [id] },
                                 uptimeProvider: { uptime.value })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        uptime.value = 1000.5
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Recovered")]), for: pidA)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await drainInventory(tracker)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Recovered")

        reader.setResult(.unread(.cannotComplete), for: pidA)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)

        uptime.value = 1001
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 4)
    }

    func testReusedPIDStartsWithoutTheOldProcessTimeoutBackoff() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let process = BatchMutableProcessProvider()
        let tracker = AppTracker(reader: reader, processProvider: process,
                                 cgSnapshotProvider: { [snapshot = cgSnapshot()] in snapshot },
                                 onScreenWindowIDsProvider: { [id = cgWindowA] in [id] },
                                 uptimeProvider: { 1000 })
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)

        tracker.terminateForTesting(pid: pidA)
        process.advanceGeneration()
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Replacement")]), for: pidA)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        await drainInventory(tracker)

        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "Replacement")
    }


    func testFrontmostCacheDrivesActiveHighlightWithoutWorkspaceQuery() {
        let tracker = AppTracker(
            reader: PeriodicBatchReader(resultsByPID: [:]),
            processProvider: BatchFixedProcessProvider()
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.setFrontmostPIDForTesting(pidA)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .active)

        tracker.setFrontmostPIDForTesting(pidB)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .inactive)
    }

    func testPeriodicReconcileRepublishesAfterMissedActivationWithStableWindows() async {
        let snapshot = cgSnapshot()
        let livePID = Mutex(pidA)
        let tracker = AppTracker(
            reader: PeriodicBatchReader(resultsByPID: [
                pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
                pidB: .success([makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Window")])
            ]),
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { snapshot },
            frontmostPIDProvider: { livePID.withLock { $0 } }
        )
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
        tracker.runPeriodicBatchForTesting(cgSnapshot: snapshot)
        await drainInventory(tracker)
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: snapshot.onScreenWindowIDs)
        let first = WindowID(rawValue: "cgw-\(cgWindowA)")
        let second = WindowID(rawValue: "cgw-\(cgWindowB)")
        XCTAssertEqual(tracker.snapshot.windows[first]?.status, .active)
        XCTAssertEqual(tracker.snapshot.windows[second]?.status, .inactive)

        livePID.withLock { $0 = pidB }
        tracker.runPeriodicReconcileForTesting()
        await drainInventory(tracker)

        XCTAssertEqual(tracker.snapshot.windows[first]?.status, .inactive)
        XCTAssertEqual(tracker.snapshot.windows[second]?.status, .active)
    }

    func testFrontmostCacheKillSwitchIgnoresCachedValue() {
        let tracker = AppTracker(
            reader: PeriodicBatchReader(resultsByPID: [:]),
            processProvider: BatchFixedProcessProvider(),
            frontmostCacheEnabled: false
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.setFrontmostPIDForTesting(pidA)
        tracker.rebuildSnapshotForTesting()
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.status, .inactive)
    }


    private func makeCountingTracker(
        usesSnapshotCache: Bool = true,
        probeBox: ProbeBox,
        counters: CGCallCounters,
        uptime: UptimeBox? = nil,
        reader: PeriodicBatchReader? = nil,
        table: SnapshotBox? = nil
    ) -> AppTracker {
        let reader = reader ?? PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]),
        ])
        let snapshot = cgSnapshot()
        let box = uptime
        return AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return table?.value ?? snapshot },
            onScreenWindowIDsProvider: { counters.noteProbe(); return probeBox.value },
            cgSnapshotReuseEnabled: usesSnapshotCache,
            uptimeProvider: { box?.value ?? 1000 },
            frontmostPIDProvider: { [pidA] in pidA }
        )
    }

    func testExplicitFrontmostRefreshReadsInventoryAndReusesOnlyFreshCG() async {
        let counters = CGCallCounters()
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])
        ])
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: [cgWindowA]), counters: counters,
                                          uptime: uptime, reader: reader)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.probes, 1)

        uptime.value = 1000.5
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.probes, 2)

        uptime.value = 1002
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 3)
    }

    func testCoalescedBackgroundEventSurvivesInventoryBackoff() async {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: []), counters: CGCallCounters(),
                                          uptime: uptime, reader: reader)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowCreated)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .windowDestroyed)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        uptime.value = 1000.49
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)
        uptime.value = 1000.5
        tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)
    }

    func testUnreadRealEventSurvivesLaterAbsenceTimerThroughBackoff() async {
        for source in [InventoryReconcileSource.titleChanged, .windowCreated] {
            let uptime = UptimeBox(value: 1000)
            let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)], blocksTimedReads: true)
            let tracker = makeCountingTracker(probeBox: ProbeBox(value: []), counters: CGCallCounters(),
                uptime: uptime, reader: reader)
            defer { reader.releaseOne(); tracker.stop() }
            tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
            tracker.scheduleEventReadForTesting(pid: pidA, source: source)
            await waitUntil { reader.readCount == 1 }
            XCTAssertEqual(reader.readCount, 1)
            tracker.scheduleEventReadForTesting(pid: pidA, source: .absenceProbe)
            reader.setResult(.success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Updated")]), for: pidA)
            reader.releaseOne()
            await drainInventory(tracker)

            XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
            uptime.value = 1000.49
            tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
            XCTAssertEqual(reader.readCount, 1)
            uptime.value = 1000.5
            tracker.runPeriodicBatchForTesting(cgSnapshot: cgSnapshot())
            reader.releaseOne()
            await drainInventory(tracker)
            XCTAssertEqual(reader.readCount, 2, source.rawValue)
            XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-\(cgWindowA)")]?.title, "Updated")
        }
    }

    func testUnreadAbsenceOnlyEventDoesNotBecomeAnInventoryRetry() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: []), counters: CGCallCounters(),
            reader: reader)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.scheduleEventReadForTesting(pid: pidA, source: .absenceProbe)
        await drainInventory(tracker)
        XCTAssertFalse(tracker.hasPendingEventReadForTesting(pid: pidA))
        XCTAssertEqual(reader.readCount, 1)
    }

    func testStoppingAnEventReadPreventsFurtherBoundaryCallsAfterAXReturns() async {
        let capture = cgSnapshot()
        let counters = CGCallCounters()
        let absentProber = CountingInventoryAbsenceProber()
        let visible = makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([visible])], blocksTimedReads: true)
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return capture },
            onScreenWindowIDsProvider: { counters.noteProbe(); return [] },
            absentSeatReleaseEnabled: true, absentSeatProber: absentProber, uptimeProvider: { 1000 })
        defer { reader.releaseOne(); tracker.stop() }
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.absentProbe = AbsentSeatProbeState(nextProbeUptime: 1000)
        tracker.installFixtureForTesting(app)
        tracker.setSubscribedElementForTesting(pid: pidA, cgWindowID: cgWindowA, element: visible.element, instanceID: 1)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .titleChanged)
        await waitUntil { reader.readCount == 1 }
        XCTAssertEqual(reader.readCount, 1)
        let pending = tracker.pendingInventoryWorkForTesting
        XCTAssertEqual(pending.count, 1)
        tracker.stop()
        reader.releaseOne()
        for task in pending { await task.value }
        XCTAssertEqual(absentProber.calls.withLock { $0 }, 0)
        XCTAssertEqual(counters.captures, 0)
        XCTAssertEqual(counters.probes, 0)
    }

    func testStoppingDuringAnAXAbsenceProbePreventsBothSpaceReads() async throws {
        let desktop = BehaviorDesktop()
        let capture = cgSnapshot()
        let gate = DispatchSemaphore(value: 0)
        let entered = Mutex(false)
        let timedOut = Mutex(false)
        desktop.state.withLock {
            $0.readback.beforeRead = { attribute in
                guard attribute == kAXMinimizedAttribute as String else { return }
                entered.withLock { $0 = true }
                if gate.wait(timeout: .now() + 5) == .timedOut { timedOut.withLock { $0 = true } }
            }
        }
        let memberships = Mutex<[CGWindowID]>([])
        let layouts = Mutex(0)
        let prober = LiveAbsentSeatProber(accessibility: desktop, windowSpaceIDs: { id in
            memberships.withLock { $0.append(id) }
            return []
        }, currentSpaceIDs: {
            layouts.withLock { $0 += 1 }
            return [1]
        })
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([])])
        let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { capture }, onScreenWindowIDsProvider: { [] },
            absentSeatReleaseEnabled: true, absentSeatProber: prober, uptimeProvider: { 1000 },
            frontmostPIDProvider: { nil })
        defer { gate.signal(); tracker.stop() }
        var app = makeApp(pid: pidA, cgWindowID: cgWindowA)
        app.windowsByID[cgWindowA]?.absentProbe = AbsentSeatProbeState(nextProbeUptime: 1000)
        tracker.installFixtureForTesting(app)
        let element = try XCTUnwrap(desktop.elements[1001])
        tracker.setSubscribedElementForTesting(pid: pidA, cgWindowID: cgWindowA, element: element, instanceID: 1)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .absenceProbe)
        await waitUntil { entered.withLock { $0 } }
        XCTAssertTrue(entered.withLock { $0 })
        XCTAssertEqual(reader.readCount, 1)
        let pending = tracker.pendingInventoryWorkForTesting
        XCTAssertEqual(pending.count, 1)
        tracker.stop()
        gate.signal()
        for task in pending { await task.value }
        XCTAssertFalse(timedOut.withLock { $0 })
        XCTAssertTrue(memberships.withLock { $0.isEmpty })
        XCTAssertEqual(layouts.withLock { $0 }, 0)
    }

    func testFrontmostRefreshCapturesANewTableWhenOnScreenIDsChange() async {
        let counters = CGCallCounters()
        let probe = ProbeBox(value: [])
        let table = SnapshotBox(value: cgSnapshot())
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "New title")])
        ])
        let tracker = makeCountingTracker(probeBox: probe, counters: counters, reader: reader, table: table)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(tracker.snapshot.windows[WindowID(rawValue: "cgw-77")]?.title, "New title")

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(counters.probes, 2)

        probe.value = [cgWindowA]
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 3)
    }

    func testFailedFrontmostCGCaptureDoesNotPrimeReuse() async {
        let counters = CGCallCounters()
        let table = SnapshotBox(value: .failed)
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])
        ])
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: []), counters: counters,
                                          reader: reader, table: table)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(counters.captures, 1)
        table.value = cgSnapshot()
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(reader.readCount, 2)

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 3)
        XCTAssertEqual(reader.readCount, 3)
    }

    func testFrontmostRefreshProbesOnceAfterAX() async {
        let counters = CGCallCounters()
        let currentID = cgWindowA
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: currentID, title: "Current")])
        ])
        let table = cgSnapshot()
        let tracker = AppTracker(
            reader: reader, processProvider: BatchFixedProcessProvider(), cgSnapshotProvider: { table },
            onScreenWindowIDsProvider: {
                counters.noteProbe()
                return reader.readCount == 0 ? [] : [currentID]
            },
            uptimeProvider: { 1000 }, frontmostPIDProvider: { [pidA] in pidA }
        )
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: currentID))
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(counters.probes, 1)
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.probeIDs, [currentID])
    }

    func testFrontmostRefreshCannotReuseAnEmptyProbeWhenTheNextProbeFails() async {
        let counters = CGCallCounters()
        let probe = ProbeBox(value: [])
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")])
        ])
        let tracker = makeCountingTracker(probeBox: probe, counters: counters, reader: reader)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 2)
        XCTAssertEqual(counters.captures, 1)

        probe.value = nil
        tracker.refreshFrontmostWindow()
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 3)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 3)
    }

    private func runEventRead(_ tracker: AppTracker) async {
        tracker.scheduleEventReadForTesting(pid: pidA, source: .frontmostRefresh)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
    }

    func testPollAlphaRequiresNewerEvidenceFromTheSameOwnerAndKeepsFullSnapshotTime() {
        let start = ContinuousClock.now
        func sample(_ pid: pid_t, _ alpha: Double, _ time: ContinuousClock.Instant) -> AppTrackerCGWindowSnapshot {
            AppTrackerCGWindowSnapshot(allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
                windowIDsByPID: [pid: [cgWindowA]], alphaByWindowID: [cgWindowA: alpha], capturedAt: time)
        }
        let original = sample(pidA, 1, start)
        let later = start + .milliseconds(200)
        XCTAssertEqual(original.updatingAlpha(for: pidA, from: sample(pidB, 0, later)), original)
        XCTAssertEqual(original.updatingAlpha(for: pidA, from: sample(pidA, 0, start)), original)
        XCTAssertEqual(original.updatingAlpha(for: pidA, from: .failed), original)
        let updated = original.updatingAlpha(for: pidA, from: sample(pidA, 0, later))
        XCTAssertEqual(updated.alphaByWindowID[cgWindowA], 0)
        XCTAssertEqual(updated.capturedAt, start)
        XCTAssertEqual(original.alphaByWindowID[cgWindowA], 1)
    }

    func testFocusEventRecoversAfterOnScreenTimeoutsWithoutMorePolling() async throws {
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .unread(.cannotComplete)])
        let ids: Set<CGWindowID> = [cgWindowA, cgWindowB]
        let snapshot = AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids,
            windowIDsByPID: [pidA: ids], alphaByWindowID: [cgWindowA: 1, cgWindowB: 1],
            parentWindowIDs: [cgWindowA: 0, cgWindowB: 0])
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: ids), counters: CGCallCounters(),
            uptime: uptime, reader: reader, table: SnapshotBox(value: snapshot))
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        for elapsed in [0.0, 0.5, 1.5, 3.5, 8.5, 13.5, 60.0] {
            uptime.value = 1000 + elapsed
            let sample = CGWindowCapture.timedCapture { snapshot }
            tracker.acceptOnScreenInventory(sample, capturedAt: try XCTUnwrap(sample.capturedAt))
            await drainInventory(tracker)
        }
        XCTAssertEqual(reader.readCount, 5)
        reader.setResult(.success([
            makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Existing"),
            makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Recovered", element: AXUIElementCreateApplication(pidB))
        ]), for: pidA)
        tracker.scheduleEventReadForTesting(pid: pidA, source: .focusChanged)
        await drainInventory(tracker)
        XCTAssertEqual(reader.readCount, 6)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB]?.title, "Recovered")
    }

    func testVisiblePollOverridesCachedTransparencyWithoutAnotherFullCapture() async throws {
        let counters = CGCallCounters()
        let uptime = UptimeBox(value: 1000)
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([
            makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Existing"),
            makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Opening", element: AXUIElementCreateApplication(pidB))
        ])])
        let ids: Set<CGWindowID> = [cgWindowA, cgWindowB]
        func capture(alpha: Double) -> AppTrackerCGWindowSnapshot {
            AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: ids,
                windowIDsByPID: [pidA: ids], alphaByWindowID: [cgWindowA: 1, cgWindowB: alpha],
                parentWindowIDs: [cgWindowA: 0, cgWindowB: 0], capturedAt: .now)
        }
        let table = SnapshotBox(value: capture(alpha: 0))
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: ids), counters: counters,
                                          uptime: uptime, reader: reader, table: table)
        defer { tracker.stop() }
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)
        await runEventRead(tracker)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(tracker.cgSnapshotCacheForTesting()?.probeIDs, ids)

        uptime.value += 0.173
        let visible = capture(alpha: 1)
        table.value = visible
        tracker.acceptOnScreenInventory(visible, capturedAt: try XCTUnwrap(visible.capturedAt))
        await drainInventory(tracker)
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB]?.title, "Opening")
        XCTAssertEqual(counters.captures, 1)
        XCTAssertEqual(reader.readCount, 2)
        await runEventRead(tracker)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(counters.captures, 1)
    }

    func testQuietSecondEventReadReusesCachedTable() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: [cgWindowA]), counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertNotNil(tracker.cgSnapshotCacheForTesting())
        let capturesAfterFirst = counters.captures

        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst)
    }

    func testProbeChangeForcesFreshCapture() async {
        let counters = CGCallCounters()
        let probeBox = ProbeBox(value: [cgWindowA])
        let tracker = makeCountingTracker(probeBox: probeBox, counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        probeBox.value = [cgWindowA, cgWindowB]
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testEventGenerationBumpForcesFreshCapture() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(probeBox: ProbeBox(value: [cgWindowA]), counters: counters)
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        tracker.bumpCGEventGenerationForTesting()
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testCacheExpiryForcesFreshCapture() async {
        let counters = CGCallCounters()
        let uptime = UptimeBox(value: 1000)
        let tracker = makeCountingTracker(
            probeBox: ProbeBox(value: [cgWindowA]), counters: counters, uptime: uptime
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        let capturesAfterFirst = counters.captures

        uptime.value = 1000 + CGSnapshotReuseDecision.maximumSnapshotReuseAge + 0.1
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
    }

    func testKillSwitchCapturesEveryTimeAndNeverProbes() async {
        let counters = CGCallCounters()
        let tracker = makeCountingTracker(
            usesSnapshotCache: false, probeBox: ProbeBox(value: [cgWindowA]), counters: counters
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        await runEventRead(tracker)
        XCTAssertEqual(counters.captures, 2)
        XCTAssertEqual(counters.probes, 0)
        XCTAssertNil(tracker.cgSnapshotCacheForTesting())
    }

    func testCachedBelowLayerVetoForcesFreshCaptureAndSeatsRaisedWindow() async {
        let counters = CGCallCounters()
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([
                makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window"),
                makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: "Raised"),
            ]),
        ])
        let table = SnapshotBox(value: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [:],
            belowNormalLayerWindowIDs: [cgWindowB]
        ))
        let onScreen: Set<CGWindowID> = [cgWindowA]
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { counters.noteCapture(); return table.value },
            onScreenWindowIDsProvider: { counters.noteProbe(); return onScreen },
            cgSnapshotReuseEnabled: true,
            uptimeProvider: { 1000 }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
        tracker.setObserverActiveForTesting(pid: pidA, active: true)

        await runEventRead(tracker)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        let tokenA = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token
        let capturesAfterFirst = counters.captures

        table.value = AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA, cgWindowB]], alphaByWindowID: [:]
        )
        await runEventRead(tracker)

        XCTAssertEqual(counters.captures, capturesAfterFirst + 1)
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token, tokenA)
    }

    func testCachedChildCannotRetireARootWhenPublishedWindowsAreMissing() async {
        for readable in [false, true] {
            let counters = CGCallCounters()
            let uptime = UptimeBox(value: 1000)
            let reader = PeriodicBatchReader(resultsByPID: [
                pidA: readable ? .success([makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window")]) : .unread(.failure),
                pidB: .success([makeSnapshot(pid: pidB, cgWindowID: cgWindowB, title: "Window")])
            ])
            let table = SnapshotBox(value: AppTrackerCGWindowSnapshot(
                allWindowIDs: [cgWindowA, cgWindowB], onScreenWindowIDs: [cgWindowA, cgWindowB],
                windowIDsByPID: [pidA: [cgWindowA], pidB: [cgWindowB]], alphaByWindowID: [:],
                parentWindowIDs: [cgWindowA: cgWindowB, cgWindowB: 0]))
            let child = table.value
            let onScreen: Set<CGWindowID> = [cgWindowA, cgWindowB]
            let tracker = AppTracker(reader: reader, processProvider: BatchFixedProcessProvider(),
                cgSnapshotProvider: { counters.noteCapture(); return table.value },
                onScreenWindowIDsProvider: { counters.noteProbe(); return onScreen },
                cgSnapshotReuseEnabled: true, uptimeProvider: { uptime.value })
            defer { tracker.stop() }
            tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))
            tracker.installFixtureForTesting(makeApp(pid: pidB, cgWindowID: cgWindowB))
            tracker.setObserverActiveForTesting(pid: pidA, active: true)
            tracker.setObserverActiveForTesting(pid: pidB, active: true)
            tracker.scheduleEventReadForTesting(pid: pidB, source: .frontmostRefresh)
            await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidB) }
            XCTAssertEqual(counters.captures, 1)
            let token = tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token
            table.value = AppTrackerCGWindowSnapshot(allWindowIDs: onScreen, onScreenWindowIDs: onScreen,
                windowIDsByPID: [pidA: [cgWindowA], pidB: [cgWindowB]], alphaByWindowID: [:],
                parentWindowIDs: [cgWindowA: 0, cgWindowB: 0])
            await runEventRead(tracker)
            XCTAssertEqual(counters.captures, 2, "readable=\(readable)")
            XCTAssertEqual(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA]?.token, token)
            table.value = child
            await runEventRead(tracker)
            XCTAssertEqual(counters.captures, 2)
            XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
            uptime.value = 1000 + CGSnapshotReuseDecision.maximumSnapshotReuseAge + 0.1
            await runEventRead(tracker)
            XCTAssertEqual(counters.captures, 3)
            XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
        }
    }

    func testFailedCaptureSeatsDesktopLayerWindowUntilNextSuccessfulRound() async {
        let reader = PeriodicBatchReader(resultsByPID: [
            pidA: .success([
                makeSnapshot(pid: pidA, cgWindowID: cgWindowA, title: "Window"),
                makeSnapshot(pid: pidA, cgWindowID: cgWindowB, title: ""),
            ]),
        ])
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider()
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.runPeriodicBatchForTesting(cgSnapshot: .failed)
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])

        tracker.runPeriodicBatchForTesting(cgSnapshot: AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA], onScreenWindowIDs: [cgWindowA],
            windowIDsByPID: [pidA: [cgWindowA]], alphaByWindowID: [:],
            belowNormalLayerWindowIDs: [cgWindowB]
        ))
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowB])
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
    }


    func testWindowDestroyedUsesTimedBackgroundReadNeverUntimedMainActorRead() async {
        let reader = PeriodicBatchReader(resultsByPID: [pidA: .success([])])
        let emptyCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [], onScreenWindowIDs: [], windowIDsByPID: [:], alphaByWindowID: [:]
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { emptyCG }
        )
        tracker.installFixtureForTesting(makeApp(pid: pidA, cgWindowID: cgWindowA))

        tracker.destroyForTesting(pid: pidA, cgWindowID: cgWindowA)

        XCTAssertEqual(reader.untimedReadCount, 0, "Destruction handling must avoid untimed AX reads on the main actor")
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }
        XCTAssertEqual(reader.readCount, 1)
        XCTAssertEqual(reader.untimedReadCount, 0)
        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[cgWindowA])
    }

    func testMinimizeDuringDestroyFollowUpReadStillReconcilesTheDestroy() async {
        let hidden: CGWindowID = 91
        let minimized: CGWindowID = 92
        let reader = PeriodicBatchReader(
            resultsByPID: [pidA: .success([makeSnapshot(pid: pidA, cgWindowID: minimized, title: "Other")])],
            blocksTimedReads: true
        )
        let bothInCG = AppTrackerCGWindowSnapshot(
            allWindowIDs: [hidden, minimized],
            onScreenWindowIDs: [minimized],
            windowIDsByPID: [pidA: [hidden, minimized]],
            alphaByWindowID: [:]
        )
        let tracker = AppTracker(
            reader: reader,
            processProvider: BatchFixedProcessProvider(),
            cgSnapshotProvider: { bothInCG }
        )
        var app = makeApp(pid: pidA, cgWindowID: hidden)
        app.windowsByID[minimized] = WindowEntry(
            cgWindowID: minimized, token: "tabgrp-\(pidA)-s2", title: "Other",
            bounds: CGRect(x: 10, y: 20, width: 500, height: 400),
            isMinimized: false, isFocused: false, everSeenVisible: true
        )
        app.windowOrder.append(minimized)
        tracker.installFixtureForTesting(app)

        tracker.destroyForTesting(pid: pidA, cgWindowID: hidden)
        XCTAssertTrue(tracker.hasPendingEventReadForTesting(pid: pidA))
        tracker.minimizeForTesting(pid: pidA, cgWindowID: minimized)

        reader.releaseOne()
        await waitUntil { reader.readCount == 2 }
        reader.releaseOne()
        await waitUntil { !tracker.hasPendingEventReadForTesting(pid: self.pidA) }

        XCTAssertNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[hidden])
        XCTAssertNotNil(tracker.fixtureAppForTesting(pid: pidA)?.windowsByID[minimized])
    }

    private func cgSnapshot() -> AppTrackerCGWindowSnapshot {
        AppTrackerCGWindowSnapshot(
            allWindowIDs: [cgWindowA, cgWindowB],
            onScreenWindowIDs: [cgWindowA, cgWindowB],
            windowIDsByPID: [pidA: [cgWindowA], pidB: [cgWindowB]],
            alphaByWindowID: [:]
        )
    }

    private func makeApp(pid: pid_t, cgWindowID: CGWindowID) -> AppEntry {
        let seat = WindowEntry(
            cgWindowID: cgWindowID,
            token: "tabgrp-\(pid)-s1",
            title: "Window",
            bounds: CGRect(x: 10, y: 20, width: 500, height: 400),
            isMinimized: false,
            isFocused: true,
            everSeenVisible: true
        )
        return AppEntry(
            pid: pid,
            bundleIdentifier: "com.example.fixture\(pid)",
            appName: "Fixture\(pid)",
            activationPolicy: .regular,
            executablePath: "/Applications/Fixture.app",
            windowsByID: [cgWindowID: seat],
            windowOrder: [cgWindowID],
            isHidden: false
        )
    }

    private func makeSnapshot(
        pid: pid_t, cgWindowID: CGWindowID, title: String, element: AXUIElement? = nil,
        bounds: CGRect = CGRect(x: 10, y: 20, width: 500, height: 400)
    ) -> AXWindowSnapshot {
        AXWindowSnapshot(
            pid: pid,
            cgWindowID: cgWindowID,
            titleRead: .value(title),
            bounds: bounds,
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isMinimized: false,
            isFocusedWindow: true,
            element: element ?? AXUIElementCreateApplication(pid)
        )
    }

    private func waitUntil(
        timeoutNanoseconds: UInt64 = 2_000_000_000,
        _ condition: @escaping @MainActor () -> Bool
    ) async {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition(), DispatchTime.now().uptimeNanoseconds - start < timeoutNanoseconds {
            try? await Task.sleep(nanoseconds: 1_000_000)
        }
    }

    private func drainInventory(_ tracker: AppTracker) async {
        while !tracker.pendingInventoryWorkForTesting.isEmpty {
            for task in tracker.pendingInventoryWorkForTesting { await task.value }
        }
    }
}

private final class SelectivePeriodicReader: AppTrackerWindowReading {
    private let state = Mutex(State())
    private let semaphore = DispatchSemaphore(value: 0)
    private let blockedPID: pid_t
    private let firstReadGatePID: pid_t?
    private let firstReadSemaphore = DispatchSemaphore(value: 0)
    private let results: [pid_t: [AXWindowSnapshot]]
    private let unreadPIDs: Set<pid_t>
    private let returnsAllSnapshots: Bool
    private struct State {
        var counts: [pid_t: Int] = [:]
        var blocked = false
        var finishedBlocked = false
        var firstReadBlocked = false
    }

    init(blockedPID: pid_t, results: [pid_t: [AXWindowSnapshot]], firstReadGatePID: pid_t? = nil,
         unreadPIDs: Set<pid_t> = [], returnsAllSnapshots: Bool = false) {
        self.blockedPID = blockedPID
        self.results = results
        self.firstReadGatePID = firstReadGatePID
        self.unreadPIDs = unreadPIDs
        self.returnsAllSnapshots = returnsAllSnapshots
    }

    var isBlocked: Bool { state.withLock { $0.blocked } }
    var finishedBlockedRead: Bool { state.withLock { $0.finishedBlocked } }
    var isFirstReadBlocked: Bool { state.withLock { $0.firstReadBlocked } }
    func reads(for pid: pid_t) -> Int { state.withLock { $0.counts[pid, default: 0] } }
    func release() { semaphore.signal() }
    func releaseFirstRead() { firstReadSemaphore.signal() }
    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult { .success([]) }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        let count = state.withLock { state in
            state.counts[pid, default: 0] += 1
            let count = state.counts[pid, default: 0]
            if pid == blockedPID { state.blocked = true }
            if pid == firstReadGatePID && count == 1 { state.firstReadBlocked = true }
            return count
        }
        if pid == firstReadGatePID && count == 1 { firstReadSemaphore.wait() }
        if pid == blockedPID {
            semaphore.wait()
            state.withLock { $0.finishedBlocked = true }
        }
        if unreadPIDs.contains(pid) { return .unread(.cannotComplete) }
        guard let snapshots = results[pid], !snapshots.isEmpty else { return .success([]) }
        if returnsAllSnapshots { return .success(snapshots) }
        return .success([snapshots[min(count - 1, snapshots.count - 1)]])
    }
}

private final class PeriodicBatchReader: AppTrackerWindowReading {
    private struct State {
        var count = 0
        var untimedCount = 0
        var resultsByPID: [pid_t: AXWindowReadResult]
    }

    private let state: Mutex<State>
    private let semaphore = DispatchSemaphore(value: 0)
    private let blocksTimedReads: Bool

    init(resultsByPID: [pid_t: AXWindowReadResult], blocksTimedReads: Bool = false) {
        state = Mutex(State(resultsByPID: resultsByPID))
        self.blocksTimedReads = blocksTimedReads
    }

    var readCount: Int { state.withLock { $0.count } }
    var untimedReadCount: Int { state.withLock { $0.untimedCount } }

    func releaseOne() { semaphore.signal() }

    func setResult(_ result: AXWindowReadResult, for pid: pid_t) {
        state.withLock { $0.resultsByPID[pid] = result }
    }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] { [] }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult {
        state.withLock {
            $0.untimedCount += 1
            return $0.resultsByPID[pid] ?? .unread(.cannotComplete)
        }
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        let result = state.withLock {
            $0.count += 1
            return $0.resultsByPID[pid] ?? .unread(.cannotComplete)
        }
        if blocksTimedReads { semaphore.wait() }
        return result
    }
}

private final class CGCallCounters: Sendable {
    private let captureCount = Mutex(0)
    private let probeCount = Mutex(0)

    func noteCapture() { captureCount.withLock { $0 += 1 } }
    func noteProbe() { probeCount.withLock { $0 += 1 } }

    var captures: Int { captureCount.withLock { $0 } }
    var probes: Int { probeCount.withLock { $0 } }
}

private final class CountingInventoryAbsenceProber: AbsentSeatProbing {
    let calls = Mutex(0)

    func probe(_ request: AbsentSeatProbeRequest, messagingTimeout: TimeInterval,
               cancellation: OperationCancellation) -> AbsentSeatProbeEvidence? {
        calls.withLock { $0 += 1 }
        return AbsentSeatProbeEvidence(request: request, element: .dead, windowSpaceIDs: nil, currentSpaceIDs: nil)
    }
}

private typealias ProbeBox = LockedValue<Set<CGWindowID>?>
private typealias SnapshotBox = LockedValue<AppTrackerCGWindowSnapshot>
private typealias UptimeBox = LockedValue<TimeInterval>

private final class LockedValue<Value: Sendable>: Sendable {
    private let storage: Mutex<Value>

    init(value: Value) { storage = Mutex(value) }

    var value: Value {
        get { storage.withLock { $0 } }
        set { storage.withLock { $0 = newValue } }
    }
}

private struct BatchFixedProcessProvider: AppTrackerProcessProviding {
    func isAlive(pid: pid_t) -> Bool { true }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        ScanAdmissionDecision.ProcessIdentity(pid: pid, startTimeSec: 1, startTimeUsec: 2, bundleID: bundleID)
    }
}

private final class BatchMutableProcessProvider: AppTrackerProcessProviding {
    private let generation = Mutex<Int64>(1)

    func advanceGeneration() {
        generation.withLock { $0 += 1 }
    }

    func isAlive(pid: pid_t) -> Bool { true }

    func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        let current = generation.withLock { $0 }
        return ScanAdmissionDecision.ProcessIdentity(
            pid: pid,
            startTimeSec: current,
            startTimeUsec: 0,
            bundleID: bundleID
        )
    }
}
