import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryPublication {
    private let focusTracker: WindowFocusTracker
    private let foregroundState: InventoryForeground
    private let registry: InventoryProcesses
    private let work: AsyncWorkScope

    init(focusTracker: WindowFocusTracker, foregroundState: InventoryForeground,
         registry: InventoryProcesses, work: AsyncWorkScope) {
        self.focusTracker = focusTracker
        self.foregroundState = foregroundState
        self.registry = registry
        self.work = work
    }

    weak var output: (any InventorySnapshotOutput)?
    var snapshot: DockSnapshot { output?.snapshot ?? .empty }

    private(set) var unprojectedHelperPIDs: Set<pid_t> = []

    private(set) var lastOnScreenCGIDs: Set<CGWindowID> = []

    private var pendingPeriodicSnapshot: (token: UInt64, onScreenIDs: Set<CGWindowID>)?

    func schedulePeriodicSnapshot(request: PendingEventRead, cgSnapshot: AppTrackerCGWindowSnapshot,
                                           generation: UInt64) {
        if pendingPeriodicSnapshot != nil {
            pendingPeriodicSnapshot?.onScreenIDs = cgSnapshot.onScreenWindowIDs
            return
        }
        pendingPeriodicSnapshot = (request.token, cgSnapshot.onScreenWindowIDs)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.work.isCurrent(generation),
                  let pending = self.pendingPeriodicSnapshot, pending.token == request.token else { return }
            self.rebuildSnapshot(onScreenCGIDs: pending.onScreenIDs)
        }
    }

    func rebuildSnapshot(onScreenCGIDs: Set<CGWindowID>? = nil, foreground: FocusForeground? = nil) {
        pendingPeriodicSnapshot = nil
        let frontmostPID: pid_t?
        if let foreground, foreground.revision == focusTracker.foregroundRevision {
            frontmostPID = foreground.pid
        } else if focusTracker.systemWindow != nil || focusTracker.localWindow != nil {
            frontmostPID = foregroundState.sampleFocusForeground().pid
        } else {
            frontmostPID = foregroundState.currentFrontmostPID()
        }
        let family = foregroundState.systemFocusFamily(frontmostPID: frontmostPID)
        let familyFocus = focusTracker.systemWindow.flatMap(validFocusWindow)
            ?? (focusTracker.unreadRevision == focusTracker.foregroundRevision
                ? frontmostPID.flatMap(localFocusWindow(frontmostPID:)) : nil)
        if let onScreenCGIDs { lastOnScreenCGIDs = onScreenCGIDs }
        var windows: [WindowID: WindowRecord] = [:]
        var orderedWindowIDs: [WindowID] = []
        unprojectedHelperPIDs.removeAll(keepingCapacity: true)
        for pid in registry.appOrder {
            guard let app = registry.apps[pid] else { continue }
            let owningApplication = registry.applicationOwner(for: pid)
            if registry.ownerBindings[pid] != nil && owningApplication == nil {
                unprojectedHelperPIDs.insert(pid)
                continue
            }
            for cgID in app.windowOrder {
                guard registry.destroyedWindows[pid]?[cgID] == nil, let seat = app.windowsByID[cgID] else { continue }
                let id = WindowID(rawValue: "cgw-\(cgID)")
                if let existing = windows[id] {
                    guard snapshot.windows[id]?.pid == pid, existing.pid != pid else { continue }
                } else {
                    orderedWindowIDs.append(id)
                }
                windows[id] = WindowRecord(
                    id: id, appID: AppID(rawValue: app.bundleIdentifier ?? app.appName), pid: pid,
                    bundleIdentifier: app.bundleIdentifier, title: seat.title, bounds: seat.bounds,
                    status: windowStatus(isHidden: app.isHidden, isMinimized: seat.isMinimized,
                                         isFocused: family == nil ? seat.isFocused && pid == frontmostPID
                                            : familyFocus?.identity.pid == pid && familyFocus?.windowID == cgID),
                    cgWindowID: cgID, isOnDesktop: !seat.isMinimized && !app.isHidden,
                    groupID: seat.token, displayUUID: seat.displayUUID,
                    applicationOrigin: app.applicationOrigin, processGeneration: app.processGeneration,
                    owningApplication: owningApplication, actionTarget: seat.actionTarget,
                    borderlessFullscreenFrame: seat.borderlessFullscreenFrame, displayOverlap: seat.displayOverlap,
                    isRecheckingDisplayOverlap: seat.isRecheckingDisplayOverlap
                )
            }
        }
        let next = DockSnapshot(windows: windows, orderedWindowIDs: orderedWindowIDs)
        guard next != snapshot else { return }
        output?.publish(next)
    }

    private func validFocusWindow(_ focus: ConfirmedFocusWindow) -> ConfirmedFocusWindow? {
        let pid = focus.identity.pid
        guard focus.foregroundRevision == focusTracker.foregroundRevision, let app = registry.apps[pid],
              focus.mutationGeneration == registry.mutationGenerations[pid, default: 0],
              app.windowsByID[focus.windowID]?.actionTarget?.element == focus.windowElement,
              app.processGeneration == registry.processGeneration(focus.identity),
              ScanAdmissionDecision.ProcessIdentity.matches(probed: focus.identity,
                  current: registry.processIdentity(pid: pid, bundleID: app.bundleIdentifier)) else { return nil }
        return focus
    }

    private func localFocusWindow(frontmostPID pid: pid_t) -> ConfirmedFocusWindow? {
        guard let focus = focusTracker.localWindow, focus.identity.pid == pid,
              registry.applicationOwner(for: pid) != nil,
              let latest = focusTracker.confirmation(for: pid), latest.windowID == focus.windowID,
              latest.element == focus.windowElement else { return nil }
        return validFocusWindow(focus)
    }

    private func windowStatus(isHidden: Bool, isMinimized: Bool, isFocused: Bool) -> WindowStatus {
        if isHidden { return .hidden }
        if isMinimized { return .minimized }
        return isFocused ? .active : .inactive
    }

    func reset() {
        unprojectedHelperPIDs.removeAll()
        pendingPeriodicSnapshot = nil
    }
}
