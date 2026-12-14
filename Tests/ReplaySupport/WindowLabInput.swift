import ApplicationServices
import Foundation
import CoreGraphics

struct SystemObservation: Hashable, Sendable {
    let timestamp: Date
    let kind: ObservationKind
    let source: ObservationSource
    let pid: Int32
    let bundleIdentifier: String?
    let cgWindowID: UInt32?
    let title: String?
    let appName: String?
    let bounds: CGRect?
    let isMinimized: Bool
    let isFocusedWindow: Bool
    let isInventoryDegraded: Bool

    init(
        timestamp: Date,
        kind: ObservationKind,
        source: ObservationSource,
        pid: Int32,
        bundleIdentifier: String?,
        cgWindowID: UInt32?,
        title: String?,
        appName: String?,
        bounds: CGRect?,
        isMinimized: Bool,
        isFocusedWindow: Bool,
        isInventoryDegraded: Bool = false
    ) {
        self.timestamp = timestamp
        self.kind = kind
        self.source = source
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.cgWindowID = cgWindowID
        self.title = title
        self.appName = appName
        self.bounds = bounds
        self.isMinimized = isMinimized
        self.isFocusedWindow = isFocusedWindow
        self.isInventoryDegraded = isInventoryDegraded
    }

    enum ObservationSource: String, Hashable, Codable, Sendable {
        case coreGraphics
        case accessibility
        case appWindowInventory
    }

    enum ObservationKind: String, Hashable, Codable, Sendable {
        case appeared
        case disappeared
        case titleChanged
        case unchanged
        case minimized
        case restored
        case hidden
        case unhidden
    }
}

struct AnalyzedObservation {
    let observation: SystemObservation
    let identity: IdentityDecision
}

enum WindowLabInputError: Error {
    case invalidGeometry, duplicateWindowID, invalidNativeSample
}

@MainActor
final class ReplayWindowInventory {
    struct Sample: Decodable {
        let axElement: Int32
        let windowID: CGWindowID?
        let unreadableAXNumber: Bool?
        let siblings: [CGWindowID]?
    }

    struct Input {
        let number: CGWindowID
        let ax: AXWindowSnapshot
        let hidden: Bool

        var status: WindowStatus {
            if hidden { return .hidden }
            if ax.isMinimized { return .minimized }
            return ax.isFocusedWindow ? .active : .inactive
        }
    }

    private struct Processes: AppTrackerProcessProviding {
        func isAlive(pid: pid_t) -> Bool { true }
        func identity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
            .init(pid: pid, startTimeSec: Int64(pid), startTimeUsec: 0, bundleID: bundleID)
        }
    }

    let tracker = AppTracker(processProvider: Processes(), cgSnapshotProvider: { .failed },
        onScreenWindowIDsProvider: { nil }, frontmostPIDProvider: { nil }, workspaceNotifications: NotificationCenter())
    private var elements: [Int32: AXUIElement] = [:]
    private var prior: [CGWindowID: Input] = [:]

    private func window(_ row: SystemObservation, sample: Sample) throws -> Input {
        guard let number = row.cgWindowID ?? sample.windowID, number != 0, sample.axElement > 0 else {
            throw WindowLabInputError.invalidNativeSample
        }
        let element = elements[sample.axElement] ?? AXUIElementCreateApplication(-sample.axElement)
        elements[sample.axElement] = element
        let ax = AXWindowSnapshot(pid: row.pid, cgWindowID: sample.unreadableAXNumber == true ? nil : number,
            titleRead: row.title.map(AXWindowTitleRead.value) ?? .empty, bounds: row.bounds,
            role: kAXWindowRole, subrole: kAXStandardWindowSubrole,
            isMinimized: row.isMinimized, isFocusedWindow: row.isFocusedWindow, element: element,
            isMinimizedRead: row.isMinimized)
        return Input(number: number, ax: ax, hidden: row.kind == .hidden)
    }

    func submit(_ row: SystemObservation, sample: Sample) throws -> [Input] {
        let primary = try window(row, sample: sample)
        var inputs = [primary]
        for id in sample.siblings ?? [] {
            guard let sibling = prior[id], sibling.ax.pid == row.pid else { throw WindowLabInputError.invalidNativeSample }
            inputs.append(sibling)
        }
        let ids = Set(inputs.map(\.number))
        guard ids.count == inputs.count else { throw WindowLabInputError.duplicateWindowID }
        prior = Dictionary(uniqueKeysWithValues: inputs.map { ($0.number, $0) })
        let visible = Set(inputs.filter { !$0.hidden && !$0.ax.isMinimized }.map(\.number))
        let cg = AppTrackerCGWindowSnapshot(allWindowIDs: ids, onScreenWindowIDs: visible,
            windowIDsByPID: [row.pid: ids], alphaByWindowID: [:],
            boundsByWindowID: prior.compactMapValues { $0.ax.bounds },
            parentWindowIDs: prior.mapValues { _ in 0 })
        prepareApplication(row, hidden: primary.hidden)
        tracker.setFrontmostPIDForTesting(row.pid)
        tracker.reconcileFixtureForTesting(pid: row.pid, cgSnapshot: cg, now: row.timestamp,
            eligible: inputs.map(\.ax), readOutcome: .success, rawAXCgIDs: Set(inputs.compactMap(\.ax.cgWindowID)))
        tracker.rebuildSnapshotForTesting(onScreenCGIDs: visible)
        return inputs
    }

    private func prepareApplication(_ row: SystemObservation, hidden: Bool) {
        let current = tracker.fixtureAppForTesting(pid: row.pid)
        guard current?.isHidden != hidden else { return }
        var app = current ?? AppEntry(pid: row.pid, bundleIdentifier: row.bundleIdentifier,
            appName: row.appName ?? "Fixture", activationPolicy: .regular, executablePath: nil,
            windowsByID: [:], windowOrder: [], isHidden: hidden)
        app.isHidden = hidden
        tracker.installFixtureForTesting(app)
    }
}

enum WindowLabInput {
    static func permitsCommand(_ record: WindowRecord, pid: pid_t, windowID: CGWindowID?, element: AXUIElement?,
                               reader: AXWindowReader = AXWindowReader(),
                               system: any WindowSystemAccess = NativeWindowSystem()) -> Bool {
        guard pid == record.pid, windowID == record.cgWindowID, let element else { return false }
        return WindowCommandIdentity.validate(record, element: element, reader: reader, system: system)
    }

    static func didClose(windowID: CGWindowID, pid: pid_t, windowInfo: [[String: Any]]?) -> Bool? {
        isWindowAbsent(windowID: windowID, pid: pid, windowInfo: windowInfo)
    }

    static func didMinimize(windowID: CGWindowID, pid: pid_t, windowInfo: [[String: Any]]?) -> Bool {
        isWindowAbsent(windowID: windowID, pid: pid, windowInfo: windowInfo) == true
    }

    static func restoredWindow(
        in observations: [AnalyzedObservation], identity: WindowID, pid: pid_t,
        confirmsWindow: (CGWindowID) -> Bool
    ) -> AnalyzedObservation? {
        observations.first { candidate in
            let observation = candidate.observation
            guard observation.source == .coreGraphics, observation.kind != .disappeared,
                  observation.pid == pid, let number = observation.cgWindowID, number != kCGNullWindowID,
                  candidate.identity.kind != .ambiguous, candidate.identity.windowID == identity else { return false }
            return confirmsWindow(number)
        }
    }

    static func analyzeRestoration(
        _ observations: [SystemObservation], for record: WindowRecord, using identity: WindowIdentityEngine,
        confirmsWindow: (CGWindowID) -> Bool
    ) -> (observations: [AnalyzedObservation], match: AnalyzedObservation?) {
        func currentNumber(_ observation: SystemObservation) -> CGWindowID? {
            guard observation.source == .coreGraphics, observation.kind != .disappeared, !observation.isMinimized,
                  observation.pid == record.pid, let number = observation.cgWindowID, number != kCGNullWindowID else {
                return nil
            }
            return number
        }
        let confirmed = Set(observations.compactMap(currentNumber)).sorted().filter(confirmsWindow)
        let restoredNumber = confirmed.count == 1 ? confirmed.first : nil
        let oldNumber: CGWindowID?
        if let restoredNumber, let restored = observations.first(where: { currentNumber($0) == restoredNumber }),
           identity.bindConfirmedRestoration(observation: restored, of: record) {
            oldNumber = record.cgWindowID
        } else {
            oldNumber = nil
        }
        let analyzed = observations.compactMap { observation -> AnalyzedObservation? in
            if let oldNumber, observation.source == .accessibility, observation.kind == .disappeared,
               observation.pid == record.pid, observation.cgWindowID == oldNumber {
                return nil
            }
            return AnalyzedObservation(observation: observation, identity: identity.identify(observation: observation))
        }
        let match = restoredWindow(in: analyzed, identity: record.id, pid: record.pid) { $0 == restoredNumber }
        return (analyzed, match)
    }

    private static func isWindowAbsent(windowID: CGWindowID, pid: pid_t, windowInfo: [[String: Any]]?) -> Bool? {
        guard let windowInfo else { return nil }
        for info in windowInfo {
            guard let id = nativeWindowNumber(in: info) else { return nil }
            guard id == windowID else { continue }
            guard let owner = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            if owner == pid { return false }
        }
        return true
    }

    static func bounds(_ raw: String?) throws -> CGRect? {
        guard let raw else { return nil }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        let values = parts.compactMap { Double($0) }
        guard parts.count == 4, values.count == 4 else { throw WindowLabInputError.invalidGeometry }
        let frame = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        guard WindowFrameMatchPolicy.isValid(frame) else { throw WindowLabInputError.invalidGeometry }
        return frame
    }
}


extension WindowLabInput {
    static func requireUniqueWindowIDs(_ ids: [String]) throws {
        guard ids.count <= 10_000, ids.allSatisfy({ !$0.isEmpty }), Set(ids).count == ids.count else {
            throw WindowLabInputError.duplicateWindowID
        }
    }

}
