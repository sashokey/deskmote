import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryAbsenceProbes {
    private let registry: InventoryProcesses
    private let source: InventorySources
    private let subscriptions: InventorySubscriptions
    private let work: AsyncWorkScope
    weak var events: InventoryEventReads?

    init(registry: InventoryProcesses, source: InventorySources, subscriptions: InventorySubscriptions,
         work: AsyncWorkScope) {
        self.registry = registry
        self.source = source
        self.subscriptions = subscriptions
        self.work = work
    }

    private(set) var absenceProbeTimers: [pid_t: DispatchWorkItem] = [:]

    func takeDueAbsenceProbes(pid: pid_t) -> [AbsentSeatProbeRequest] {
        guard source.absentSeatReleaseEnabled, var app = registry.apps[pid] else { return [] }
        let now = source.uptimeProvider()
        let due = app.windowOrder
            .compactMap { id -> (CGWindowID, AbsentSeatProbeState)? in
                guard let probe = app.windowsByID[id]?.absentProbe, probe.nextProbeUptime <= now else { return nil }
                return (id, probe)
            }
            .sorted { $0.1.nextProbeUptime < $1.1.nextProbeUptime }
            .prefix(AbsentSeatReleaseDecision.maxProbesPerRead)
        guard !due.isEmpty else { return [] }
        var requests: [AbsentSeatProbeRequest] = []
        for (cgID, state) in due {
            guard let token = app.windowsByID[cgID]?.token,
                  let handle = subscriptions.subscribedElement(pid: pid, cgWindowID: cgID) else {
                app.windowsByID[cgID]?.absentProbe = nil
                continue
            }
            var probe = state
            probe.probeCount += 1
            probe.nextProbeUptime = now + AbsentSeatReleaseDecision.backoff(afterDispatch: probe.probeCount)
            app.windowsByID[cgID]?.absentProbe = probe
            requests.append(AbsentSeatProbeRequest(
                cgWindowID: cgID, seatToken: token, element: AXElementKey(e: handle.element),
                instanceID: handle.instanceID, probeCount: probe.probeCount
            ))
        }
        registry.commitSeats(app)
        return requests
    }

    func hasDueAbsenceProbe(pid: pid_t) -> Bool {
        guard source.absentSeatReleaseEnabled, let app = registry.apps[pid] else { return false }
        let now = source.uptimeProvider()
        return app.windowOrder.contains { (app.windowsByID[$0]?.absentProbe?.nextProbeUptime ?? .infinity) <= now }
    }

    func armAbsenceProbes(pid: pid_t) {
        cancelAbsenceProbeTimer(pid: pid)
        guard source.absentSeatReleaseEnabled, let app = registry.apps[pid] else { return }
        guard let next = app.windowOrder.compactMap({ app.windowsByID[$0]?.absentProbe?.nextProbeUptime }).min() else {
            return
        }
        let delay = next - source.uptimeProvider()
        if delay <= 0 {
            events?.scheduleEventRead(pid: pid, source: .absenceProbe)
            return
        }
        guard delay < 5 else { return }
        let generation = work.generation
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.work.isCurrent(generation) else { return }
                self.absenceProbeTimers.removeValue(forKey: pid)
                self.armAbsenceProbes(pid: pid)
            }
        }
        absenceProbeTimers[pid] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancelAbsenceProbeTimer(pid: pid_t) {
        absenceProbeTimers.removeValue(forKey: pid)?.cancel()
    }

    func clearFirstHiddenMarks(pid: pid_t) {
        guard var app = registry.apps[pid] else { return }
        var touched = false
        for id in app.windowOrder where app.windowsByID[id]?.absentProbe?.firstHidden != nil
            || app.windowsByID[id]?.absentProbe?.tentativeTabReplacement != nil {
            app.windowsByID[id]?.absentProbe?.firstHidden = nil
            app.windowsByID[id]?.absentProbe?.tentativeTabReplacement = nil
            touched = true
        }
        if touched { registry.commitSeats(app) }
    }

    func stop() {
        for item in absenceProbeTimers.values { item.cancel() }
        absenceProbeTimers.removeAll()
    }
}
