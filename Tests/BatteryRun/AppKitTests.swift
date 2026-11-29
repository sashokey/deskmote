import AppKit
import Foundation

@MainActor
func visibleText(in view: NSView) -> [String] {
    visibleTextFields(in: view).map(\.stringValue)
}

@MainActor
private func visibleTextFields(in view: NSView) -> [NSTextField] {
    guard !view.isHidden else { return [] }
    return (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap { visibleTextFields(in: $0) }
}

@MainActor
private func testBatteryController() -> BatteryWindowController {
    BatteryWindowController(monitor: BatteryRuntimeMonitor(readLive: { nil }, readHistory: { _, _ in nil },
        now: { Date() }, installPower: { _ in nil }, installSleepWake: { _, _ in nil }))
}

private func batterySnapshot(_ reading: BatteryReading?, history: BatteryHistory? = nil) -> BatteryRuntimeSnapshot {
    var state = BatteryRuntimeState()
    state.accept(history: history)
    if let reading { state.accept(reading) }
    return state.snapshot
}

@MainActor
private func containsScrollView(_ view: NSView) -> Bool {
    view is NSScrollView || view.subviews.contains(where: containsScrollView)
}

let batteryRewriteAppKitTests = [
    TestCase(name: "Battery Rewrite AppKit fixed-geometry") {
        try MainActor.assumeIsolated {
            let controller = testBatteryController()
            guard let window = controller.window else { throw TestFailure.failed("missing Battery Run window") }
            defer { window.close() }
            let samples: [BatteryReading?] = [nil, batteryReading(1000, 60), batteryReading(1100, 60, .external, charging: true),
                batteryReading(1200, 80, .external), batteryReading(1300, 100, .external, charged: true)]
            for sample in samples {
                controller.dashboard.update(model: DashboardModel(snapshot: batterySnapshot(sample)))
                window.layoutIfNeeded()
                try expect(window.contentLayoutRect.size == NSSize(width: 520, height: 756), "the usable content has the approved size")
                try expect(!window.styleMask.contains(.resizable), "the user cannot resize the window")
                try expect(window.standardWindowButton(.zoomButton)?.isEnabled != true, "fixed-size window disables zoom")
                try expect(!containsScrollView(controller.dashboard), "all sections fit without scrolling")
                try expect(!window.isVisible, "the fixture stays offscreen")
            }
            try expect(window.title == "Show Battery Runtime Estimates", "the existing title survives")
            try expect(window.toolbar?.items.contains { $0.label == "Refresh Battery Data" } == true,
                       "the native toolbar keeps its refresh command")
        }
    },
    TestCase(name: "Battery Rewrite AppKit every-row-fits") {
        try MainActor.assumeIsolated {
            let controller = testBatteryController()
            guard let window = controller.window else { throw TestFailure.failed("missing Battery Run window") }
            defer { window.close() }
            let rate = BatteryRate(start: batteryPoint(0, 99), end: batteryPoint(200_000, 98))
            let history = BatteryHistory(supply: nil, supplySession: nil, chargingSession: nil, chargeRates: [], drainRates: [rate])
            let snapshots = [
                batterySnapshot(nil),
                batterySnapshot(batteryReading(250_000, 99.4), history: history),
                batterySnapshot(batteryReading(1_934_278, 50, .external, charging: true, eta: 310_000)),
                batterySnapshot(batteryReading(250_000, 80, .external), history: history),
                batterySnapshot(batteryReading(250_000, 100, .external, charged: true)),
            ]
            for snapshot in snapshots {
                let model = DashboardModel(snapshot: snapshot)
                controller.dashboard.update(model: model)
                window.layoutIfNeeded()
                controller.dashboard.layoutSubtreeIfNeeded()
                let renderedFields = visibleTextFields(in: controller.dashboard).filter { !$0.stringValue.isEmpty }
                let textFrames = renderedFields.map { $0.convert($0.bounds, to: nil) }
                try expect(renderedFields.count >= 24, "estimate values, all detail rows and their headings exist")
                try expect(textFrames.allSatisfy { window.contentLayoutRect.contains($0) }, "all estimate and detail text is visible")
                for field in renderedFields {
                    try expect(field.frame.width > 0 && field.frame.height > 0, "no visible label can be zero-sized")
                    try expect(field.fittingSize.width <= field.bounds.width + 0.5
                               && field.fittingSize.height <= field.bounds.height + 0.5, "\(field.stringValue) fits its field")
                }
                let actual = visibleText(in: controller.dashboard)
                for field in model.estimates + model.session + model.forecast {
                    try expect(actual.contains(field.label) && actual.contains(field.value), "the model row is rendered")
                    if let caption = field.caption { try expect(actual.contains(caption), "the source caption is rendered") }
                }
            }
        }
    },
    TestCase(name: "Battery Rewrite AppKit exact-copy") {
        let charging = DashboardModel(snapshot: batterySnapshot(batteryReading(1500, 60, .external, charging: true, eta: 4200)))
        try expect(charging.status == "Charging", "actively charging uses Charging")
        try expect(charging.estimates == [
            DashboardField(label: "Time to Full", value: "1h 10m", caption: "macOS · current charge target"),
            DashboardField(label: "0% → 100%", value: "Calculating…", caption: nil),
        ], "the charge target caption cannot be attached to the missing full cycle")
        let paused = DashboardModel(snapshot: batterySnapshot(batteryReading(1500, 80, .external, charged: true)))
        try expect(paused.status == "External Power" && paused.estimates.first?.label == "If Unplugged",
                   "an 80% pause is an unplugged projection")
        let charge = BatteryRate(start: batteryPoint(0, 50), end: batteryPoint(1200, 60))
        let measured = BatteryHistory(supply: nil, supplySession: nil, chargingSession: nil, chargeRates: [charge], drainRates: [])
        let completed = batteryReading(2000, 100, .external, charged: true)
        let full = DashboardModel(snapshot: batterySnapshot(completed, history: measured))
        try expect(full.estimates.first?.value == "0m" && full.estimates.last?.value == "3h 20m"
                   && full.estimates.last?.caption == "Last measured charge", "known completion uses its last charge projection")
        try expect(full.session.first?.label == "Power connected" && full.forecast.last?.label == "Average charge rate",
                   "completion uses external session labels and charge forecast labels")
        let onlyDrain = BatteryHistory(supply: nil, supplySession: nil, chargingSession: nil, chargeRates: [],
            drainRates: [BatteryRate(start: batteryPoint(0, 90), end: batteryPoint(1200, 80))])
        let pending = DashboardModel(snapshot: batterySnapshot(completed, history: onlyDrain))
        try expect(pending.estimates.last?.value == "Calculating…" && pending.forecast.last?.value == "Calculating…"
                   && pending.forecast.last?.label == "Average charge rate", "drain evidence cannot supply the charging forecast")
        let empty = DashboardModel(snapshot: batterySnapshot(nil))
        try expect(empty.status == "Power Readings" && empty.asOf == nil
                   && empty.estimates.allSatisfy { $0.value == "Calculating…" }, "an undated initial window uses pending values")
    },
    TestCase(name: "Battery Rewrite AppKit source-timestamps") {
        let first = batteryReading(1200, 64.4, eta: 3600)
        let current = batteryReading(1800, 63.9, eta: 3000)
        var state = BatteryRuntimeState()
        state.accept(first)
        state.accept(current)
        let native = DashboardModel(snapshot: state.snapshot)
        let sampleDate = current.point.date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        try expect(native.percent == "63%" && native.asOf == "As of \(sampleDate)", "As of and charge describe the latest live reading")
        try expect(native.forecast.first?.label == "First macOS Estimate"
                   && native.forecast[2].value == "10m"
                   && native.forecast[3].value == "Calculating…", "native forecast retains its first point without a measured rate")
        let earlier = BatteryRate(start: batteryPoint(0, 80), end: batteryPoint(1200, 70))
        state.accept(history: BatteryHistory(supply: nil, supplySession: nil, chargingSession: nil, chargeRates: [], drainRates: [earlier]))
        let measured = DashboardModel(snapshot: state.snapshot)
        try expect(measured.forecast.first?.label == "Forecast start time" && measured.forecast[2].value == "20m",
                   "measured forecast shows its actual observed span")
        let connection = BatterySession(startedAt: batteryPoint(0, 0).date, startingPoint: batteryPoint(60, 70),
            lastConfirmedAt: batteryPoint(600, 68).date, isApproximate: false)
        let external = DashboardModel(snapshot: batterySnapshot(batteryReading(700, 68, .external),
            history: BatteryHistory(supply: .external, supplySession: connection, chargingSession: nil, chargeRates: [], drainRates: [])))
        try expect(external.session[0].value.hasPrefix("≈ ") == false && external.session[1].value == "≈ 70%"
                   && external.session[3].value == "−2%", "a later starting charge is qualified independently of confirmed connection time")
    },
    TestCase(name: "Battery Rewrite AppKit close-and-reopen") {
        try MainActor.assumeIsolated {
            var starts = 0
            var stops = 0
            let monitor = BatteryRuntimeMonitor(readLive: { nil }, readHistory: { _, _ in nil },
                now: { Date() }, installPower: { _ in starts += 1; return { stops += 1 } },
                installSleepWake: { _, _ in nil })
            let controller = BatteryWindowController(monitor: monitor)
            guard let window = controller.window else { throw TestFailure.failed("missing Battery Run window") }
            defer { window.close() }
            try expect(starts == 0, "constructing an offscreen controller installs no observer")
            controller.didPresent()
            controller.didPresent()
            try expect(starts == 1 && monitor.isOpen, "repeat presentation reuses the live observer")
            window.close()
            try expect(stops == 1 && !monitor.isOpen, "closing removes the active observer")
            controller.didPresent()
            try expect(starts == 2 && monitor.isOpen && controller.window === window, "reopening starts once on the same window")
        }
    },
    TestCase(name: "Battery Rewrite AppKit short-display") {
        try MainActor.assumeIsolated {
            let position = BatteryWindowController.topLeftPlacement(frameSize: NSSize(width: 520, height: 798),
                visibleFrame: NSRect(x: 20, y: 30, width: 460, height: 620))
            try expect(position == NSPoint(x: 20, y: 650), "oversized frame keeps its fixed size and a reachable title bar")
        }
    },
]
