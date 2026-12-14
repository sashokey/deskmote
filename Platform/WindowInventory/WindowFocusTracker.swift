import CoreGraphics
import Foundation

struct FocusForeground {
    let pid: pid_t?
    let revision: UInt64
}

struct PendingFocusRead {
    let id = UUID()
    let revision: UInt64
    let foregroundRevision: UInt64
    let mutationGeneration: UInt64
    let identity: ScanAdmissionDecision.ProcessIdentity
}

struct ConfirmedFocus {
    let observedAt: TimeInterval
    let windowID: CGWindowID?
    let element: AXElementKey?
}

struct PendingSystemFocusRead {
    let id = UUID()
    let revision: UInt64
    let foregroundRevision: UInt64
    let frontmostPID: pid_t
    let identities: [pid_t: ScanAdmissionDecision.ProcessIdentity]
    let mutationGenerations: [pid_t: UInt64]
}

struct ConfirmedFocusWindow {
    let foregroundRevision: UInt64
    let identity: ScanAdmissionDecision.ProcessIdentity
    let windowID: CGWindowID
    let windowElement: AXElementKey
    let mutationGeneration: UInt64
}

@MainActor
final class WindowFocusTracker {
    enum Completion<Observation> {
        case superseded
        case stale
        case observed(Observation)
    }

    private let reader: any AppTrackerWindowReading
    private let work: AsyncWorkScope
    private var revisions: [pid_t: UInt64] = [:]
    private var invalidatedAt: [pid_t: TimeInterval] = [:]
    private var confirmed: [pid_t: ConfirmedFocus] = [:]
    private var pending: [pid_t: PendingFocusRead] = [:]
    private var trailing = Set<pid_t>()
    private var systemRevision: UInt64 = 0
    private var systemRead: PendingSystemFocusRead?
    private var systemQueued = false
    private var foregroundChangedAt: TimeInterval = 0
    private(set) var foregroundPID: pid_t?
    private(set) var foregroundRevision: UInt64 = 0
    private(set) var systemWindow: ConfirmedFocusWindow?
    private(set) var localWindow: ConfirmedFocusWindow?
    private(set) var unreadRevision: UInt64?

    init(reader: any AppTrackerWindowReading, work: AsyncWorkScope) {
        self.reader = reader
        self.work = work
    }

    func reset() {
        revisions.removeAll()
        invalidatedAt.removeAll()
        confirmed.removeAll()
        pending.removeAll()
        trailing.removeAll()
        systemRevision &+= 1
        systemRead = nil
        systemQueued = false
        if foregroundPID != nil { foregroundRevision &+= 1 }
        foregroundPID = nil
        foregroundChangedAt = 0
        systemWindow = nil
        localWindow = nil
        unreadRevision = nil
    }

    func retire(_ pid: pid_t) {
        revisions[pid] = nil
        invalidatedAt[pid] = nil
        confirmed[pid] = nil
        pending[pid] = nil
        trailing.remove(pid)
    }

    func changeForeground(to pid: pid_t?, at time: TimeInterval) {
        guard foregroundPID != pid else { return }
        if let pid, foregroundPID != nil { confirmed[pid] = nil }
        foregroundPID = pid
        foregroundRevision &+= 1
        foregroundChangedAt = time
        systemWindow = nil
        localWindow = nil
        unreadRevision = nil
    }

    func revision(for pid: pid_t) -> UInt64 { revisions[pid, default: 0] }
    func isReading(_ pid: pid_t) -> Bool { pending[pid] != nil }
    func invalidate(_ pid: pid_t, at time: TimeInterval) { invalidatedAt[pid] = time }
    func confirmation(for pid: pid_t) -> ConfirmedFocus? { confirmed[pid] }
    func record(_ focus: ConfirmedFocus?, for pid: pid_t) { confirmed[pid] = focus }

    func accepts(_ confirmation: WindowFocusConfirmation) -> Bool {
        let pid = confirmation.pid
        return confirmation.observedAt >= foregroundChangedAt
            && confirmation.observedAt >= (invalidatedAt[pid] ?? 0)
            && confirmation.observedAt >= (confirmed[pid]?.observedAt ?? 0)
    }

    func invalidateLocalWindow(for pid: pid_t) {
        if localWindow?.identity.pid == pid { localWindow = nil }
    }

    func recordLocalWindow(_ window: ConfirmedFocusWindow?) { localWindow = window }

    func reserveLocalRead(_ pid: pid_t) -> Bool {
        revisions[pid, default: 0] &+= 1
        guard isReading(pid) else { return true }
        trailing.insert(pid)
        return false
    }

    func readLocal(identity: ScanAdmissionDecision.ProcessIdentity, foreground: FocusForeground, mutation: UInt64,
                   deliver: @escaping @MainActor @Sendable (PendingFocusRead, Completion<AXFocusedWindowObservation>) -> Void) {
        let pid = identity.pid
        let request = PendingFocusRead(revision: revision(for: pid), foregroundRevision: foreground.revision,
                                       mutationGeneration: mutation, identity: identity)
        pending[pid] = request
        work.launch(priority: .userInitiated) { [weak self, reader] generation in
            let cancellation = OperationCancellation()
            guard let result = await AsyncWorkScope.performBlocking(cancellation: cancellation, operation: {
                reader.focusedWindowRead(forPID: pid, messagingTimeout: 0.05, cancellation: cancellation)
            }) else { return }
            await MainActor.run { [weak self] in
                guard let self, work.isCurrent(generation), pending[pid]?.id == request.id else { return }
                pending[pid] = nil
                if trailing.remove(pid) != nil {
                    deliver(request, .superseded)
                } else if revision(for: pid) == request.revision, foregroundRevision == request.foregroundRevision {
                    deliver(request, .observed(result))
                } else {
                    deliver(request, .stale)
                }
            }
        }
    }

    func requiresSystemRefresh(pid: pid_t, previous: [CGWindowID: WindowEntry],
                               current: [CGWindowID: WindowEntry]) -> Bool {
        func replaced(_ id: CGWindowID) -> Bool {
            guard let old = previous[id]?.actionTarget?.element,
                  let new = current[id]?.actionTarget?.element else { return false }
            return old != new
        }
        if let localWindow, localWindow.identity.pid == pid, replaced(localWindow.windowID) {
            self.localWindow = nil
        }
        if let systemWindow, systemWindow.identity.pid == pid, replaced(systemWindow.windowID),
           systemWindow.windowElement != current[systemWindow.windowID]?.actionTarget?.element {
            self.systemWindow = nil
            return true
        }
        return systemRead?.identities[pid] != nil && current.keys.contains(where: replaced)
    }

    func reserveSystemRead(invalidate: Bool, onInvalidation: () -> Void) -> Bool {
        systemRevision &+= 1
        if invalidate {
            let hadFocus = systemWindow != nil || unreadRevision != nil
            systemWindow = nil
            unreadRevision = nil
            if hadFocus { onInvalidation() }
        }
        guard systemRead != nil else { return true }
        systemQueued = true
        return false
    }

    func readSystem(frontmostPID: pid_t, revision: UInt64,
                    identities: [pid_t: ScanAdmissionDecision.ProcessIdentity], mutations: [pid_t: UInt64],
                    deliver: @escaping @MainActor @Sendable (PendingSystemFocusRead, Completion<AXSystemFocusedWindowObservation>) -> Void) {
        let request = PendingSystemFocusRead(revision: systemRevision, foregroundRevision: revision,
            frontmostPID: frontmostPID, identities: identities, mutationGenerations: mutations)
        systemRead = request
        work.launch(priority: .userInitiated) { [weak self, reader] generation in
            let cancellation = OperationCancellation()
            guard let result = await AsyncWorkScope.performBlocking(cancellation: cancellation, operation: {
                reader.systemFocusedWindowRead(messagingTimeout: 0.05, cancellation: cancellation)
            }) else { return }
            await MainActor.run { [weak self] in
                guard let self, work.isCurrent(generation), systemRead?.id == request.id else { return }
                systemRead = nil
                if systemQueued {
                    systemQueued = false
                    deliver(request, .superseded)
                } else if systemRevision == request.revision, foregroundRevision == request.foregroundRevision {
                    deliver(request, .observed(result))
                } else {
                    deliver(request, .stale)
                }
            }
        }
    }

    func recordSystemWindow(_ window: ConfirmedFocusWindow?, unread: Bool) {
        systemWindow = window
        unreadRevision = unread ? foregroundRevision : nil
        if !unread { localWindow = nil }
    }
}
