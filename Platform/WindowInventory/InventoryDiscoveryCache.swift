import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryDiscoveryCache {
    private let source: InventorySources

    init(source: InventorySources) {
        self.source = source
    }

    var scanGateEnabled: Bool { source.scanGateEnabled }
    private(set) var scanMemos: [pid_t: ScanProbeGateDecision.Memo] = [:]
    private(set) var scanDirtyPIDs: Set<pid_t> = []
    private(set) var lastFullScanUptime: TimeInterval?
    private(set) var scanCandidateCache: [(pid: pid_t, bundleID: String?)]?

    private(set) var isScanningCandidates = false

    private(set) var pollRevision: UInt64 = 0

    private(set) var lastOnScreenPollAt: ContinuousClock.Instant?

    var onScreenProbes: [pid_t: OnScreenProbe] = [:]

    struct OnScreenProbe {
        private static let retryDelays: [TimeInterval] = [0.5, 1, 2, 5]
        let windows: Set<CGWindowID>
        let attempt: Int
        let nextReadAt: TimeInterval

        init(windows: Set<CGWindowID>, previous: Self?, now: TimeInterval) {
            let lastAttempt = previous?.windows == windows ? previous?.attempt ?? -1 : -1
            attempt = min(lastAttempt + 1, Self.retryDelays.count - 1)
            self.windows = windows
            nextReadAt = now + Self.retryDelays[attempt]
        }
    }

    func retryOmittedWindows(pid: pid_t, observed: [AXWindowSnapshot], tracked: AppEntry? = nil) {
        guard let probe = onScreenProbes[pid] else { return }
        let observedIDs = Set(observed.compactMap(\.cgWindowID))
        if probe.windows.contains(where: { tracked?.windowsByID[$0] == nil && !observedIDs.contains($0) }) {
            onScreenProbes[pid] = nil
        }
    }

    func invalidate(_ pid: pid_t) {
        scanDirtyPIDs.insert(pid)
        scanCandidateCache = nil
    }

    func acknowledge(_ pid: pid_t) { scanDirtyPIDs.remove(pid) }

    func recordFullScan(at uptime: TimeInterval) { lastFullScanUptime = uptime }

    func replaceCandidates(_ candidates: [(pid: pid_t, bundleID: String?)]) {
        scanCandidateCache = candidates
    }

    func beginScan() -> UInt64 {
        isScanningCandidates = true
        return pollRevision
    }

    func finishScan() { isScanningCandidates = false }

    func recordPoll(at time: ContinuousClock.Instant?) {
        pollRevision &+= 1
        lastOnScreenPollAt = time
    }

    func clearPollEvidence() {
        onScreenProbes.removeAll()
        scanMemos = scanMemos.filter { $0.value.pollExpiry == nil }
    }

    func remember(_ memo: ScanProbeGateDecision.Memo?, for pid: pid_t) {
        scanMemos[pid] = memo
    }

    func forget(_ pid: pid_t) {
        onScreenProbes[pid] = nil
        scanMemos.removeValue(forKey: pid)
        scanDirtyPIDs.remove(pid)
        scanCandidateCache = nil
    }

    func reset() {
        onScreenProbes.removeAll()
        isScanningCandidates = false
        scanMemos.removeAll()
        scanDirtyPIDs.removeAll()
        lastFullScanUptime = nil
        scanCandidateCache = nil
    }
}

@MainActor
final class InventoryDiscovery {
    private let admission: InventoryAdmission
    private let eligibility: InventoryEligibility
    private let history: InventoryCaptureHistory
    private let publication: InventoryPublication
    private let registry: InventoryProcesses
    private let scanState: InventoryDiscoveryCache
    private let source: InventorySources
    private let work: AsyncWorkScope

    init(admission: InventoryAdmission, eligibility: InventoryEligibility,
         history: InventoryCaptureHistory, publication: InventoryPublication,
         registry: InventoryProcesses, scanState: InventoryDiscoveryCache, source: InventorySources,
         work: AsyncWorkScope) {
        self.admission = admission
        self.eligibility = eligibility
        self.history = history
        self.publication = publication
        self.registry = registry
        self.scanState = scanState
        self.source = source
        self.work = work
    }

    func scanNonAdmittedApps(cgSnapshot: AppTrackerCGWindowSnapshot? = nil, onScreenPIDs: Set<pid_t>? = nil,
                                     poll: AppTrackerCGWindowSnapshot? = nil) {
        guard work.isActive, !scanState.isScanningCandidates else { return }
        var slowFullScanDue = false
        if cgSnapshot != nil, scanState.scanGateEnabled {
            let uptime = source.uptimeProvider()
            slowFullScanDue = scanState.lastFullScanUptime.map {
                uptime - $0 >= ScanProbeGateDecision.defaultFullScanInterval
            } ?? true
            if slowFullScanDue {
                scanState.recordFullScan(at: uptime)
            }
        }
        let candidates: [(pid: pid_t, identity: ScanAdmissionDecision.ProcessIdentity)]
        if let cgSnapshot, scanState.scanGateEnabled {
            if scanState.scanCandidateCache == nil || slowFullScanDue {
                scanState.replaceCandidates(enumerateScanCandidates())
            }
            candidates = (scanState.scanCandidateCache ?? []).compactMap { entry in
                guard registry.apps[entry.pid] == nil, source.processProvider.isAlive(pid: entry.pid) else { return nil }
                let identity = registry.processIdentity(pid: entry.pid, bundleID: entry.bundleID)
                let windowIDs = cgSnapshot.windowIDsByPID[entry.pid] ?? []
                let verdict = ScanProbeGateDecision.decisionFromEvidence(.init(
                    captureFailed: cgSnapshot.captureFailed,
                    cgWindowIDs: windowIDs,
                    cgParents: ScanProbeGateDecision.parents(for: windowIDs, in: cgSnapshot.parentWindowIDs),
                    memo: scanState.scanMemos[entry.pid],
                    currentIdentity: identity,
                    workspaceDirty: scanState.scanDirtyPIDs.contains(entry.pid),
                    slowFullScanDue: slowFullScanDue
                ))
                guard case .probe = verdict else { return nil }
                scanState.acknowledge(entry.pid)
                return (entry.pid, identity)
            }
        } else {
            let running = onScreenPIDs.map { $0.sorted().compactMap(eligibility.applicationForAdmission(pid:)) } ?? eligibility.runningApplications
            candidates = running.compactMap { app in
                let pid = app.processIdentifier
                guard eligibility.isWindowCandidate(app), !eligibility.isTerminatedForAdmission(app), registry.apps[pid] == nil else { return nil }
                scanState.acknowledge(pid)
                return (pid, registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier))
            }
        }
        guard !candidates.isEmpty else { return }

        let observationRevision = scanState.beginScan()
        let reader = self.source.reader
        let processProvider = source.processProvider
        let embeddedPIDs = Set(candidates.compactMap { candidate -> pid_t? in
            guard let app = eligibility.applicationForAdmission(pid: candidate.pid),
                  !eligibility.eligibilityApplication(for: app).canOwnTaskbarWindows else { return nil }
            return candidate.pid
        })

        work.launch { [weak self] generation in
            let probeStart = DispatchTime.now().uptimeNanoseconds
            let ownerCancellation = OperationCancellation()
            guard let owners = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: ownerCancellation, operation: {
                processProvider.applicationOwners(for: embeddedPIDs, cancellation: ownerCancellation)
            }) else { return }
            var probed: [ApplicationProbe] = []
            for candidate in candidates {
                guard !Task.isCancelled else { return }
                let cancellation = OperationCancellation()
                guard let result = await AsyncWorkScope.performBlocking(on: .global(qos: .utility), cancellation: cancellation, operation: {
                    InventoryEligibility.probeApplication(candidate.identity, requiresOwner: embeddedPIDs.contains(candidate.pid),
                        owner: owners[candidate.pid], reader: reader, timeout: 0.1, cancellation: cancellation)
                }) else { return }
                probed.append(result)
            }
            let results = probed
            let probeElapsed = TimeInterval(DispatchTime.now().uptimeNanoseconds - probeStart) / 1_000_000_000

            await MainActor.run { [weak self] in
                guard let self, self.work.isCurrent(generation) else { return }
                self.scanState.finishScan()
                self.admitScannedApps(results, tickSnapshot: cgSnapshot, probeElapsed: probeElapsed,
                                      poll: poll, observationRevision: observationRevision)
            }
        }
    }

    private func enumerateScanCandidates() -> [(pid: pid_t, bundleID: String?)] {
        eligibility.runningApplications.compactMap { app in
            let pid = app.processIdentifier
            guard eligibility.isWindowCandidate(app), !app.isTerminated, registry.apps[pid] == nil else { return nil }
            return (pid, app.bundleIdentifier)
        }
    }

    private func containsOnlyFloatingWindows(_ probe: ApplicationProbe, in snapshot: AppTrackerCGWindowSnapshot) -> Bool {
        guard !snapshot.captureFailed, case let .success(rows) = probe.result, !rows.isEmpty,
              let ids = snapshot.windowIDsByPID[probe.pid], ids.count == rows.count,
              Set(rows.compactMap(\.cgWindowID)) == ids else { return false }
        return rows.allSatisfy { row in
            guard let id = row.cgWindowID, row.pid == probe.pid, row.role == kAXWindowRole as String,
                  row.subrole == kAXFloatingWindowSubrole as String else { return false }
            return snapshot.ownerPIDByWindowID[id] == probe.pid && snapshot.parentWindowIDs[id] != nil
                && snapshot.onScreenWindowIDs.contains(id) && snapshot.alphaByWindowID[id] != 0
        }
    }

    private func admitScannedApps(
        _ probed: [ApplicationProbe],
        tickSnapshot: AppTrackerCGWindowSnapshot? = nil,
        probeElapsed: TimeInterval = .infinity,
        poll: AppTrackerCGWindowSnapshot? = nil,
        observationRevision: UInt64? = nil
    ) {
        guard !probed.isEmpty else { return }
        let cgSnapshot: AppTrackerCGWindowSnapshot
        if let poll, probeElapsed <= 1, poll.capturedAt == scanState.lastOnScreenPollAt,
           probed.allSatisfy({ containsOnlyFloatingWindows($0, in: poll) }) {
            cgSnapshot = poll
        } else if let tickSnapshot, probeElapsed <= 1.0 {
            cgSnapshot = history.current(tickSnapshot)
        } else {
            cgSnapshot = history.current(source.cgSnapshotProvider())
        }
        var admitted = false

        for entry in probed {
            defer { registry.discardUntrackedOwner(entry.pid) }
            registry.rememberOwner(entry)
            guard let app = eligibility.applicationForAdmission(pid: entry.pid) else {
                scanState.remember(nil, for: entry.pid)
                continue
            }
            let bundleID = app.bundleIdentifier
            let eligibilityApplication = eligibility.eligibilityApplication(for: app)

            let rawWindows: [AXWindowSnapshot]?
            let readOutcome: InventoryAXReadOutcome
            switch entry.result {
            case .success(let snaps):
                rawWindows = snaps
                readOutcome = .success
            case .unread:
                rawWindows = nil
                readOutcome = .unread
            }

            let prepared = ScanAdmissionDecision.prepare(rawWindows: rawWindows) {
                eligibility.isEligible($0, application: eligibilityApplication, cgSnapshot: cgSnapshot)
            }
            let verdict = ScanAdmissionDecision.decisionFromEvidence(
                prepared,
                probedIdentity: entry.identity,
                currentIdentity: registry.processIdentity(pid: entry.pid, bundleID: bundleID),
                isWindowApplication: eligibility.isWindowApplication(app),
                isTerminated: eligibility.isTerminatedForAdmission(app),
                alreadyTracked: registry.apps[entry.pid] != nil
            )
            if verdict == .skipNoEligible, let rawWindows {
                scanState.retryOmittedWindows(pid: entry.pid, observed: rawWindows)
            }
            let windowIDs = cgSnapshot.windowIDsByPID[entry.pid] ?? []
            let parents = ScanProbeGateDecision.parents(for: windowIDs, in: cgSnapshot.parentWindowIDs)
            if verdict == .skipNoEligible, prepared.rawCount > 0, let tickSnapshot = tickSnapshot ?? poll,
               poll == nil || tickSnapshot.capturedAt == scanState.lastOnScreenPollAt,
               !tickSnapshot.captureFailed, !cgSnapshot.captureFailed,
               tickSnapshot.windowIDsByPID[entry.pid, default: []] == windowIDs,
               ScanProbeGateDecision.parents(for: windowIDs, in: tickSnapshot.parentWindowIDs) == parents {
                scanState.remember(ScanProbeGateDecision.Memo(
                    identity: entry.identity,
                    lastCGIDs: windowIDs,
                    lastCGParents: parents,
                    pollExpiry: observationRevision == scanState.pollRevision && containsOnlyFloatingWindows(entry, in: cgSnapshot)
                        ? source.uptimeProvider() + ScanProbeGateDecision.defaultFullScanInterval : nil
                ), for: entry.pid)
            } else {
                scanState.remember(nil, for: entry.pid)
            }
            guard verdict == .admit else { continue }

            if admission.admit(app: app, identity: entry.identity, prepared: prepared, readOutcome: readOutcome,
                               cgSnapshot: cgSnapshot, rawAXWindows: rawWindows ?? []) {
                admitted = true
            }
        }

        if admitted { publication.rebuildSnapshot(onScreenCGIDs: cgSnapshot.onScreenWindowIDs) }
    }
}
