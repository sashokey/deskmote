import Combine
import Foundation

@MainActor
final class StripOrderStore: ObservableObject {
    @Published private(set) var liveOrder: [String] = []

    private let persistence: StripOrderPersistence

    private var absentSince: [String: TimeInterval] = [:]
    var hasAbsentRankMemory: Bool { !absentSince.isEmpty }
    private static let rankRetentionGrace: TimeInterval = 5.0
    private static let retiredSeatPrefix = StripOrderPersistence.retiredSeatPrefix

    private var stickyAppKeys: [String: String] = [:]
    private var unconfirmedSavedSeats: Set<String> = []

    private let elapsed: () -> TimeInterval

    init(defaults: UserDefaults = .standard,
         now: @escaping () -> Date = Date.init,
         bootTimeProvider: () -> Int? = StripOrderStore.bootTimeSeconds,
         bootSessionProvider: () -> UUID? = StripOrderStore.bootSessionUUID,
         elapsed: @escaping () -> TimeInterval = StripOrderStore.elapsedTime) {
        self.elapsed = elapsed
        persistence = StripOrderPersistence(defaults: defaults, bootSession: bootSessionProvider())
        guard let saved = persistence.load(now: now, elapsed: elapsed, bootTime: bootTimeProvider) else { return }
        liveOrder = saved.ids
        stickyAppKeys = saved.appKeys
        let timestamp = saved.timestamp
        for id in saved.ids where id.hasPrefix(Self.retiredSeatPrefix) {
            if let since = saved.retiredAbsences[id], since >= 0, since <= timestamp {
                absentSince[id] = since
            } else {
                absentSince[id] = timestamp - Self.rankRetentionGrace - 1
            }
        }
        if saved.legacy { liveOrder = orderRetainingRanks(at: timestamp) }
        unconfirmedSavedSeats = Set(liveOrder)
        if saved.legacy { persistLiveOrder() }
    }

    func trackInventory(snapshots: AnyPublisher<DockSnapshot, Never>,
                        spaceSnapshots: AnyPublisher<WindowSpaceSnapshot, Never>) -> AnyCancellable {
        var latest: (ids: [String], appKeys: [String: String])?
        let inventory = snapshots.sink { [weak self] snapshot in
            guard let self else { return }
            let items = StripItem.openWindows(from: snapshot)
            let ids = items.map(\.id)
            let appKeys = Dictionary(items.map { ($0.id, $0.applicationKey) }, uniquingKeysWith: { first, _ in first })
            guard latest?.ids != ids || latest?.appKeys != appKeys || self.hasAbsentRankMemory else { return }
            latest = (ids, appKeys)
            self.sync(current: ids, appKeyOf: appKeys)
        }
        let spaces = spaceSnapshots.sink { [weak self] _ in
            guard let self, self.hasAbsentRankMemory, let latest else { return }
            self.sync(current: latest.ids, appKeyOf: latest.appKeys)
        }
        return AnyCancellable {
            inventory.cancel()
            spaces.cancel()
        }
    }

    func reconciled(current: [String], appKeyOf: [String: String] = [:]) -> [String] {
        let currentSet = Set(current)
        let memory = reconciliationMemory(current: currentSet, appKeyOf: appKeyOf, at: elapsed())
        let merged = memory.appKeys.merging(appKeyOf) { _, new in new }
        let anchors = memory.order.filter { !currentSet.contains($0) }
        let ordered = preservingApplicationOrder(StripOrdering.reconcile(
            remembered: memory.order,
            current: current + anchors,
            appKeyOf: merged
        ), appKeys: merged, rememberedOrder: memory.order, rememberedAppKeys: memory.appKeys)
        return ordered.filter(currentSet.contains)
    }

    private func reconciliationMemory(current: Set<String>, appKeyOf: [String: String], at timestamp: TimeInterval)
        -> (order: [String], appKeys: [String: String], displacedSeats: [String: String]) {
        let rememberedOrder = orderRetainingRanks(at: timestamp)
        guard !unconfirmedSavedSeats.isDisjoint(with: current) else { return (rememberedOrder, stickyAppKeys, [:]) }
        var appKeys = stickyAppKeys
        var displacedSeats: [String: String] = [:]
        let order = rememberedOrder.map { id in
            guard unconfirmedSavedSeats.contains(id), current.contains(id), let savedApp = stickyAppKeys[id],
                  let currentApp = appKeyOf[id], savedApp != currentApp else { return id }
            let anchor = Self.retiredSeatPrefix + UUID().uuidString
            appKeys[anchor] = appKeys.removeValue(forKey: id)
            displacedSeats[id] = anchor
            return anchor
        }
        return (order, appKeys, displacedSeats)
    }

    private func orderRetainingRanks(at now: TimeInterval) -> [String] {
        liveOrder.filter { id in
            absentSince[id].map { now - $0 <= Self.rankRetentionGrace } ?? true
        }
    }

    func sync(
        current: [String],
        appKeyOf: [String: String] = [:]
    ) {
        let now = elapsed()
        let currentSet = Set(current)
        let memory = reconciliationMemory(current: currentSet, appKeyOf: appKeyOf, at: now)
        let previousAppKeys = stickyAppKeys
        stickyAppKeys = memory.appKeys.merging(appKeyOf) { _, new in new }

        for (seat, anchor) in memory.displacedSeats {
            absentSince[anchor] = absentSince.removeValue(forKey: seat) ?? now
        }
        for id in current { absentSince.removeValue(forKey: id) }
        let anchors = memory.order.filter { !currentSet.contains($0) }
        for id in anchors where absentSince[id] == nil {
            absentSince[id] = now
        }
        let reconcileResult = StripOrdering.reconcileOrder(
            remembered: memory.order,
            current: current + anchors,
            appKeyOf: stickyAppKeys
        )
        let next = preservingApplicationOrder(reconcileResult.order, appKeys: stickyAppKeys,
                                              rememberedOrder: memory.order, rememberedAppKeys: memory.appKeys)
        absentSince = absentSince.filter { now - $0.value <= Self.rankRetentionGrace }
        if next != liveOrder || previousAppKeys != stickyAppKeys {
            if next != liveOrder { liveOrder = next }
            persistLiveOrder()
        }

        let aliveKeys = currentSet.union(Set(liveOrder))
        stickyAppKeys = stickyAppKeys.filter { aliveKeys.contains($0.key) }
        unconfirmedSavedSeats.subtract(current.filter { appKeyOf[$0] != nil })
        unconfirmedSavedSeats.formIntersection(liveOrder)
    }

    func reorderGroup(_ appKey: String, relativeTo targetAppKey: String, after: Bool, current: [String]) {
        let liveApps = Set(current.map { stickyAppKeys[$0] ?? $0 })
        guard appKey != targetAppKey, liveApps.contains(appKey), liveApps.contains(targetAppKey) else { return }
        let rememberedOrder = orderRetainingRanks(at: elapsed())
        let currentSet = Set(current)
        let anchors = rememberedOrder.filter { !currentSet.contains($0) }
        let base = StripOrdering.reconcile(remembered: rememberedOrder,
                                           current: current + anchors, appKeyOf: stickyAppKeys)
        let next = TaskbarGroupOrdering.moving(appKey, relativeTo: targetAppKey, after: after,
                                              order: base, appKeys: stickyAppKeys)
        if next != liveOrder { liveOrder = next; persistLiveOrder() }
    }

    private func preservingApplicationOrder(_ order: [String], appKeys: [String: String],
                                             rememberedOrder: [String],
                                             rememberedAppKeys: [String: String]) -> [String] {
        let retainedIDs = Set(order)
        var ranks: [String: Int] = [:]
        for id in rememberedOrder where retainedIDs.contains(id) {
            if let app = rememberedAppKeys[id], ranks[app] == nil { ranks[app] = ranks.count }
        }
        guard !ranks.isEmpty else { return order }
        return order.enumerated().sorted { lhs, rhs in
            let left = appKeys[lhs.element].flatMap { ranks[$0] } ?? .max
            let right = appKeys[rhs.element].flatMap { ranks[$0] } ?? .max
            return left == right ? lhs.offset < rhs.offset : left < right
        }.map(\.element)
    }

    private func persistLiveOrder() {
        persistence.save(liveOrder, appKeys: stickyAppKeys, absentSince: absentSince)
    }

    private nonisolated static func bootTimeSeconds() -> Int? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        guard unsafe sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0,
              size == MemoryLayout<timeval>.stride, tv.tv_sec != 0 else { return nil }
        return Int(tv.tv_sec)
    }

    private nonisolated static func bootSessionUUID() -> UUID? {
        var bytes = [UInt8](repeating: 0, count: 37)
        var size = bytes.count
        guard unsafe sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0,
              size == bytes.count else { return nil }
        return bootSessionUUID(bytes: bytes)
    }

    nonisolated static func bootSessionUUID(bytes: [UInt8]) -> UUID? {
        guard bytes.count == 37, bytes.last == 0, !bytes.dropLast().contains(0) else { return nil }
        return UUID(uuidString: String(decoding: bytes.dropLast(), as: UTF8.self))
    }

    private nonisolated static func elapsedTime() -> TimeInterval {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}

@MainActor
private struct StripOrderPersistence {
    static let retiredSeatPrefix = "tabgrp-retired-"
    let defaults: UserDefaults
    let bootSession: UUID?
    private let orderKey = "deskmote.windowOrder"
    private let bootKey = "deskmote.windowOrderBootTime"
    private let bootSessionKey = "deskmote.windowOrderBootSession"
    private let applicationsKey = "deskmote.windowOrderApplications"
    private let retiredAbsenceKey = "deskmote.windowOrderRetiredAbsence"
    private let retiredElapsedKey = "deskmote.windowOrderRetiredElapsed"

    struct Record {
        let ids: [String]
        let appKeys: [String: String]
        let timestamp: TimeInterval
        let retiredAbsences: [String: TimeInterval]
        let legacy: Bool
    }

    func load(now: () -> Date, elapsed: () -> TimeInterval, bootTime: () -> Int?) -> Record? {
        guard let saved = defaults.stringArray(forKey: orderKey) else { return nil }
        let storedSession = (defaults.object(forKey: bootSessionKey) as? String).flatMap(UUID.init(uuidString:))
        let sameSession = bootSession != nil && storedSession == bootSession
        let legacy = storedSession == nil && defaults.object(forKey: bootSessionKey) == nil
            && defaults.object(forKey: bootKey) != nil
            && bootTime() == defaults.integer(forKey: bootKey)
        guard sameSession || legacy else { return nil }

        let appKeys = defaults.dictionary(forKey: applicationsKey) as? [String: String] ?? [:]
        let timestamp = elapsed()
        let retiredAbsences: [String: TimeInterval]
        if legacy {
            let wallNow = now()
            var elapsedByID: [String: TimeInterval] = [:]
            if let stored = defaults.dictionary(forKey: retiredAbsenceKey) as NSDictionary? {
                for case let id as String in stored.allKeys {
                    if let date = stored[id] as? Date { elapsedByID[id] = timestamp - wallNow.timeIntervalSince(date) }
                }
            }
            retiredAbsences = elapsedByID
        } else {
            retiredAbsences = defaults.dictionary(forKey: retiredElapsedKey) as? [String: TimeInterval] ?? [:]
        }
        return Record(ids: saved, appKeys: appKeys, timestamp: timestamp,
                      retiredAbsences: retiredAbsences, legacy: legacy)
    }

    func save(_ liveOrder: [String], appKeys: [String: String], absentSince: [String: TimeInterval]) {
        guard let bootSession else { return }
        let liveIDs = Set(liveOrder)
        let retiredAbsences = absentSince.filter { liveIDs.contains($0.key) && $0.key.hasPrefix(Self.retiredSeatPrefix) }
        defaults.set(retiredAbsences, forKey: retiredElapsedKey)
        defaults.set(StripOrdering.persistableLiveOrder(liveOrder), forKey: orderKey)
        defaults.set(appKeys.filter { liveIDs.contains($0.key) }, forKey: applicationsKey)
        defaults.set(bootSession.uuidString, forKey: bootSessionKey)
    }
}
