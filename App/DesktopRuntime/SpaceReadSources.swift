import AppKit
import Combine

@MainActor
protocol SpacePublication: AnyObject {
    var isRunning: Bool { get }
    var activeLayouts: TaskbarSpaceStore.Layouts { get }
    var snapshot: WindowSpaceSnapshot { get }
    var confirmedSpaceRevision: UInt64 { get }
    func publish(_ next: WindowSpaceSnapshot)
    func publishLayouts(_ layouts: TaskbarSpaceStore.Layouts)
    func confirmSpace(_ revision: UInt64)
    func announceSpaceChange()
    func confirmPanels()
    func announceReturns(_ displays: Set<String>)
    func revokeHeightMemberships()
}

typealias SpaceMembershipSample = Result<(WindowSpaceSnapshot?, [SpaceReadFailure]), SpaceReadFailure>

struct SpaceReadSources: Sendable {
    typealias LayoutRead = TaskbarSpaceStore.LayoutRead
    typealias MembershipRead = TaskbarSpaceStore.MembershipRead
    typealias Layouts = TaskbarSpaceStore.Layouts
    let readLayouts: LayoutRead?
    let readMemberships: MembershipRead?
    let readSnapshot: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)?

    init(read: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)?,
         readLayouts: LayoutRead?, readMemberships: MembershipRead?) {
        readSnapshot = read
        if let readLayouts { self.readLayouts = readLayouts }
        else if read == nil { self.readLayouts = { ManagedSpaceLayoutReader.read() } }
        else { self.readLayouts = nil }
        if let readMemberships { self.readMemberships = readMemberships }
        else if read == nil {
            self.readMemberships = { requests, layouts, cancellation in
                WindowSpaceObservation.readMemberships(requests, cancellation: cancellation)
            }
        } else { self.readMemberships = nil }
    }

    static func sampleMemberships(_ requested: [WindowSpaceRequest], layouts: Layouts,
        cancellation: OperationCancellation, readMemberships: MembershipRead?,
        readSnapshot: (@Sendable ([WindowSpaceRequest]) -> WindowSpaceSnapshot?)?) -> SpaceMembershipSample {
        if let readMemberships {
            if requested.isEmpty { return .success((WindowSpaceSnapshot(layouts: layouts), [])) }
            return readMemberships(requested, layouts, cancellation).map {
                (WindowSpaceSnapshot(layouts: layouts, memberships: $0.memberships), $0.failures)
            }
        }
        return .success((readSnapshot?(requested), []))
    }

}

@MainActor
final class SpaceReadFailures {
    var revision: () -> UInt64 = { 0 }
    var onCompatibilityFailure: ((String, String) -> Void)?
    private var reportedFailures = Set<String>()

    func acceptSample(_ sample: SpaceMembershipSample?, source: String) -> WindowSpaceSnapshot? {
        guard let sample else { return nil }
        switch sample {
        case let .failure(failure):
            report(failure, source: source, reportToUser: true)
            return nil
        case let .success((observation, failures)):
            for failure in failures {
                let incompatible: Bool
                switch failure.reason {
                case .libraryUnavailable, .symbolUnavailable, .connectionUnavailable, .invalidType, .untestedSystemVersion:
                    incompatible = true
                default: incompatible = false
                }
                report(failure, source: source, reportToUser: incompatible)
            }
            return observation
        }
    }

    func report(_ failure: SpaceReadFailure, source: String, reportToUser: Bool) {
        guard !failure.isInterruption else {
            return
        }
        let detail = failure.description
        let code = failure.diagnosticCode
        if reportToUser, reportedFailures.insert(code).inserted {
            onCompatibilityFailure?(code, "\(detail) [\(source), revision=\(revision())]")
        }
    }
}
