import CoreGraphics
import Synchronization
import XCTest

final class CGWindowSnapshotTests: XCTestCase {
    func testVisibilityRequiresCFBooleanAndPreservesMissingValues() throws {
        let key = kCGWindowIsOnscreen as String
        let rows: [[String: NSNumber]] = [[key: 1], [key: 0], [key: true], [key: false], [:]]
        let values = try XCTUnwrap(WindowDescription.decode(rows as CFArray))
        XCTAssertEqual(values.map(\.isOnScreen), [false, false, true, false, nil])
    }

    func testWindowFieldsRejectBooleansAndOutOfRangeNumbers() throws {
        let row: [String: NSNumber] = [
            kCGWindowNumber as String: true,
            kCGWindowOwnerPID as String: NSNumber(value: Int64.max),
            kCGWindowLayer as String: false,
            kCGWindowAlpha as String: true
        ]
        let decoded = try XCTUnwrap(WindowDescription.decode([row] as CFArray)?.first)
        XCTAssertNil(decoded.id)
        XCTAssertNil(decoded.ownerPID)
        XCTAssertNil(decoded.layer)
        XCTAssertNil(decoded.alpha)
        XCTAssertNil(WindowDescription.decode(["invalid"] as CFArray))
        XCTAssertEqual(WindowDescription.decode([] as CFArray)?.count, 0)
    }

    func testHeightCaptureProjectsOnlyEligibleRowsInOrder() {
        let display = heightDisplay(x: 0, uuid: "left")
        let context = WindowHeightFallbackContext(epoch: 1, displays: [display], desktopIDs: ["left": 1])
        let aligned = CGRect(x: 80, y: 39, width: 700, height: 1130)
        let shifted = CGRect(x: 80, y: 71, width: 700, height: 1098)
        let contact = CGRect(x: 80, y: 39, width: 700, height: 1098)
        let nearMiss = aligned.offsetBy(dx: 0, dy: 0.25)
        let sample = [
            heightRow(1001, frame: shifted, layer: 2),
            heightRow(1002, frame: contact),
            heightRow(-1, frame: aligned),
            heightRow(0, frame: aligned),
            heightRow(11, frame: aligned, pid: 500),
            heightRow(12, frame: aligned, pid: -1),
            heightRow(13, frame: aligned, pid: Int(Int32.max) + 1),
            heightRow(14, frame: aligned, alpha: 0),
            heightRow(15, frame: aligned, layer: -1),
            heightRow(16, frame: nil),
            heightRow(17, frame: contact),
            heightRow(18, frame: nearMiss),
            heightRow(1002, frame: aligned, alpha: nil, layer: nil)
        ]

        let matches = OnScreenWindowSnapshot.parse(sample as CFArray).map { context.heightScanMatches(in: $0, ownPID: 500) }

        XCTAssertEqual(matches?.map { $0.row.windowID }, [1001, UInt32.max, 1002])
        XCTAssertEqual(matches?.map { $0.row.bounds }, [shifted, aligned, aligned])
        XCTAssertEqual(matches?.map { $0.display }, [display, display, display])
        XCTAssertEqual(matches?.first?.row.layer, 2)
        XCTAssertNil(matches?.last?.row.layer)
    }

    func testHeightCaptureDistinguishesFailedMalformedAndEmptySamples() {
        let aligned = CGRect(x: 80, y: 39, width: 700, height: 1130)
        let valid = heightRow(1001, frame: aligned)
        let invalid = heightRow(1001, frame: aligned)
        invalid[NSNumber(value: 1)] = "unexpected key"

        for sample in [nil, [valid, "invalid"] as NSArray as CFArray, [valid, invalid] as NSArray as CFArray] {
            XCTAssertNil(OnScreenWindowSnapshot.parse(sample))
        }
        XCTAssertEqual(OnScreenWindowSnapshot.parse([] as CFArray)?.windows.count, 0)
    }

    func testHeightCaptureRejectsDominantUnconfirmedDisplay() {
        let left = heightDisplay(x: 0, uuid: "left")
        let right = heightDisplay(x: 1800, uuid: "right")
        let frame = CGRect(x: 1700, y: 39, width: 700, height: 1130)
        let sample = [heightRow(1001, frame: frame)] as CFArray
        let eligible = WindowHeightFallbackContext(epoch: 1, displays: [left, right], desktopIDs: ["left": 1, "right": 2])
        let unconfirmed = WindowHeightFallbackContext(epoch: 1, displays: [left, right], desktopIDs: ["left": 1])

        XCTAssertEqual(OnScreenWindowSnapshot.parse(sample).flatMap { eligible.heightScanMatches(in: $0, ownPID: 500).first?.display }, right)
        XCTAssertEqual(OnScreenWindowSnapshot.parse(sample).map { unconfirmed.heightScanMatches(in: $0, ownPID: 500).count }, 0)
    }

    private func heightDisplay(x: CGFloat, uuid: String) -> WindowAdjustmentDisplay {
        WindowAdjustmentDisplay(
            frame: CGRect(x: x, y: 0, width: 1800, height: 1169),
            visibleFrame: CGRect(x: x, y: 39, width: 1800, height: 1130),
            panelFrame: CGRect(x: x, y: 1137, width: 1800, height: 32), displayUUID: uuid
        )
    }

    private func heightRow(_ id: Int, frame: CGRect?, pid: Int = 100, alpha: Double? = 1, layer: Int? = 0) -> NSMutableDictionary {
        let row = NSMutableDictionary()
        row[kCGWindowNumber] = id
        row[kCGWindowOwnerPID] = pid
        if let frame { row[kCGWindowBounds] = frame.dictionaryRepresentation }
        else { row[kCGWindowBounds] = "invalid" }
        row[kCGWindowAlpha] = alpha
        row[kCGWindowLayer] = layer
        return row
    }

    func testSignedWindowNumberPreservesTheNativeBitPattern() throws {
        let normal = try windowInfo(id: Int(Int32.min), layer: 0, isOnScreen: true, pid: 100)
        let lower = try windowInfo(id: Int(Int32.min) + 1, layer: -1, isOnScreen: true, pid: 200)
        let invalid = try windowInfo(id: Int(UInt32.max) + 1, layer: 0, isOnScreen: true, pid: 100)
        let snapshot = AppTrackerCGWindowSnapshot.parse([normal, lower, invalid])
        XCTAssertEqual(snapshot.allWindowIDs, [0x80000000])
        XCTAssertEqual(snapshot.windowIDsByPID[100], [0x80000000])
        XCTAssertEqual(snapshot.belowNormalLayerWindowIDs, [0x80000001])
    }

    func testNativeRootEvidenceRequiresSameOwnerNormalLayerAndKnownParent() throws {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
            try windowInfo(id: 12, layer: 0, isOnScreen: true, pid: 100),
            try windowInfo(id: 13, layer: 0, isOnScreen: true, pid: 100),
            try windowInfo(id: 14, layer: 3, isOnScreen: true, pid: 100)
        ], parentWindowIDs: [11: 0, 12: 11, 14: 0, 99: 0])
        XCTAssertTrue(snapshot.isNormalRoot(windowID: 11, pid: 100))
        XCTAssertFalse(snapshot.isNormalRoot(windowID: 11, pid: 200))
        XCTAssertFalse(snapshot.isNormalRoot(windowID: 12, pid: 100))
        XCTAssertFalse(snapshot.isNormalRoot(windowID: 13, pid: 100))
        XCTAssertFalse(snapshot.isNormalRoot(windowID: 14, pid: 100))
        XCTAssertEqual(snapshot.parentWindowIDs, [11: 0, 12: 11])
        XCTAssertFalse(AppTrackerCGWindowSnapshot.failed.isNormalRoot(windowID: 11, pid: 100))
    }

    func testParseSeparatesAllAndOnScreenLayerZeroWindows() throws {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
            try windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100),
            try windowInfo(id: 13, layer: 1, isOnScreen: true, pid: 100),
        ])

        XCTAssertEqual(snapshot.allWindowIDs, [11, 12])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11])
    }

    func testParseGroupsLayerZeroWindowsByOwnerPID() throws {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
            try windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100),
            try windowInfo(id: 21, layer: 0, isOnScreen: false, pid: 200),
            try windowInfo(id: 22, layer: 1, isOnScreen: true, pid: 200),
            try windowInfo(id: 31, layer: 0, isOnScreen: false, pid: nil),
        ])

        XCTAssertEqual(snapshot.windowIDsByPID[100], [11, 12])
        XCTAssertEqual(snapshot.windowIDsByPID[200], [21])
        XCTAssertEqual(snapshot.allWindowIDs, [11, 12, 21, 31])
    }

    func testParseCapturesAlphaByLayerZeroWindowID() throws {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, alpha: 1),
            try windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100, alpha: 0),
            try windowInfo(id: 13, layer: 0, isOnScreen: false, pid: 100, alpha: nil),
            try windowInfo(id: 14, layer: 1, isOnScreen: true, pid: 100, alpha: 0.5),
        ])

        XCTAssertEqual(snapshot.alphaByWindowID, [11: 1, 12: 0])
    }

    func testParseCapturesBoundsByLayerZeroWindowID() throws {
        let rect = CGRect(x: 1200, y: 40, width: 800, height: 600)
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, bounds: rect),
            try windowInfo(id: 12, layer: 0, isOnScreen: false, pid: 100, bounds: nil),
            try windowInfo(id: 13, layer: 1, isOnScreen: true, pid: 100, bounds: rect),
        ])

        XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
        XCTAssertTrue(AppTrackerCGWindowSnapshot.failed.boundsByWindowID.isEmpty)
    }

    func testParseTreatsMissingOnScreenFlagAsNotOnScreen() throws {
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 21, layer: 0, isOnScreen: nil, pid: 100),
        ])

        XCTAssertEqual(snapshot.allWindowIDs, [21])
        XCTAssertTrue(snapshot.onScreenWindowIDs.isEmpty)
    }

    func testExactCaptureUsesExplicitVisibilityWithoutAnOnScreenList() throws {
        let rect = CGRect(x: 1200, y: 40, width: 800, height: 600)
        let current = try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, bounds: rect)
        for flag in [false, true] {
            let exact = try windowInfo(id: 11, layer: 0, isOnScreen: flag, pid: 100, bounds: rect)
            let system = ExactSnapshotSystem(descriptions: [exact], onScreenDescriptions: [current])
            let snapshot = AppTrackerCGWindowSnapshot.capture(windowID: 11, system: system)
            XCTAssertEqual(snapshot.onScreenWindowIDs, flag ? [11] : [])
            XCTAssertEqual(snapshot.ownerPIDByWindowID, [11: 100])
            XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
            XCTAssertEqual(system.onScreenRequests.withLock { $0 }, 0)
        }
    }

    func testExactCaptureUsesTheMatchingOnScreenRecordWhenVisibilityIsOmitted() throws {
        let oldBounds = CGRect(x: 120, y: 40, width: 800, height: 600)
        let newBounds = CGRect(x: 1200, y: 40, width: 800, height: 600)
        let old = try windowInfo(id: 11, layer: 0, isOnScreen: nil, pid: 100, alpha: 0.5, bounds: oldBounds)
        let unrelated = try windowInfo(id: 22, layer: 0, isOnScreen: nil, pid: 100, bounds: oldBounds)
        let current = try windowInfo(id: 11, layer: 0, isOnScreen: nil, pid: 100, alpha: 1, bounds: newBounds)
        let system = ExactSnapshotSystem(descriptions: [old], onScreenDescriptions: [unrelated, current])

        let snapshot = AppTrackerCGWindowSnapshot.capture(windowID: 11, system: system)

        XCTAssertEqual(system.onScreenRequests.withLock { $0 }, 1)
        XCTAssertEqual(snapshot.allWindowIDs, [11])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11])
        XCTAssertEqual(snapshot.ownerPIDByWindowID, [11: 100])
        XCTAssertEqual(snapshot.boundsByWindowID, [11: newBounds])
        XCTAssertEqual(snapshot.alphaByWindowID, [11: 1])
    }

    func testExactCaptureDoesNotConfirmAbsentReusedOrIneligibleOnScreenRecords() throws {
        let bounds = CGRect(x: 1200, y: 40, width: 800, height: 600)
        let old = try windowInfo(id: 11, layer: 0, isOnScreen: nil, pid: 100, bounds: bounds)
        let current = try windowInfo(id: 11, layer: 0, isOnScreen: nil, pid: 100, bounds: bounds)
        let reused = try windowInfo(id: 11, layer: 0, isOnScreen: nil, pid: 200, bounds: bounds)
        let candidates: [[WindowDescription]?] = [
            nil,
            [],
            [try windowInfo(id: 22, layer: 0, isOnScreen: nil, pid: 100, bounds: bounds)],
            [reused],
            [current, reused],
            [try windowInfo(id: 11, layer: 1, isOnScreen: nil, pid: 100, bounds: bounds)],
            [try windowInfo(id: 11, layer: 0, isOnScreen: false, pid: 100, bounds: bounds)],
        ]
        for records in candidates {
            let system = ExactSnapshotSystem(descriptions: [old], onScreenDescriptions: records)

            let snapshot = AppTrackerCGWindowSnapshot.capture(windowID: 11, system: system)

            XCTAssertEqual(system.onScreenRequests.withLock { $0 }, 1)
            XCTAssertTrue(snapshot.onScreenWindowIDs.isEmpty)
        }
    }

    func testParseIgnoresMalformedEntriesAndHandlesEmptyInput() throws {
        let malformed: [NSDictionary] = [
            [kCGWindowLayer as String: 0],
            [kCGWindowNumber as String: 31],
            [kCGWindowLayer as String: "0", kCGWindowNumber as String: 32],
        ]

        let empty = AppTrackerCGWindowSnapshot(
            allWindowIDs: [],
            onScreenWindowIDs: [],
            windowIDsByPID: [:],
            alphaByWindowID: [:]
        )
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse(try XCTUnwrap(WindowDescription.decode(malformed as CFArray))), empty)
        XCTAssertEqual(AppTrackerCGWindowSnapshot.parse([]), empty)
    }

    func testParseNeverMarksCaptureFailed() throws {
        XCTAssertFalse(AppTrackerCGWindowSnapshot.parse([]).captureFailed)
        XCTAssertFalse(AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100),
        ]).captureFailed)
    }

    func testFailedFactoryIsEmptyAndMarksCaptureFailed() {
        let failed = AppTrackerCGWindowSnapshot.failed
        XCTAssertTrue(failed.captureFailed)
        XCTAssertTrue(failed.allWindowIDs.isEmpty)
        XCTAssertTrue(failed.onScreenWindowIDs.isEmpty)
        XCTAssertTrue(failed.windowIDsByPID.isEmpty)
        XCTAssertTrue(failed.alphaByWindowID.isEmpty)
    }

    func testParseCollectsBelowNormalLayerWindowIDsSeparately() throws {
        let rect = CGRect(x: 16, y: 30, width: 344, height: 359)
        let snapshot = AppTrackerCGWindowSnapshot.parse([
            try windowInfo(id: 11, layer: 0, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
            try windowInfo(id: 12, layer: -20, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
            try windowInfo(id: 13, layer: 3, isOnScreen: true, pid: 100, alpha: 1, bounds: rect),
        ])

        XCTAssertEqual(snapshot.belowNormalLayerWindowIDs, [12])
        XCTAssertEqual(snapshot.allWindowIDs, [11])
        XCTAssertEqual(snapshot.onScreenWindowIDs, [11])
        XCTAssertEqual(snapshot.windowIDsByPID, [100: [11]])
        XCTAssertEqual(snapshot.alphaByWindowID, [11: 1])
        XCTAssertEqual(snapshot.boundsByWindowID, [11: rect])
        XCTAssertTrue(AppTrackerCGWindowSnapshot.failed.belowNormalLayerWindowIDs.isEmpty)
    }

    func testFailedDiffersFromGenuinelyEmptyCapture() {
        XCTAssertNotEqual(AppTrackerCGWindowSnapshot.failed, AppTrackerCGWindowSnapshot.parse([]))
    }

    private func windowInfo(
        id: Int,
        layer: Int,
        isOnScreen: Bool?,
        pid: Int?,
        alpha: Double? = nil,
        bounds: CGRect? = nil
    ) throws -> WindowDescription {
        let row = NSMutableDictionary()
        row[kCGWindowNumber] = id
        row[kCGWindowLayer] = layer
        row[kCGWindowIsOnscreen] = isOnScreen
        row[kCGWindowOwnerPID] = pid
        row[kCGWindowAlpha] = alpha
        row[kCGWindowBounds] = bounds?.dictionaryRepresentation
        return try XCTUnwrap(WindowDescription.decode([row] as CFArray)?.first)
    }
}

private final class ExactSnapshotSystem: WindowSystemAccess {
    func frontmostPID() -> pid_t? { nil }
    let descriptions: [WindowDescription]
    let onScreenDescriptions: [WindowDescription]?
    let onScreenRequests = Mutex(0)

    init(descriptions: [WindowDescription], onScreenDescriptions: [WindowDescription]?) {
        self.descriptions = descriptions
        self.onScreenDescriptions = onScreenDescriptions
    }

    func generation(_ pid: pid_t) -> ProcessGeneration? { nil }
    func app(_ pid: pid_t) -> WindowApplicationState? { nil }
    func activate(_ pid: pid_t) -> Bool { false }
    func unhide(_ pid: pid_t) {}
    func terminate(_ pid: pid_t, generation: ProcessGeneration, origin: ApplicationOrigin?) -> Bool { false }
    func windowInfo(_ options: CGWindowListOption, _ relative: CGWindowID) -> [WindowDescription]? {
        onScreenRequests.withLock { $0 += 1 }
        guard options == [.optionOnScreenOnly, .excludeDesktopElements], relative == kCGNullWindowID else { return nil }
        return onScreenDescriptions
    }

    func windowDescriptions(for ids: [CGWindowID]) -> [WindowDescription]? { ids == [11] ? descriptions : [] }
}
