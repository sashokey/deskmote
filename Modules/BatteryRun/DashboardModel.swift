import Foundation

struct DashboardField: Equatable {
    let label: String
    let value: String
    let caption: String?
}

struct DashboardModel {
    let snapshot: BatteryRuntimeSnapshot

    private static let pending = "Calculating…"

    var percent: String {
        snapshot.reading.map { Self.percent($0.point.percent.rounded(.towardZero)) } ?? "—"
    }

    var status: String {
        switch snapshot.mode {
        case .unknown: "Power Readings"
        case .battery: "On Battery"
        case .charging: "Charging"
        case .external, .completed: "External Power"
        }
    }

    var asOf: String? {
        snapshot.reading.map { "As of \(Self.date($0.point.date))" }
    }

    var batterySymbol: String {
        if snapshot.mode == .charging { return "battery.100percent.bolt" }
        let percent = snapshot.reading?.point.percent ?? 0
        let symbolLevel = Int((percent / 25).rounded()) * 25
        return "battery.\(symbolLevel)percent"
    }

    var estimates: [DashboardField] {
        let labels: (String, String) = switch snapshot.mode {
        case .charging, .completed: ("Time to Full", "0% → 100%")
        case .external: ("If Unplugged", "100% → 0%")
        case .battery, .unknown: ("Remaining to 0%", "100% → 0%")
        }
        return [estimate(label: labels.0, value: snapshot.remaining), estimate(label: labels.1, value: snapshot.fullCycle)]
    }

    var session: [DashboardField] {
        let labels: (String, String, String) = switch snapshot.mode {
        case .charging: ("Charging started", "Charging elapsed", "Charge added")
        case .external, .completed: ("Power connected", "Connected elapsed", "Charge change")
        case .battery, .unknown: ("Discharge started", "Discharge elapsed", "Charge used")
        }
        let session = snapshot.session
        let started = session.map { ($0.isApproximate ? "≈ " : "") + Self.date($0.startedAt) }
        let startingCharge = session.flatMap { session in
            session.startingPoint.map {
                ($0.date > session.startedAt ? "≈ " : "") + Self.percent($0.percent)
            }
        }
        let elapsed = session.flatMap { session in
            snapshot.reading.map { $0.point.date.timeIntervalSince(session.startedAt) }
        }
        return [row(labels.0, started), row("Starting charge", startingCharge),
                row(labels.1, DurationText.string(elapsed)), row(labels.2, chargeChange)]
    }

    var forecast: [DashboardField] {
        let rate = snapshot.rate
        let native = rate == nil && snapshot.remaining?.source == .macOS ? snapshot.firstNativeEstimate : nil
        let start = rate?.start ?? native
        let finish = rate?.end ?? snapshot.reading?.point
        let elapsed = start.flatMap { start in finish.map { $0.date.timeIntervalSince(start.date) } }
        let rateText = rate.map { $0.pointsPerHour.formatted(.number.precision(.fractionLength(0...1))) + " pp/h" }
        return [
            row(native == nil ? "Forecast start time" : "First macOS Estimate", start.map { Self.date($0.date) }),
            row("Charge at forecast start", start.map { Self.percent($0.percent) }),
            row("Forecast elapsed", DurationText.string(elapsed)),
            row(isChargeForecast ? "Average charge rate" : "Average drain", rateText),
        ]
    }

    private var isChargeForecast: Bool { snapshot.mode == .charging || snapshot.mode == .completed }

    private var chargeChange: String? {
        guard let initial = snapshot.session?.startingPoint?.percent,
              let current = snapshot.reading?.point.percent else { return nil }
        let change = current - initial
        switch snapshot.mode {
        case .charging: return Self.percent(max(0, change))
        case .battery: return Self.percent(max(0, -change))
        case .external, .completed:
            let magnitude = Self.percent(abs(change))
            guard magnitude != "0%" else { return magnitude }
            return (change < 0 ? "−" : "+") + magnitude
        case .unknown: return nil
        }
    }

    private func estimate(label: String, value: BatteryEstimate?) -> DashboardField {
        let caption: String? = switch value?.source {
        case .macOS?: isChargeForecast ? "macOS · current charge target" : "macOS"
        case .measured?: isChargeForecast ? "Measured charge" : "Measured discharge"
        case .lastMeasured?: isChargeForecast ? "Last measured charge" : "Last measured discharge"
        case .boundary?, nil: nil
        }
        return DashboardField(label: label, value: DurationText.string(value?.seconds), caption: caption)
    }

    private func row(_ label: String, _ value: String?) -> DashboardField {
        DashboardField(label: label, value: value ?? Self.pending, caption: nil)
    }

    private static func percent(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(0))) + "%"
    }

    private static func date(_ value: Date) -> String {
        value.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
}

enum DurationText {
    static func string(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite, seconds >= 0, seconds < Double(Int.max) / 60 else { return "Calculating…" }
        if seconds == 0 { return "0m" }
        if seconds < 60 { return "<1m" }
        let minutes = Int(seconds / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h \(minutes % 60)m" }
        return "\(hours / 24)d \(hours % 24)h"
    }
}
