import Foundation

private enum JournalEvent {
    case start
    case sleep
    case wake
    case summary

    init?(name: Substring, message: Substring) {
        switch name {
        case "Start" where message.hasPrefix("powerd process is started"):
            self = .start
        case "Sleep" where message.hasPrefix("Entering Sleep state") || message.hasPrefix("Entering DarkWake state"),
             "DarkWake" where message.hasPrefix("DarkWake from "):
            self = .sleep
        case "Wake" where message.hasPrefix("Wake from ") || message.hasPrefix("DarkWake to FullWake "):
            self = .wake
        case "Assertions" where message.hasPrefix("Summary- [System:"):
            self = .summary
        default:
            return nil
        }
    }

    func powerPayload(in message: Substring) -> Substring {
        guard self == .summary else { return message }
        guard let bracket = message.firstIndex(of: "]") else { return "" }
        let payload = message[message.index(after: bracket)...].drop(while: \.isWhitespace)
        return payload.hasPrefix("Using ") ? payload : ""
    }
}

private func readJournalRecords(_ text: String, receive: (JournalEvent, Date, BatterySupply?, Double?) -> Void) {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    formatter.isLenient = false
    let power = (/\bUsing\s+(Batt|AC)\b(?:\s*\(Charge:\s*([0-9]{1,3})%?\))?/).ignoresCase()
    for line in text.split(separator: "\n") {
        let fields = line.dropFirst(25).split(maxSplits: 1, whereSeparator: \.isWhitespace)
        guard fields.count == 2 else { continue }
        let message = fields[1].drop(while: \.isWhitespace)
        guard let event = JournalEvent(name: fields[0], message: message),
              let date = formatter.date(from: String(line.prefix(25))) else { continue }
        let reading = event.powerPayload(in: message).matches(of: power).last
        let supply: BatterySupply? = reading.map { $0.1.lowercased() == "batt" ? .battery : .external }
        let percent = reading?.2.flatMap { Double($0) }.flatMap { (0...100).contains($0) ? $0 : nil }
        receive(event, date, supply, percent)
    }
}

struct BatteryRate: Equatable, Sendable {
    let start: BatteryPoint
    let end: BatteryPoint
    var pointsPerHour: Double {
        abs(end.percent - start.percent) * 3600 / end.date.timeIntervalSince(start.date)
    }
}

struct BatterySession: Equatable, Sendable {
    let startedAt: Date
    let startingPoint: BatteryPoint?
    let lastConfirmedAt: Date
    let isApproximate: Bool
}

struct ClockRollback: Equatable, Sendable {
    let lastBefore: Date
    let firstAfter: Date
}

struct BatteryHistory: Equatable, Sendable {
    let supply: BatterySupply?
    let supplySession: BatterySession?
    let chargingSession: BatterySession?
    let chargeRates: [BatteryRate]
    let drainRates: [BatteryRate]
}

private struct JournalEvidenceProjection {
    private var supply: BatterySupply?
    private var supplySession: BatterySession?
    private var chargingSession: BatterySession?
    private var chargeRates: [BatteryRate] = []
    private var drainRates: [BatteryRate] = []
    private var asleep = false
    private var intervalStart: BatteryPoint?
    private var previous: BatteryPoint?
    private var sampleDate: Date?
    private var samplesAtDate: Set<Double> = []

    var evidence: BatteryHistory {
        BatteryHistory(supply: supply, supplySession: supplySession, chargingSession: chargingSession,
                       chargeRates: chargeRates, drainRates: drainRates)
    }

    mutating func record(_ event: JournalEvent, date: Date, supply next: BatterySupply?, percent: Double?) {
        switch event {
        case .start:
            supply = nil
            supplySession = nil
            resetInterval()
        case .sleep:
            asleep = true
            resetInterval()
        case .wake:
            asleep = false
            resetInterval()
        case .summary:
            break
        }
        guard let next else { return }

        let point = percent.map { BatteryPoint(date: date, percent: $0) }
        if let session = supplySession, supply == next {
            supplySession = BatterySession(startedAt: session.startedAt, startingPoint: session.startingPoint ?? point,
                lastConfirmedAt: date, isApproximate: session.isApproximate)
        } else {
            supplySession = BatterySession(startedAt: date, startingPoint: point, lastConfirmedAt: date,
                                           isApproximate: supply == nil)
            supply = next
            resetInterval()
        }
        guard !asleep, let point else { return }
        observeInterval(point, supply: next)
    }

    private mutating func resetInterval() {
        intervalStart = nil
        previous = nil
        sampleDate = nil
        samplesAtDate.removeAll(keepingCapacity: true)
        chargingSession = nil
    }

    private mutating func observeInterval(_ point: BatteryPoint, supply: BatterySupply) {
        if sampleDate != point.date {
            sampleDate = point.date
            samplesAtDate.removeAll(keepingCapacity: true)
        }
        guard samplesAtDate.insert(point.percent).inserted else { return }
        guard let previous, let intervalStart else {
            self.previous = point
            self.intervalStart = point
            return
        }
        guard previous != point else { return }
        let step = point.percent - previous.percent
        self.previous = point
        if supply == .external ? step <= 0 : step > 0 {
            self.intervalStart = point
            chargingSession = nil
            return
        }
        guard step != 0 else { return }
        if supply == .external {
            chargingSession = BatterySession(startedAt: intervalStart.date, startingPoint: intervalStart,
                                              lastConfirmedAt: point.date, isApproximate: true)
        }
        guard point.date.timeIntervalSince(intervalStart.date) >= 60,
              abs(point.percent - intervalStart.percent) >= 1 else { return }
        let rate = BatteryRate(start: intervalStart, end: point)
        switch supply {
        case .battery: Self.append(rate, to: &drainRates)
        case .external: Self.append(rate, to: &chargeRates)
        }
    }

    private static func append(_ rate: BatteryRate, to rates: inout [BatteryRate]) {
        if rates.last?.end.date == rate.end.date {
            rates[rates.count - 1] = rate
        } else {
            rates.append(rate)
        }
    }
}

private func projectEvidence(_ text: String, before cutoff: Date, rollback: ClockRollback?) -> BatteryHistory {
    var projection = JournalEvidenceProjection()
    var previous: Date?
    var acceptsEpoch = rollback == nil
    readJournalRecords(text) { event, date, supply, percent in
        if rollback == nil, date > cutoff { return }
        if let previous, date < previous {
            projection = JournalEvidenceProjection()
            acceptsEpoch = rollback.map {
                previous > $0.firstAfter && previous <= $0.lastBefore && date <= $0.firstAfter
            } ?? true
        }
        previous = date
        if acceptsEpoch && date <= cutoff {
            projection.record(event, date: date, supply: supply, percent: percent)
        }
    }
    return projection.evidence
}

struct PowerHistory {
    private let history: BatteryHistory

    func evidence() -> BatteryHistory { history }

    init(from text: String, before now: Date, rollback: ClockRollback?) {
        history = projectEvidence(text, before: now, rollback: rollback)
    }
}
