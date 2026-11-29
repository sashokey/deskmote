import Foundation

private let journalStart = Date(timeIntervalSince1970: 1_704_067_200)

func journalReading(_ seconds: Int, _ source: String, _ percent: Int? = nil) -> String {
    let hour = seconds / 3600
    let minute = seconds / 60 % 60
    let second = seconds % 60
    let time = String(format: "%02d:%02d:%02d", hour, minute, second)
    let charge = percent.map { " (Charge: \($0)%)" } ?? ""
    return "2024-01-01 \(time) +0000 Assertions Summary- [System: kCPU] Using \(source)\(charge)"
}

let journalProjectionTests = [
    TestCase(name: "Journal projection does not replay duplicate points within a second") {
        let replay = replayEvidence([
            journalReading(0, "Batt", 80), journalReading(60, "Batt", 79),
            journalReading(60, "Batt", 78), journalReading(60, "Batt", 79),
        ])
        try expect(replay.drainRates.count == 1 && replay.drainRates.last?.end.percent == 78,
                   "one timestamp retains its last distinct point")
        try expectNear(replay.drainRates.last?.pointsPerHour, 120, "duplicate percentages do not reset progress")
    },
    TestCase(name: "Journal projection admits a matching full-wake point in the same second") {
        let replay = replayEvidence([
            "2024-01-01 00:00:00 +0000 DarkWake DarkWake from sleep Using Batt (Charge: 80%)",
            "2024-01-01 00:00:00 +0000 Wake DarkWake to FullWake from sleep Using Batt (Charge: 80%)",
            journalReading(60, "Batt", 79),
        ])
        try expect(replay.drainRates.last?.start.percent == 80, "full wake can anchor at the same timestamp and charge")
    },
    TestCase(name: "Journal projection reads column-padded pmset wake and assertion lines") {
        let replay = replayEvidence([
            "2024-01-01 00:00:00 +0000 Assertions           Summary- [System: PrevIdle] Using Batt(Charge: 92)",
            "2024-01-01 00:01:00 +0000 Sleep                Entering Sleep state Using Batt (Charge: 90%)",
            "2024-01-01 00:10:00 +0000 DarkWake             DarkWake from sleep Using Batt (Charge: 85%)",
            "2024-01-01 00:11:00 +0000 Wake                 DarkWake to FullWake from sleep Using Batt (Charge: 80%)",
            "2024-01-01 00:31:00 +0000 Assertions           Summary- [System: PrevIdle] Using Batt(Charge: 70)",
        ])
        try expect(replay.supply == .battery && replay.supplySession?.startingPoint?.percent == 92,
                   "padding does not hide physical source evidence")
        try expect(replay.drainRates.last?.start.percent == 80 && replay.drainRates.last?.end.percent == 70,
                   "full wake supplies the awake baseline and the summary supplies the endpoint")
        try expectNear(replay.drainRates.last?.pointsPerHour, 30, "actual row syntax yields a dated rate")
    },
    TestCase(name: "Journal projection uses first and last logged points for both directions") {
        let discharge = replayEvidence([journalReading(0, "Batt", 80), journalReading(60, "Batt", 79), journalReading(1200, "Batt", 70)])
        let charging = replayEvidence([journalReading(0, "AC", 70), journalReading(60, "AC", 71), journalReading(1200, "AC", 80)])
        for rate in [discharge.drainRates.last, charging.chargeRates.last] {
            try expect(rate?.start.date == journalStart && rate?.end.date == journalTime(1200), "first and last points own the interval")
            try expectNear(rate?.pointsPerHour, 30, "last measured rate uses those points")
        }
    },
    TestCase(name: "Journal projection has a minimum of one point and sixty seconds") {
        for (source, end) in [("Batt", 69), ("AC", 71)] {
            func rates(_ time: Int, _ charge: Int) -> [BatteryRate] {
                let evidence = replayEvidence([journalReading(0, source, 70), journalReading(time, source, charge)])
                return evidence.drainRates + evidence.chargeRates
            }
            try expect(rates(59, end).isEmpty, "59 seconds is insufficient")
            try expect(rates(60, end).count == 1, "60 seconds and one point qualify")
            try expect(rates(60, 70).isEmpty, "same charge supplies no forecast")
        }
    },
    TestCase(name: "Journal projection remains dated when the window opens hours later") {
        let log = [journalReading(0, "Batt", 80), journalReading(1200, "Batt", 70)]
        try expect(replayEvidence(log, cutoff: 1200) == replayEvidence(log), "later cutoff does not move observed dates")
    },
    TestCase(name: "Journal projection isolates same-second source transitions") {
        let lines = [journalReading(0, "Batt", 90), journalReading(600, "Batt", 80), journalReading(600, "AC")]
        let ac = replayEvidence(lines)
        try expect(ac.supply == .external && ac.supplySession?.startingPoint == nil && ac.chargingSession == nil,
                   "same-second source-only AC does not inherit the battery charge")
        let resumed = replayEvidence(lines + [journalReading(700, "Batt", 79), journalReading(760, "Batt", 78)])
        try expect(resumed.supplySession?.startingPoint?.percent == 79 && resumed.supplySession?.isApproximate == false,
                   "the switch dates a new physical session")
        let incomplete = replayEvidence(lines + [journalReading(700, "Batt"), journalReading(760, "Batt", 78)])
        try expect(incomplete.supplySession?.startedAt == journalTime(700)
                   && incomplete.supplySession?.startingPoint?.date == journalTime(760), "source and charge dates remain independent")
    },
    TestCase(name: "Journal projection separates daemon starts and clock epochs") {
        let earlier = [journalReading(0, "Batt", 90), journalReading(1200, "Batt", 80)]
        let rollback = replayEvidence(earlier + [journalReading(600, "Batt", 75)])
        try expect(rollback.supplySession?.startingPoint?.percent == 75 && rollback.drainRates.isEmpty,
                   "a new clock epoch clears expired samples")
        let restart = replayEvidence(earlier + ["2024-01-01 00:21:00 +0000 Start powerd process is started", journalReading(1320, "Batt", 75)])
        try expect(restart.supplySession?.startingPoint?.percent == 75 && restart.drainRates.last?.end.date == journalTime(1200),
                   "a daemon restart starts a new interval and retains the earlier earned rate")
    },
    TestCase(name: "Journal projection ignores future and unrelated records before updating chronology") {
        let lines = [journalReading(0, "Batt", 80), journalReading(7200, "AC", 100),
                     "2024-01-01 01:00:00 +0000 Wake Requests Using AC",
                     "2024-01-01 01:00:00 +0000 Sleep Unrecognized event Using AC (Charge: 99%)",
                     "2024-01-01 01:00:00 +0000 Assertions Created description Using AC (Charge: 99%)",
                     journalReading(1200, "Batt", 70)]
        try expectNear(replayEvidence(lines, cutoff: 4000).drainRates.last?.pointsPerHour, 30, "future and unrelated lines cannot reset the epoch")
        try expect(replayEvidence(["unparseable journal"]).supply == nil, "unrecognized records cannot establish a source")
        let badCharge = replayEvidence([journalReading(0, "AC", 101)])
        try expect(badCharge.supply == .external && badCharge.supplySession?.startingPoint == nil, "charge above 100 is unavailable")
        let zero = replayEvidence([journalReading(0, "Batt", 0)])
        try expect(zero.supplySession?.startingPoint?.percent == 0, "a valid zero is preserved")
    },
    TestCase(name: "Journal projection starts the new interval after full wake in file order") {
        let older = [journalReading(0, "Batt", 90), journalReading(600, "Batt", 80)]
        let sleep = "2024-01-01 00:11:00 +0000 Sleep Entering Sleep state Using Batt (Charge: 79%)"
        let darkWake = "2024-01-01 00:20:00 +0000 DarkWake DarkWake from Normal Sleep Using Batt (Charge: 78%)"
        let wake = "2024-01-01 00:20:00 +0000 Wake DarkWake to FullWake from Normal Sleep"
        let waiting = replayEvidence(older + [sleep, darkWake, wake])
        try expect(waiting.supplySession?.startingPoint?.percent == 90
                   && waiting.drainRates.last?.end.date == journalTime(600), "sleep keeps the physical session and only earned rates")
        let awake = replayEvidence(older + [sleep, darkWake, wake, journalReading(1200, "Batt", 77), journalReading(1260, "Batt", 76)])
        try expect(awake.drainRates.last?.start.percent == 77 && awake.drainRates.last?.end.date == journalTime(1260),
                   "first awake event in the same second can anchor")
        let asleep = replayEvidence(older + [sleep, journalReading(720, "Batt", 78), journalReading(780, "Batt", 77)])
        try expect(asleep.drainRates == waiting.drainRates, "summaries before full wake earn no rate")
    },
    TestCase(name: "Journal projection separates AC plateaus and direction reversals") {
        let gain = [journalReading(0, "AC", 70), journalReading(600, "AC", 80)]
        try expect(replayEvidence(gain + [journalReading(600, "AC", 80)]).chargingSession != nil, "a duplicate is not a plateau")
        let paused = replayEvidence(gain + [journalReading(660, "AC", 80)])
        try expect(paused.chargingSession == nil && paused.chargeRates.last?.end.date == journalTime(600),
                   "a real plateau ends charging evidence and preserves its most recent rate")
        let decline = replayEvidence(gain + [journalReading(660, "AC", 79), journalReading(720, "AC", 80)])
        try expect(decline.chargeRates.last?.start.percent == 79, "an AC decline restarts directional evidence")
        let rise = replayEvidence([journalReading(0, "Batt", 90), journalReading(60, "Batt", 89),
                                   journalReading(120, "Batt", 90), journalReading(180, "Batt", 89)])
        try expect(rise.drainRates.last?.start.date == journalTime(120), "an increase restarts discharge evidence")
    },
    TestCase(name: "Journal projection retains the measured rate at a full plateau and sleep") {
        let gain = [journalReading(0, "AC", 90), journalReading(600, "AC", 100)]
        let earned = replayEvidence(gain)
        try expectNear(earned.chargeRates.last?.pointsPerHour, 60, "the gain to 100% remains measured")
        let steady = replayEvidence(gain + [journalReading(660, "AC", 100)])
        let asleep = replayEvidence(gain + ["2024-01-01 00:11:00 +0000 Sleep Entering Sleep state Using AC (Charge: 100%)"])
        try expect(steady.chargeRates == earned.chargeRates && asleep.chargeRates == earned.chargeRates
                   && steady.chargingSession == nil && asleep.chargingSession == nil,
                   "plateau and sleep do not add new active charging evidence")
    },
]

private func replayEvidence(_ lines: [String], cutoff: Int = 86_399, rollback: ClockRollback? = nil) -> BatteryHistory {
    PowerHistory(from: lines.joined(separator: "\n"),
                 before: journalStart.addingTimeInterval(Double(cutoff)), rollback: rollback).evidence()
}

private func journalTime(_ seconds: Int) -> Date {
    journalStart.addingTimeInterval(Double(seconds))
}

let batteryRewriteHistoryTests = [
    TestCase(name: "Battery Rewrite History replay-duplicate") {
        let reading = replayEvidence([
            journalReading(0, "Batt", 80), journalReading(60, "Batt", 79),
            journalReading(60, "Batt", 78), journalReading(60, "Batt", 79), journalReading(120, "Batt", 77),
        ])
        try expect(reading.drainRates.last?.start.date == journalTime(0),
                   "a duplicate percentage in the same second cannot create a reversal")
        try expectNear(reading.drainRates.last?.pointsPerHour, 90, "one sample per timestamp retains the measured interval")
    },
    TestCase(name: "Battery Rewrite History true-rates") {
        let evidence = replayEvidence([
            journalReading(0, "Batt", 80), journalReading(1200, "Batt", 70),
            journalReading(1260, "AC", 50), journalReading(2460, "AC", 60),
        ])
        try expectNear(evidence.drainRates.last?.pointsPerHour, 30, "20 minutes of discharge earn 30 pp/h")
        try expectNear(evidence.chargeRates.last?.pointsPerHour, 30, "20 minutes of charging earn 30 pp/h")
        try expect(evidence.drainRates.last?.end.date == journalTime(1200), "the AC transition bounds the drain endpoint")
        try expect(evidence.chargeRates.last?.start.date == journalTime(1260), "AC has its own charge start")
    },
    TestCase(name: "Battery Rewrite History plateau") {
        let initial = [journalReading(0, "AC", 50), journalReading(1200, "AC", 60), journalReading(2400, "AC", 60)]
        let plateau = replayEvidence(initial)
        try expect(plateau.chargeRates.last?.end.date == journalTime(1200), "a plateau cannot advance an earned endpoint")
        try expect(plateau.chargingSession == nil, "a plateau ends the tentative AC charging interval")
        let resumed = replayEvidence(initial + [journalReading(3000, "AC", 61)])
        try expect(resumed.chargeRates.last?.start.date == journalTime(2400), "the flat observation seeds the next interval")
        try expectNear(resumed.chargeRates.last?.pointsPerHour, 6, "only the new AC gain earns the next rate")
    },
    TestCase(name: "Battery Rewrite History discontinuities") {
        let initial = [journalReading(0, "Batt", 90), journalReading(1200, "Batt", 87)]
        let reversal = replayEvidence(initial + [journalReading(1300, "Batt", 88), journalReading(1340, "Batt", 87)])
        try expect(reversal.drainRates.last?.end.date == journalTime(1200), "a reversal cannot earn a cross-boundary rate")
        let restarted = replayEvidence(initial + [
            "2024-01-01 00:21:00 +0000 Start powerd process is started",
            journalReading(1320, "Batt", 80), journalReading(1350, "Batt", 79),
        ])
        try expect(restarted.drainRates.last?.end.date == journalTime(1200), "daemon restart preserves only previously earned evidence")
        let wake = replayEvidence(initial + [
            "2024-01-01 00:21:00 +0000 Sleep Entering Sleep state Using Batt (Charge: 85%)",
            "2024-01-01 00:22:00 +0000 Wake Wake from Normal Sleep Using Batt (Charge: 75%)",
            journalReading(1350, "Batt", 74),
        ])
        try expect(wake.drainRates.last?.end.date == journalTime(1200), "sleep and wake break rate continuity")
    },
    TestCase(name: "Battery Rewrite History asleep") {
        let evidence = replayEvidence([
            journalReading(0, "Batt", 80), journalReading(1200, "Batt", 70),
            "2024-01-01 00:25:00 +0000 Sleep Entering Sleep state Using Batt (Charge: 69%)",
            journalReading(1620, "Batt", 67),
            "2024-01-01 00:30:00 +0000 DarkWake DarkWake from Normal Sleep Using Batt (Charge: 66%)",
            journalReading(2100, "Batt", 60),
            "2024-01-01 00:40:00 +0000 Wake DarkWake to FullWake from Normal Sleep Using Batt",
            journalReading(2700, "Batt", 59),
        ])
        try expect(evidence.drainRates.count == 1 && evidence.drainRates.last?.end.date == journalTime(1200),
                   "sleep, DarkWake and the first full-wake reading cannot earn a rate")
    },
    TestCase(name: "Battery Rewrite History source-only") {
        let evidence = replayEvidence([journalReading(0, "Batt", 80), journalReading(300, "AC"), journalReading(600, "AC")])
        try expect(evidence.supply == .external, "source-only records can confirm AC")
        try expect(evidence.supplySession?.startedAt == journalTime(300), "the connection time is known")
        try expect(evidence.supplySession?.lastConfirmedAt == journalTime(600), "later source-only records confirm the segment")
        try expect(evidence.supplySession?.startingPoint == nil && evidence.chargingSession == nil,
                   "no measurement implies neither starting charge nor charging evidence")
        let delayedCharge = replayEvidence([journalReading(0, "Batt", 80), journalReading(300, "AC"),
                                            journalReading(600, "AC", 80)])
        try expect(delayedCharge.supplySession?.isApproximate == false
                   && delayedCharge.supplySession?.startingPoint?.date == journalTime(600),
                   "a later first charge does not make the confirmed connection time approximate")
    },
    TestCase(name: "Battery Rewrite History rollback") {
        let rollback = ClockRollback(lastBefore: journalTime(45_600), firstAfter: journalTime(42_600))
        let cutoff = journalTime(42_900)
        let baseline = [journalReading(42_000, "Batt", 70), journalReading(45_000, "Batt", 69), journalReading(42_600, "Batt", 68)]
        let first = replayEvidence(baseline, cutoff: 42_900, rollback: rollback)
        try expect(first.drainRates.isEmpty && first.supplySession?.startedAt == rollback.firstAfter,
                   "the new epoch cannot borrow a rate or start from the older segment")
        let journal = (baseline + [journalReading(42_840, "Batt", 67)]).joined(separator: "\n")
        let replay = PowerHistory(from: journal, before: cutoff, rollback: rollback).evidence()
        try expect(replay.drainRates.last?.start.date == rollback.firstAfter, "the rate starts in the new epoch")
        try expectNear(replay.drainRates.last?.pointsPerHour, 15, "only the post-rollback points earn the rate")
    },
    TestCase(name: "Battery Rewrite History latest-descent-wins") {
        let rollback = ClockRollback(lastBefore: journalTime(45_600), firstAfter: journalTime(42_600))
        let evidence = replayEvidence([
            journalReading(43_800, "Batt", 85), journalReading(41_700, "Batt", 70),
            journalReading(41_940, "Batt", 69), journalReading(45_900, "Batt", 70),
            journalReading(42_600, "Batt", 60), journalReading(42_840, "Batt", 59),
        ], cutoff: 42_900, rollback: rollback)
        try expect(evidence.supply == nil && evidence.supplySession == nil && evidence.drainRates.isEmpty,
                   "the earlier qualifying descent cannot rescue an invalid latest boundary")
    },
]
