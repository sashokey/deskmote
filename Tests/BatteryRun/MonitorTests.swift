import Foundation
import Synchronization

@MainActor
func drainBatteryHistory(until condition: () -> Bool, timeout: TimeInterval = 1) -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }
    return true
}

private let batteryTestEpoch = Date(timeIntervalSince1970: 1_704_067_200)

func batteryPoint(_ seconds: TimeInterval, _ percent: Double) -> BatteryPoint {
    BatteryPoint(date: batteryTestEpoch.addingTimeInterval(seconds), percent: percent)
}

func batteryReading(_ seconds: TimeInterval, _ percent: Double, _ supply: BatterySupply = .battery,
                    charging: Bool? = false, charged: Bool? = false, eta: TimeInterval? = nil) -> BatteryReading {
    BatteryReading(point: batteryPoint(seconds, percent), supply: supply,
                   isCharging: charging, isCharged: charged, systemETASeconds: eta)
}

private func evidence(supply: BatterySupply? = nil, physical: BatterySession? = nil, charging: BatterySession? = nil,
                      charge: [BatteryRate] = [], drain: [BatteryRate] = []) -> BatteryHistory {
    BatteryHistory(supply: supply, supplySession: physical, chargingSession: charging, chargeRates: charge, drainRates: drain)
}

private let drainAt20 = BatteryRate(start: batteryPoint(0, 60), end: batteryPoint(1800, 50))
private let chargeAt30 = BatteryRate(start: batteryPoint(0, 50), end: batteryPoint(1200, 60))

let batteryRewriteEvidenceTests = [
    TestCase(name: "Battery Rewrite Evidence discharge") {
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(2000, 48))
        state.accept(history: evidence(drain: [drainAt20]))
        try expectNear(state.snapshot.remaining?.seconds, 8640, "48% at 20 pp/h has 8640s remaining")
        try expectNear(state.snapshot.fullCycle?.seconds, 18000, "20 pp/h implies an 18000s full cycle")
        _ = state.accept(batteryReading(2001, 48, eta: 8400))
        try expect(state.snapshot.remaining == BatteryEstimate(seconds: 8400, source: .macOS), "a native ETA wins the first slot only")
        try expectNear(state.snapshot.fullCycle?.seconds, 18000, "native ETA cannot replace a full-cycle estimate")
        for supply in [BatterySupply.battery, .external] {
            var empty = BatteryRuntimeState()
            _ = empty.accept(batteryReading(0, 0, supply))
            try expect(empty.snapshot.remaining == BatteryEstimate(seconds: 0, source: .boundary)
                       && empty.snapshot.fullCycle == nil, "exact live zero needs no rate")
        }
    },
    TestCase(name: "Battery Rewrite Evidence charging") {
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(1800, 70, .external, charging: true, eta: 4200))
        try expect(state.snapshot.remaining == BatteryEstimate(seconds: 4200, source: .macOS)
                   && state.snapshot.fullCycle == nil, "native charging ETA cannot fill the full-cycle slot")
        state.accept(history: evidence(charge: [chargeAt30], drain: [drainAt20]))
        try expectNear(state.snapshot.fullCycle?.seconds, 12000, "charge rate earns a distinct full-range estimate")
        _ = state.accept(batteryReading(1801, 70, .external, charging: true))
        try expect(state.snapshot.remaining == nil, "measured rates cannot establish a macOS target ETA")
    },
    TestCase(name: "Battery Rewrite Evidence limit-and-completion") {
        var state = BatteryRuntimeState()
        state.accept(history: evidence(charge: [chargeAt30], drain: [drainAt20]))
        _ = state.accept(batteryReading(2000, 80, .external, charged: true))
        try expect(state.snapshot.mode == .external, "the completion bit below full cannot imply done")
        try expectNear(state.snapshot.remaining?.seconds, 14400, "paused AC uses a conditional drain projection")
        try expectNear(state.snapshot.fullCycle?.seconds, 18000, "paused AC uses drain for the full cycle")

        _ = state.accept(batteryReading(2001, 100, .external, charged: false))
        try expect(state.snapshot.mode == .external, "unconfirmed 100% remains external power")
        let fullCompleted = batteryReading(2001, 100, .external, charged: true)
        try expect(!state.accept(fullCompleted), "completion is not a clock rollback")
        try expect(state.snapshot.mode == .completed, "confirmed 100% charge selects completion")
        try expect(state.snapshot.remaining?.seconds == 0, "completion has a known zero")
        try expectNear(state.snapshot.fullCycle?.seconds, 12000, "completion uses the last charging rate")
        try expect(state.snapshot.rate == chargeAt30, "completion forecast has matching charge evidence")
        state.accept(history: evidence(drain: [drainAt20]))
        try expect(state.snapshot.fullCycle == nil && state.snapshot.rate == nil && state.snapshot.remaining?.seconds == 0,
                   "discharge history cannot appear as a charging forecast")
    },
    TestCase(name: "Battery Rewrite Evidence uncertain-mode") {
        for (supply, charging) in [(BatterySupply.external, Optional<Bool>.none), (.battery, true)] {
            var state = BatteryRuntimeState()
            let reading = batteryReading(2000, 61, supply, charging: charging, eta: 900)
            state.accept(history: evidence(charge: [chargeAt30], drain: [drainAt20]))
            _ = state.accept(reading)
            try expect(state.snapshot.reading == reading && state.snapshot.mode == .unknown, "an uncertain mode retains the dated gauge")
            try expect(state.snapshot.session == nil && state.snapshot.remaining == nil && state.snapshot.rate == nil,
                       "uncertain mode cannot present a session or estimate")
        }
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(2000, 100, .external, charging: nil, charged: true))
        try expect(state.snapshot.mode == .completed, "the complete flag takes precedence over an unknown charging bit")
        state.accept(history: evidence(drain: [drainAt20]))
        _ = state.accept(batteryReading(2001, 60, charging: nil, eta: 900))
        try expect(state.snapshot.mode == .battery && state.snapshot.remaining?.source == .lastMeasured,
                   "battery without a charging bit uses measured evidence only")
    },
    TestCase(name: "Battery Rewrite Evidence validity") {
        let before = batteryReading(73_440, 61, .external)
        let after = batteryReading(73_500, 61, .external)
        let first = batteryPoint(73_000, 60)
        let compatible = BatterySession(startedAt: first.date, startingPoint: first,
            lastConfirmedAt: after.point.date, isApproximate: false)
        var state = BatteryRuntimeState()
        _ = state.accept(before)
        state.accept(history: evidence(supply: .external, physical: compatible))
        try expect(state.snapshot.session?.startedAt == before.point.date, "future confirmation cannot refine the active reading")
        _ = state.accept(after)
        try expect(state.snapshot.session == compatible, "the same evidence becomes applicable at its validity timestamp")
    },
    TestCase(name: "Battery Rewrite Evidence future-rate") {
        let earlier = BatteryRate(start: batteryPoint(42_000, 70), end: batteryPoint(42_600, 66))
        let future = BatteryRate(start: batteryPoint(42_600, 66), end: batteryPoint(43_320, 62))
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(43_200, 60))
        state.accept(history: evidence(supply: .external, drain: [earlier, future]))
        try expect(state.snapshot.rate == earlier, "rate eligibility is independent of the latest journal power source")
        _ = state.accept(batteryReading(43_320, 60))
        try expect(state.snapshot.rate == future, "a later compatible sample activates held evidence without reloading")
    },
    TestCase(name: "Battery Rewrite Evidence sleep-and-return") {
        var state = BatteryRuntimeState()
        let original = batteryReading(2000, 60, eta: 900)
        _ = state.accept(original)
        state.accept(history: evidence(drain: [drainAt20]))
        state.willSleep()
        state.didWake()
        let woke = batteryReading(2500, 58, eta: 800)
        _ = state.accept(woke)
        try expect(state.snapshot.session?.startedAt == original.point.date
                   && state.snapshot.firstNativeEstimate == woke.point
                   && state.snapshot.rate == drainAt20, "same-source wake preserves physical start and resets native anchor")

        _ = state.accept(batteryReading(2600, 58, .external))
        _ = state.accept(batteryReading(2700, 58, .external, charging: true))
        _ = state.accept(batteryReading(2800, 60, .external))
        _ = state.accept(batteryReading(2900, 60, .external, charging: true))
        try expect(state.snapshot.session?.startedAt == batteryPoint(2900, 60).date,
                   "charging restart establishes its own session")
        _ = state.accept(batteryReading(3000, 60, .external))
        try expect(state.snapshot.session?.startedAt == batteryPoint(2600, 58).date,
                   "charging changes cannot rewrite the earlier physical connection")
        state.willSleep()
        state.didWake()
        _ = state.accept(batteryReading(3500, 61, .external))
        let reconnected = BatterySession(startedAt: batteryPoint(3200, 61).date, startingPoint: nil,
            lastConfirmedAt: batteryPoint(3400, 61).date, isApproximate: false)
        state.accept(history: evidence(supply: .external, physical: reconnected))
        try expect(state.snapshot.session == reconnected, "a connection documented in the wake gap supersedes the pre-sleep start")
    },
    TestCase(name: "Battery Rewrite Evidence rollback-and-reopen") {
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(3000, 60, eta: 1000))
        state.accept(history: evidence(drain: [drainAt20]))
        let newerEpoch = batteryReading(1500, 58, eta: 900)
        try expect(state.accept(newerEpoch), "live time going backwards declares a new epoch")
        try expect(state.snapshot.rate == nil && state.snapshot.session?.startedAt == newerEpoch.point.date
                   && state.snapshot.remaining?.seconds == 900, "new native ETA stays valid without stale rates or negative elapsed")
        let rollback = state.rollback
        state.open()
        try expect(state.snapshot.reading == nil && state.rollback == rollback,
                   "open drops measurements while retaining the clock boundary")
    },
    TestCase(name: "Battery Rewrite Evidence closed-gap") {
        var state = BatteryRuntimeState()
        _ = state.accept(batteryReading(2000, 60, eta: 900))
        state.accept(history: evidence(drain: [drainAt20]))
        state.open()
        try expect(state.snapshot.reading == nil && state.snapshot.rate == nil && state.snapshot.firstNativeEstimate == nil,
                   "opening clears prior gauge, active evidence and journal")
        state.accept(history: evidence(charge: [chargeAt30]))
        try expect(state.snapshot.reading == nil, "history before live evidence cannot supply a gauge")
        _ = state.accept(batteryReading(2600, 58))
        try expect(state.snapshot.session?.isApproximate == true && state.snapshot.rate == nil,
                   "the first live sample cannot borrow evidence from the preclose reading")
        _ = state.accept(batteryReading(3200, 56))
        let active = state.snapshot.rate
        try expect(active != nil && state.snapshot.remaining?.source == .measured, "a new eligible live interval earns an independent rate")
        state.accept(history: nil)
        try expect(state.snapshot.rate == active && state.snapshot.reading?.point.percent == 56,
                   "a failed log read does not discard a current gauge or live rate")
    },
]

private final class ControlledBatteryReads: Sendable {
    struct HistoryRequest: Equatable, Sendable {
        let before: Date
        let rollback: ClockRollback?
    }
    private struct Reads: Sendable {
        var liveStarted = 0
        var historyStarted: [HistoryRequest] = []
        var live: [CheckedContinuation<BatteryReading?, Never>] = []
        var history: [CheckedContinuation<BatteryHistory?, Never>] = []
    }
    private let reads = Mutex(Reads())

    var liveStarted: Int { reads.withLock { $0.liveStarted } }
    var historyStarted: [HistoryRequest] { reads.withLock { $0.historyStarted } }

    func live() async -> BatteryReading? {
        await withCheckedContinuation { continuation in
            reads.withLock {
                $0.liveStarted += 1
                $0.live.append(continuation)
            }
        }
    }

    func history(before: Date, rollback: ClockRollback?) async -> BatteryHistory? {
        await withCheckedContinuation { continuation in
            reads.withLock {
                $0.historyStarted.append(.init(before: before, rollback: rollback))
                $0.history.append(continuation)
            }
        }
    }

    func completeLive(_ reading: BatteryReading?) {
        let read = reads.withLock { $0.live.isEmpty ? nil : $0.live.removeFirst() }
        read?.resume(returning: reading)
    }

    func completeHistory(_ history: BatteryHistory?) {
        let read = reads.withLock { $0.history.isEmpty ? nil : $0.history.removeFirst() }
        read?.resume(returning: history)
    }

    func drain() {
        let pending = reads.withLock {
            let taken = ($0.live, $0.history)
            $0.live.removeAll()
            $0.history.removeAll()
            return taken
        }
        pending.0.forEach { $0.resume(returning: nil) }
        pending.1.forEach { $0.resume(returning: nil) }
    }
}

private final class BatteryTestClock: Sendable {
    private let date = Mutex(batteryTestEpoch.addingTimeInterval(4000))

    func now() -> Date { date.withLock { $0 } }
    func set(_ value: Date) { date.withLock { $0 = value } }
}

@MainActor
private final class BatteryObserverFixture {
    let reads = ControlledBatteryReads()
    let date = BatteryTestClock()
    var powers: [@MainActor @Sendable () -> Void] = []
    var sleeps: [@MainActor @Sendable () -> Void] = []
    var wakes: [@MainActor @Sendable () -> Void] = []
    var powerCancellations = 0
    var sleepCancellations = 0

    lazy var monitor = BatteryRuntimeMonitor(readLive: reads.live, readHistory: reads.history,
        now: date.now, installPower: { [weak self] callback in
            self?.powers.append(callback)
            return { [weak self] in self?.powerCancellations += 1 }
        }, installSleepWake: { [weak self] sleep, wake in
            self?.sleeps.append(sleep)
            self?.wakes.append(wake)
            return { [weak self] in self?.sleepCancellations += 1 }
        })

    func wait(live: Int, history: Int) throws {
        try expect(drainBatteryHistory(until: { reads.liveStarted == live && reads.historyStarted.count == history }),
                   "expected \(live) live / \(history) history requests")
    }

    func show(_ reading: BatteryReading) throws {
        reads.completeLive(reading)
        try expect(drainBatteryHistory(until: { monitor.snapshot.reading == reading }), "new live reading publishes")
    }

    func cleanup() {
        monitor.stop()
        reads.drain()
    }
}

let batteryRewriteMonitorTests = [
    TestCase(name: "Battery Rewrite Monitor independent-live") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            try fixture.show(batteryReading(2000, 60))
            fixture.reads.completeHistory(evidence(drain: [drainAt20]))
            try expect(drainBatteryHistory(until: { fixture.monitor.snapshot.rate == drainAt20 }), "held independent history eventually applies")
            try expect(fixture.monitor.snapshot.reading?.point.percent == 60, "history cannot replace the live gauge")
        }
    },
    TestCase(name: "Battery Rewrite Monitor completion-notify") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            fixture.reads.completeHistory(nil)
            try fixture.show(batteryReading(2000, 100, .external, charging: false))
            fixture.powers.first?()
            try expect(drainBatteryHistory(until: { fixture.reads.liveStarted == 2 }), "a power callback starts a replacement reading")
            try fixture.show(batteryReading(2000, 100, .external, charging: false, charged: true))
            try expect(fixture.monitor.snapshot.mode == .completed
                       && fixture.monitor.snapshot.remaining?.seconds == 0, "bit-only completion reaches the visible forecast")
        }
    },
    TestCase(name: "Battery Rewrite Monitor coalescing") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            fixture.reads.completeHistory(nil)
            for _ in 0..<3 { fixture.powers.first?() }
            try expect(fixture.reads.liveStarted == 1, "event bursts cannot start parallel live reads")
            try fixture.show(batteryReading(2000, 60))
            try fixture.wait(live: 2, history: 1)
            try fixture.show(batteryReading(2001, 59))
            try expect(fixture.reads.liveStarted == 2 && fixture.reads.historyStarted.count == 1, "steady-mode bursts admit one follow-up only")
        }
    },
    TestCase(name: "Battery Rewrite Monitor close-and-reopen") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            try expect(fixture.powers.count == 1 && fixture.sleeps.count == 1, "subscribe once per opening")
            fixture.monitor.stop()
            try expect(fixture.powerCancellations == 1 && fixture.sleepCancellations == 1, "stop removes both subscriptions synchronously")
            fixture.powers.first?()
            fixture.monitor.refresh()
            fixture.monitor.start()
            try expect(fixture.powers.count == 2 && fixture.sleeps.count == 2, "a new opening owns new observers")
            try expect(fixture.reads.liveStarted == 1, "the previous live operation drains before its replacement")
            fixture.reads.completeLive(batteryReading(2100, 11))
            try fixture.wait(live: 2, history: 1)
            try expect(fixture.monitor.snapshot.reading == nil, "a preclose result cannot publish")
            try fixture.show(batteryReading(2200, 60))
            let liveRequestsBeforeOldCallback = fixture.reads.liveStarted
            fixture.powers.first?()
            fixture.reads.completeHistory(evidence(drain: [drainAt20]))
            try fixture.wait(live: 2, history: 2)
            try expect(fixture.monitor.snapshot.rate == nil, "old history drains without replacing new evidence")
            fixture.reads.completeHistory(nil)
            let liveRequestsAfterOldCallback = fixture.reads.liveStarted
            try expect(liveRequestsAfterOldCallback == liveRequestsBeforeOldCallback, "an old installation cannot admit live work")
            fixture.monitor.stop()
            try expect(fixture.powerCancellations == 2 && fixture.sleepCancellations == 2, "each opening is cancelled exactly once")
        }
    },
    TestCase(name: "Battery Rewrite Monitor rollback-with-held-log") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            let first = batteryReading(3000, 60)
            try fixture.show(first)
            fixture.powers.first?()
            try fixture.wait(live: 2, history: 1)
            let rollbackSample = batteryReading(1500, 58, eta: 900)
            try fixture.show(rollbackSample)
            fixture.date.set(batteryPoint(1600, 58).date)
            fixture.monitor.refresh()
            fixture.date.set(batteryPoint(1650, 58).date)
            fixture.monitor.refresh()
            fixture.reads.completeHistory(evidence(drain: [drainAt20]))
            try expect(drainBatteryHistory(until: { fixture.reads.historyStarted.count == 2 }), "one latest history intent survives")
            let request = fixture.reads.historyStarted.last
            try expect(request?.before == batteryPoint(1650, 58).date
                       && request?.rollback == ClockRollback(lastBefore: first.point.date, firstAfter: rollbackSample.point.date),
                       "replacement history receives current cutoff and rollback context")
            try expect(fixture.monitor.snapshot.rate == nil && fixture.monitor.snapshot.remaining?.seconds == 900,
                       "obsoleted history cannot displace the newer live reading")
        }
    },
    TestCase(name: "Battery Rewrite Monitor source-and-wake") {
        try MainActor.assumeIsolated {
            let fixture = BatteryObserverFixture()
            defer { fixture.cleanup() }
            fixture.monitor.start()
            try fixture.wait(live: 1, history: 1)
            let initial = batteryReading(3000, 60)
            try fixture.show(initial)
            fixture.reads.completeHistory(nil)
            fixture.monitor.refresh()
            try fixture.wait(live: 2, history: 2)
            fixture.sleeps.first?()
            fixture.powers.first?()
            fixture.wakes.first?()
            let historyRequestsBeforeWake = fixture.reads.historyStarted.count
            fixture.reads.completeLive(batteryReading(3100, 11))
            fixture.reads.completeHistory(evidence(drain: [drainAt20]))
            try fixture.wait(live: 3, history: 3)
            try expect(fixture.monitor.snapshot.reading == initial && fixture.monitor.snapshot.rate == nil,
                       "pre-sleep completions have no effect after wake")
            try fixture.show(batteryReading(3500, 58, .external, charging: true))
            fixture.reads.completeHistory(nil)
            let historyRequestsAfterWake = fixture.reads.historyStarted.count
            try expect(historyRequestsAfterWake - historyRequestsBeforeWake == 1, "a wake and its first mode sample share one history request")

            fixture.sleeps.first?()
            fixture.wakes.first?()
            try fixture.wait(live: 4, history: 4)
            let rollbackSample = batteryReading(100, 57, .external)
            try fixture.show(rollbackSample)
            fixture.reads.completeHistory(evidence(charge: [chargeAt30]))
            try fixture.wait(live: 4, history: 5)
            try expect(fixture.reads.historyStarted.last?.rollback?.firstAfter == rollbackSample.point.date,
                       "wake-triggered rollback gets a new journal request")
        }
    },
]
