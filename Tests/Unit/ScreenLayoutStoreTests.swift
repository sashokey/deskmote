import Combine
import CoreGraphics
import XCTest
@testable import DeskMote

@MainActor
final class DisplayTopologyStoreTests: XCTestCase {
    func testApplyPublishesUpdatedAttributionTable() {
        let initial = snapshot(uuid: "A", physicalCount: 1)
        let updated = snapshot(uuid: "B", physicalCount: 2)
        let store = DisplayTopologyStore(initialSnapshot: initial)
        var publications: [WindowDisplayAttribution.Table] = []
        let subscription = store.$table.dropFirst().sink { publications.append($0) }

        store.apply(updated)

        XCTAssertEqual(store.table, updated.attributionTable)
        XCTAssertEqual(publications, [updated.attributionTable])
        withExtendedLifetime(subscription) {}
    }

    func testApplyingSameTableDoesNotPublishAgain() {
        let initial = snapshot(uuid: "A", physicalCount: 1)
        let sameTable = ScreenTopologySnapshot(
            physicalDisplayCount: 2,
            identifiedDisplayUUIDs: initial.identifiedDisplayUUIDs,
            attributionTable: initial.attributionTable
        )
        let store = DisplayTopologyStore(initialSnapshot: initial)
        var publications = 0
        let subscription = store.$table.dropFirst().sink { _ in publications += 1 }

        store.apply(sameTable)

        XCTAssertEqual(store.table, initial.attributionTable)
        XCTAssertEqual(publications, 0)
        withExtendedLifetime(subscription) {}
    }

    func testUUIDLookupTracksAppliedNativeIdentity() {
        let initial = snapshot(uuid: "A", physicalCount: 2, uuidByDisplayID: [7: "A", 9: "C"])
        let updated = snapshot(uuid: "A", physicalCount: 2, uuidByDisplayID: [7: "B"])
        let store = DisplayTopologyStore(initialSnapshot: initial)
        var publications = 0
        let subscription = store.$table.dropFirst().sink { _ in publications += 1 }
        var lookups: [CGDirectDisplayID] = []
        let resolve: (CGDirectDisplayID) -> String? = { id in lookups.append(id); return nil }

        XCTAssertEqual(store.uuid(forDisplayID: 7, resolve: resolve), "A")
        XCTAssertEqual(store.uuid(forDisplayID: 9, resolve: resolve), "C")
        store.apply(updated)

        XCTAssertEqual(initial, updated)
        XCTAssertEqual(store.uuid(forDisplayID: 7, resolve: resolve), "B")
        XCTAssertNil(store.uuid(forDisplayID: 9, resolve: resolve))
        XCTAssertEqual(lookups, [9])
        XCTAssertEqual(publications, 0)
        withExtendedLifetime(subscription) {}
    }

    func testUUIDLookupRetriesMissesWithoutCachingThem() {
        let store = DisplayTopologyStore(initialSnapshot: snapshot(uuid: "A", physicalCount: 1, uuidByDisplayID: [7: "A"]))
        store.apply(snapshot(uuid: "A", physicalCount: 1, uuidByDisplayID: [:]))
        var lookups: [CGDirectDisplayID] = []
        for value in [nil, "D", "E"] {
            XCTAssertEqual(store.uuid(forDisplayID: 7) { id in
                lookups.append(id)
                return value
            }, value)
        }
        XCTAssertEqual(lookups, [7, 7, 7])
    }

    func testTopologyBuilderReadsIDsOnceAndOmitsUnresolvedOrConflictingIDs() {
        let ids: [CGDirectDisplayID?] = [7, nil, 9, 11, 11]
        let screens = ids.enumerated().map { index, id in
            DisplayIdentity.ScreenReading(
                id: id, frame: CGRect(x: index * 100, y: 0, width: 100, height: 100),
                visibleFrame: CGRect(x: index * 100, y: 0, width: 100, height: 90)
            )
        }
        var calls: [CGDirectDisplayID] = []
        var responses = [Optional("A"), nil, "B", "C"].makeIterator()

        let topology = DisplayIdentity.topologySnapshot(screens: screens) { id in
            calls.append(id)
            return responses.next() ?? nil
        }

        XCTAssertEqual(calls, [7, 9, 11, 11])
        XCTAssertEqual(topology.uuidByDisplayID, [7: "A"])
        XCTAssertEqual(topology.physicalDisplayCount, 5)
        XCTAssertEqual(topology.identifiedDisplayUUIDs, ["A", "B", "C"])
        XCTAssertEqual(topology.attributionTable.primaryUUID, "A")
        XCTAssertEqual(topology.attributionTable.displays.last?.usableWindowServerFrame,
                       CGRect(x: 400, y: 10, width: 100, height: 90))
    }

    private func snapshot(uuid: String, physicalCount: Int, uuidByDisplayID: [CGDirectDisplayID: String] = [:]) -> ScreenTopologySnapshot {
        let display = WindowDisplayAttribution.Display(
            uuid: uuid,
            cgFrame: CGRect(x: 0, y: 0, width: 100, height: 100)
        )
        let table = WindowDisplayAttribution.Table(displays: [display], primaryUUID: uuid)
        return ScreenTopologySnapshot(
            physicalDisplayCount: physicalCount,
            identifiedDisplayUUIDs: [uuid],
            attributionTable: table,
            uuidByDisplayID: uuidByDisplayID
        )
    }
}
