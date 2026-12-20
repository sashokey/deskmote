import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
struct InventorySources {
    let reader: any AppTrackerWindowReading
    let processProvider: any AppTrackerProcessProviding
    let workspaceNotifications: NotificationCenter
    let makeWindowObserver: @MainActor (pid_t) -> AppWindowObserver
    let launchRetryDelays: [TimeInterval]
    let waitForLaunchRetry: @Sendable (TimeInterval) async throws -> Void
    let cgSnapshotProvider: @Sendable () -> AppTrackerCGWindowSnapshot
    let captureOverlapSnapshot: (@Sendable (CGWindowID) -> AppTrackerCGWindowSnapshot)?
    let onScreenWindowIDsProvider: @Sendable () -> Set<CGWindowID>?
    let periodicReconcileTimeout: TimeInterval
    let reconcileSkipEnabled: Bool
    let uptimeProvider: () -> TimeInterval
    let displayTableProvider: @MainActor () -> WindowDisplayAttribution.Table
    let frontmostCacheEnabled: Bool
    let frontmostPIDProvider: @MainActor () -> pid_t?
    let cgSnapshotReuseEnabled: Bool
    let absentSeatReleaseEnabled: Bool
    let absentSeatProber: any AbsentSeatProbing
    let scanGateEnabled: Bool
}

struct ApplicationProbe {
    let identity: ScanAdmissionDecision.ProcessIdentity
    let result: AXWindowReadResult
    let owner: ApplicationOwnerRead?
    var pid: pid_t { identity.pid }
}

enum EventAXRead {
    case inventory(AXWindowReadResult, finderRetries: [AXFinderCreationHint] = [])
    case created([AXWindowSnapshot], inventoryError: AXError? = nil)
    case deferred

    var inventory: AXWindowReadResult? {
        switch self {
        case .inventory(let result, _): return result
        case .created(_, let error): return error.map(AXWindowReadResult.unread)
        case .deferred: return nil
        }
    }

    var windows: [AXWindowSnapshot] {
        if case .created(let snapshots, _) = self { return snapshots }
        return inventory?.windowsOrEmpty ?? []
    }
}

struct CGSnapshotAcquisition: Sendable {
    let snapshot: AppTrackerCGWindowSnapshot
    let probeIDs: Set<CGWindowID>?
    let fresh: Bool
    let ticket: CGSnapshotReuseTicket
}

struct CGSnapshotReuseTicket: Sendable {
    let input: CGSnapshotReuseDecision.Input
    let cachedSnapshot: AppTrackerCGWindowSnapshot?
    let cachedProbeIDs: Set<CGWindowID>?
    let uptime: TimeInterval
    let generation: UInt64
    let seatedWindowIDs: Set<CGWindowID>
}

struct DisplaySample: Sendable {
    let bounds: CGRect
    let display: String
    let capturedAt: ContinuousClock.Instant?
    let isVisibleRoot: Bool

    static func visibleRoot(for id: CGWindowID, pid: pid_t, table: WindowDisplayAttribution.Table,
                            snapshot: AppTrackerCGWindowSnapshot) -> Self? {
        guard snapshot.isNormalRoot(windowID: id, pid: pid), snapshot.onScreenWindowIDs.contains(id),
              snapshot.alphaByWindowID[id] != 0, let bounds = snapshot.boundsByWindowID[id],
              let display = WindowDisplayAttribution.displayUUID(for: bounds, table: table) else { return nil }
        return Self(bounds: bounds, display: display, capturedAt: snapshot.capturedAt, isVisibleRoot: true)
    }
}

enum EventReadLanding {
    case staleToken
    case skipped
    case reconciled(seatsChanged: Bool)
}
