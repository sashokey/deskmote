import AppKit
import Combine
import Foundation
import IOKit.ps
import notify

enum BatteryMode: Equatable, Sendable {
    case unknown
    case battery
    case charging
    case external
    case completed
}

enum BatteryEstimateSource: Equatable, Sendable {
    case macOS
    case measured
    case lastMeasured
    case boundary
}

struct BatteryEstimate: Equatable, Sendable {
    let seconds: TimeInterval
    let source: BatteryEstimateSource
}

struct BatteryRuntimeSnapshot: Equatable, Sendable {
    let reading: BatteryReading?
    let mode: BatteryMode
    let session: BatterySession?
    let remaining: BatteryEstimate?
    let fullCycle: BatteryEstimate?
    let rate: BatteryRate?
    let firstNativeEstimate: BatteryPoint?
}

struct BatteryRuntimeState {
    private enum RateDirection { case charge, drain }

    private var reading: BatteryReading?
    private var mode: BatteryMode = .unknown
    private var physicalSession: BatterySession?
    private var chargeSession: BatterySession?
    private var history: BatteryHistory?
    private var activeRate: BatteryRate?
    private var liveChargeRate: BatteryRate?
    private var liveDrainRate: BatteryRate?
    private var intervalStart: BatteryPoint?
    private var intervalLatest: BatteryPoint?
    private var firstNativeEstimate: BatteryPoint?
    private var lastObservedTime: Date?
    private var preSleepTime: Date?
    private var awaitingWakeReading = false
    private var wakeGap: ClosedRange<Date>?
    private var interruptedAt: Date?
    private(set) var rollback: ClockRollback?

    var snapshot: BatteryRuntimeSnapshot {
        guard let reading, let direction = forecastDirection else {
            return BatteryRuntimeSnapshot(reading: reading, mode: mode, session: nil, remaining: nil,
                                          fullCycle: nil, rate: nil, firstNativeEstimate: nil)
        }
        let rate = latestRate(direction, before: reading.point.date)
        let source: BatteryEstimateSource = mode != .completed && mode != .external && rate != nil && rate == activeRate
            ? .measured : .lastMeasured
        let cycle = rate.flatMap { Self.estimate(seconds: 360_000 / $0.pointsPerHour, source: source) }
        let remaining: BatteryEstimate?
        switch mode {
        case .completed:
            remaining = BatteryEstimate(seconds: 0, source: .boundary)
        case .charging:
            remaining = Self.nativeEstimate(reading, mode: mode)
        case .battery, .external, .unknown:
            if reading.point.percent == 0 {
                remaining = BatteryEstimate(seconds: 0, source: .boundary)
            } else if let native = Self.nativeEstimate(reading, mode: mode) {
                remaining = native
            } else {
                remaining = rate.flatMap {
                    Self.estimate(seconds: reading.point.percent * 3600 / $0.pointsPerHour, source: source)
                }
            }
        }
        return BatteryRuntimeSnapshot(reading: reading, mode: mode, session: selectedSession(reading),
                                      remaining: remaining, fullCycle: cycle, rate: rate,
                                      firstNativeEstimate: firstNativeEstimate)
    }

    mutating func open() {
        let time = lastObservedTime
        let boundary = rollback
        self = BatteryRuntimeState()
        lastObservedTime = time
        rollback = boundary
    }

    @discardableResult
    mutating func accept(_ reading: BatteryReading) -> Bool {
        let date = reading.point.date
        let rollback = lastObservedTime.flatMap { previous in
            date < previous ? ClockRollback(lastBefore: previous, firstAfter: date) : nil
        }
        if let rollback {
            open()
            self.rollback = rollback
        }

        let previousSupply = self.reading?.supply
        let previousMode = mode
        let resumed = awaitingWakeReading
        self.reading = reading
        lastObservedTime = date
        mode = Self.classify(reading)
        guard mode != .unknown else {
            physicalSession = nil
            chargeSession = nil
            wakeGap = nil
            interruptedAt = date
            resetInterval()
            return rollback != nil
        }

        if previousSupply != reading.supply { wakeGap = nil }
        if resumed {
            if let preSleepTime, preSleepTime <= date { wakeGap = preSleepTime...date }
            awaitingWakeReading = false
            preSleepTime = nil
        }
        if let session = physicalSession, previousSupply == reading.supply {
            physicalSession = Self.confirm(session, at: date)
        } else {
            physicalSession = Self.session(start: reading.point, approximate: previousMode == .unknown || resumed)
        }
        if mode == .charging {
            if let session = chargeSession, previousMode == .charging, !resumed {
                chargeSession = Self.confirm(session, at: date)
            } else {
                chargeSession = Self.session(start: reading.point, approximate: previousMode == .unknown || resumed)
            }
        } else {
            chargeSession = nil
        }

        if previousMode != mode || resumed { resetInterval() }
        if mode == .battery { observeRate(reading.point, direction: .drain) }
        if mode == .charging { observeRate(reading.point, direction: .charge) }
        if firstNativeEstimate == nil, Self.nativeEstimate(reading, mode: mode) != nil {
            firstNativeEstimate = reading.point
        }
        return rollback != nil
    }

    mutating func accept(history: BatteryHistory?) {
        self.history = history
    }

    mutating func willSleep() {
        guard !awaitingWakeReading else { return }
        preSleepTime = lastObservedTime
        awaitingWakeReading = true
        resetInterval()
    }

    mutating func didWake() {
        if !awaitingWakeReading { willSleep() }
    }

    private static func classify(_ reading: BatteryReading) -> BatteryMode {
        switch reading.supply {
        case .external:
            if reading.point.percent == 100, reading.isCharged == true { return .completed }
            switch reading.isCharging {
            case true?: return .charging
            case false?: return .external
            case nil: return .unknown
            }
        case .battery:
            return reading.isCharging == true ? .unknown : .battery
        }
    }

    private static func session(start: BatteryPoint, approximate: Bool) -> BatterySession {
        BatterySession(startedAt: start.date, startingPoint: start, lastConfirmedAt: start.date, isApproximate: approximate)
    }

    private static func confirm(_ session: BatterySession, at date: Date) -> BatterySession {
        BatterySession(startedAt: session.startedAt, startingPoint: session.startingPoint,
                       lastConfirmedAt: date, isApproximate: session.isApproximate)
    }

    private func selectedSession(_ reading: BatteryReading) -> BatterySession? {
        let charging = mode == .charging
        let live = charging ? chargeSession : physicalSession
        let historical = charging ? history?.chargingSession : history?.supplySession
        guard let live, let historical, history?.supply == reading.supply,
              historical.startedAt <= reading.point.date,
              historical.lastConfirmedAt <= reading.point.date,
              (history?.supplySession.map { $0.lastConfirmedAt <= reading.point.date } ?? true),
              interruptedAt.map({ historical.lastConfirmedAt >= $0 }) ?? true else { return live }
        if live.isApproximate { return historical }
        if !charging, historical.startedAt > live.startedAt,
           wakeGap?.contains(historical.startedAt) == true { return historical }
        return live
    }

    private var forecastDirection: RateDirection? {
        switch mode {
        case .unknown: nil
        case .battery, .external: .drain
        case .charging, .completed: .charge
        }
    }

    private func latestRate(_ direction: RateDirection, before date: Date) -> BatteryRate? {
        let journal = direction == .charge ? history?.chargeRates : history?.drainRates
        let historical = journal?.last(where: {
            $0.end.date <= date && $0.pointsPerHour.isFinite && $0.pointsPerHour > 0
        })
        let live = direction == .charge ? liveChargeRate : liveDrainRate
        guard let live, live.end.date <= date else { return historical }
        if let historical, historical.end.date > live.end.date { return historical }
        return live
    }

    private mutating func resetInterval() {
        intervalStart = nil
        intervalLatest = nil
        activeRate = nil
        firstNativeEstimate = nil
    }

    private mutating func observeRate(_ point: BatteryPoint, direction: RateDirection) {
        guard let intervalStart, let previous = intervalLatest else {
            self.intervalStart = point
            intervalLatest = point
            return
        }
        let change = direction == .charge ? point.percent - previous.percent : previous.percent - point.percent
        intervalLatest = point
        if change < 0 {
            self.intervalStart = point
            activeRate = nil
            return
        }
        guard change > 0, point.date.timeIntervalSince(intervalStart.date) >= 60,
              abs(intervalStart.percent - point.percent) >= 1 else { return }
        let rate = BatteryRate(start: intervalStart, end: point)
        activeRate = rate
        switch direction {
        case .charge: liveChargeRate = rate
        case .drain: liveDrainRate = rate
        }
    }

    private static func nativeEstimate(_ reading: BatteryReading, mode: BatteryMode) -> BatteryEstimate? {
        guard mode == .charging || (mode == .battery && reading.isCharging == false),
              let seconds = reading.systemETASeconds, seconds > 0 else { return nil }
        return estimate(seconds: seconds, source: .macOS)
    }

    private static func estimate(seconds: TimeInterval, source: BatteryEstimateSource) -> BatteryEstimate? {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) / 60 else { return nil }
        return BatteryEstimate(seconds: seconds, source: source)
    }
}

typealias InstallBatteryPowerObserver =
    @MainActor (@escaping @MainActor @Sendable () -> Void) -> (@MainActor () -> Void)?
typealias InstallBatterySleepWakeObservers =
    @MainActor (@escaping @MainActor @Sendable () -> Void, @escaping @MainActor @Sendable () -> Void) -> (@MainActor () -> Void)?

@MainActor
final class BatteryRuntimeMonitor: ObservableObject {
    private struct ReadGeneration: Equatable {
        let opening: UInt64
        let revision: UInt64
    }

    private struct LiveRequest {
        let generation: ReadGeneration
        let includesHistory: Bool
    }

    private struct HistoryRequest {
        let generation: ReadGeneration
        let before: Date
        let rollback: ClockRollback?
    }

    private struct ReaderSlot<Request> {
        var isActive = false
        var pending: Request?

        mutating func admit() -> Request? {
            guard !isActive, let pending else { return nil }
            self.pending = nil
            isActive = true
            return pending
        }
    }

    @Published private(set) var snapshot = BatteryRuntimeState().snapshot
    private(set) var isOpen = false

    private let readLive: @Sendable () async -> BatteryReading?
    private let readHistory: @Sendable (Date, ClockRollback?) async -> BatteryHistory?
    private let now: @Sendable () -> Date
    private let installPower: InstallBatteryPowerObserver
    private let installSleepWake: InstallBatterySleepWakeObservers

    private var state = BatteryRuntimeState()
    private var opening: UInt64 = 0
    private var liveRevision: UInt64 = 0
    private var historyRevision: UInt64 = 0
    private var isSleeping = false
    private var liveSlot = ReaderSlot<LiveRequest>()
    private var historySlot = ReaderSlot<HistoryRequest>()
    private var cancelPower: (@MainActor () -> Void)?
    private var cancelSleepWake: (@MainActor () -> Void)?
    private nonisolated static let liveQueue = DispatchQueue(label: "DeskMote.BatteryRun.Live", qos: .utility)

    init(readLive: @escaping @Sendable () async -> BatteryReading?,
         readHistory: @escaping @Sendable (Date, ClockRollback?) async -> BatteryHistory?,
         now: @escaping @Sendable () -> Date,
         installPower: @escaping InstallBatteryPowerObserver,
         installSleepWake: @escaping InstallBatterySleepWakeObservers) {
        self.readLive = readLive
        self.readHistory = readHistory
        self.now = now
        self.installPower = installPower
        self.installSleepWake = installSleepWake
    }

    isolated deinit { stop() }

    func start() {
        guard !isOpen else { return }
        opening &+= 1
        isOpen = true
        isSleeping = false
        state.open()
        publish()

        let generation = opening
        cancelPower = installPower { [weak self] in
            guard let self, self.isOpen, self.opening == generation else { return }
            self.requestLive(includesHistory: false)
        }
        cancelSleepWake = installSleepWake({ [weak self] in
            guard let self, self.isOpen, self.opening == generation else { return }
            self.sleep()
        }, { [weak self] in
            guard let self, self.isOpen, self.opening == generation else { return }
            self.wake()
        })
        refresh()
    }

    func refresh() {
        guard isOpen, !isSleeping else { return }
        requestHistory()
        requestLive(includesHistory: true)
    }

    func stop() {
        guard isOpen else { return }
        isOpen = false
        opening &+= 1
        retireReads()
        cancelPower?()
        cancelSleepWake?()
        cancelPower = nil
        cancelSleepWake = nil
    }

    private func sleep() {
        guard !isSleeping else { return }
        isSleeping = true
        retireReads()
        state.willSleep()
        publish()
    }

    private func wake() {
        isSleeping = false
        state.didWake()
        refresh()
    }

    private func retireReads() {
        liveRevision &+= 1
        historyRevision &+= 1
        liveSlot.pending = nil
        historySlot.pending = nil
    }

    private var liveGeneration: ReadGeneration { .init(opening: opening, revision: liveRevision) }
    private var historyGeneration: ReadGeneration { .init(opening: opening, revision: historyRevision) }

    private func requestLive(includesHistory: Bool) {
        guard isOpen, !isSleeping else { return }
        let paired = includesHistory || liveSlot.pending?.includesHistory == true
        liveSlot.pending = LiveRequest(generation: liveGeneration, includesHistory: paired)
        startLiveIfIdle()
    }

    private func requestHistory() {
        guard isOpen, !isSleeping else { return }
        historySlot.pending = HistoryRequest(generation: historyGeneration, before: now(), rollback: state.rollback)
        startHistoryIfIdle()
    }

    private func startLiveIfIdle() {
        guard let request = liveSlot.admit() else { return }
        Task { [weak self, readLive] in
            let reading = await readLive()
            self?.completeLive(reading, request: request)
        }
    }

    private func startHistoryIfIdle() {
        guard let request = historySlot.admit() else { return }
        Task { [weak self, readHistory] in
            let history = await readHistory(request.before, request.rollback)
            self?.completeHistory(history, request: request)
        }
    }

    private func completeLive(_ reading: BatteryReading?, request: LiveRequest) {
        liveSlot.isActive = false
        if isOpen, !isSleeping, request.generation == liveGeneration, let reading {
            let previousMode = snapshot.mode
            let rollback = state.accept(reading)
            let accepted = state.snapshot
            if rollback {
                historyRevision &+= 1
                requestHistory()
            } else if !request.includesHistory, accepted.mode != .unknown, accepted.mode != previousMode {
                requestHistory()
            }
            if snapshot != accepted { snapshot = accepted }
        }
        startLiveIfIdle()
    }

    private func completeHistory(_ history: BatteryHistory?, request: HistoryRequest) {
        historySlot.isActive = false
        if isOpen, !isSleeping, request.generation == historyGeneration {
            state.accept(history: history)
            publish()
        }
        startHistoryIfIdle()
    }

    private func publish() {
        let accepted = state.snapshot
        if snapshot != accepted { snapshot = accepted }
    }

    static func production() -> BatteryRuntimeMonitor {
        BatteryRuntimeMonitor(readLive: {
            await withCheckedContinuation { continuation in
                liveQueue.async {
                    let sampledAt = Date()
                    continuation.resume(returning: BatteryReader.read(sampledAt: sampledAt))
                }
            }
        }, readHistory: { before, rollback in
            await PowerHistoryLoader.load(readJournal: { PowerHistoryLoader.run() }, before: before, rollback: rollback)
        }, now: { Date() }, installPower: { callback in
            var token: Int32 = 0
            let result = notify_register_dispatch(kIOPSNotifyAnyPowerSource, &token, .main) { _ in
                MainActor.assumeIsolated { callback() }
            }
            guard result == NOTIFY_STATUS_OK else { return nil }
            return { _ = notify_cancel(token) }
        }, installSleepWake: { sleep, wake in
            let notifications = NSWorkspace.shared.notificationCenter
            let sleepObserver = notifications.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { sleep() }
            }
            let wakeObserver = notifications.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { wake() }
            }
            return {
                notifications.removeObserver(sleepObserver)
                notifications.removeObserver(wakeObserver)
            }
        })
    }
}
