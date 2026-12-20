import AppKit
import ApplicationServices
import Foundation

struct WindowHandoff: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess
    let focus: WindowFocusRequests
    let capture: WindowCommandCapture
    private static let postMinimizeActivateDelayMicroseconds: useconds_t = 50_000

    private func findBackgroundActivationTarget(
        for handle: AXActionHandle,
        record: WindowRecord,
        snapshot: DockSnapshot,
        focusedReadBudget: TimeInterval = 0
    ) -> MinimizeHandoffTarget.Verdict {
        guard access.canAct(on: handle), system.app(handle.pid)?.isActive == true else { return .none }

        let appElement = access.reader.accessibility.application(handle.pid)
        _ = access.reader.accessibility.setTimeout(appElement, 0.2)
        let deadline = Date().addingTimeInterval(focusedReadBudget)
        var focused: AXUIElement?
        var readError = AXError.success
        repeat {
            guard access.isCurrent else { return .none }
            var raw: CFTypeRef?
            (readError, raw) = access.reader.accessibility.copy(appElement, kAXFocusedWindowAttribute as CFString)
            if readError == .success {
                focused = AXElementDecoder.validatedElement(raw)
            }
            guard readError == .cannotComplete, Date() < deadline else { break }
            usleep(20_000)
        } while true
        guard let focused, CFEqual(focused, handle.element) else {
            return .none
        }

        let ourPID = pid_t(ProcessInfo.processInfo.processIdentifier)
        guard let list = system.windowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) else { return .none }

        var zOrder: [MinimizeHandoffTarget.ZOrderedWindow] = []
        for info in list {
            guard let layer = info.layer, layer == 0 else { continue }
            guard let ownerPID = info.ownerPID, ownerPID != ourPID else { continue }
            guard let wid = info.id else { continue }
            zOrder.append(.init(pid: ownerPID, cgWindowID: CGWindowID(wid)))
        }

        let verdict = MinimizeHandoffTarget.select(zOrder: zOrder, target: record, snapshot: snapshot)
        return verdict
    }

    private func sourceAllowsTransfer(_ source: AXActionHandle) -> Bool {
        guard access.isCurrent, let remaining = access.budget?.remaining, remaining > 0 else { return false }
        let focus = AXWindowFocus(session: access.reader).focusedWindowRead(forPID: source.pid, messagingTimeout: min(0.025, remaining / 2),
                                             cancellation: access.cancellation)
        guard access.isCurrent, access.budget?.canContinue == true else { return false }
        switch focus.result {
        case .none: return true
        case .unread: return false
        case .window(let id):
            return id == source.cgWindowID && focus.windowElement == AXElementKey(e: source.element)
        }
    }

    private func canSwitchForHandoff(to candidate: WindowRecord, windowID: CGWindowID, element: AXUIElement?,
                             from source: AXActionHandle, original: WindowRecord) -> Bool {
        guard access.canAct(pid: candidate.pid, windowID: windowID, element: element), access.canAct(on: source) else { return false }
        let originalAXID = original.cgWindowID
        if let originalAXID {
            guard access.reader.matchesCGWindowID(originalAXID, element: source.element, messagingTimeout: 0.05) == true else { return false }
        }
        if let element {
            guard access.reader.accessibility.pid(element) == candidate.pid,
                  access.reader.matchesCGWindowID(windowID, element: element, messagingTimeout: 0.05) == true else { return false }
        }
        guard access.isCurrent, access.budget?.canContinue != false else { return false }
        let descriptions = system.windowDescriptions(for: [candidate.cgWindowID, originalAXID].compactMap { $0 })
        guard access.reader.accessibility.pid(source.element) == original.pid else { return false }
        let candidateOwner = WindowCommandIdentity.ownerPID(for: windowID, in: descriptions)
        let originalOwner = originalAXID.flatMap { WindowCommandIdentity.ownerPID(for: $0, in: descriptions) }
        return WindowCommandIdentity.permits(candidate, currentGeneration: system.generation(candidate.pid), ownerPID: candidateOwner,
                    accessibilityOwnerPID: element.flatMap { access.reader.accessibility.pid($0) }, accessibilityWindowID: element == nil ? nil : windowID)
            && WindowCommandIdentity.permits(original, currentGeneration: system.generation(original.pid), ownerPID: originalOwner,
                    accessibilityOwnerPID: original.pid, accessibilityWindowID: originalAXID)
            && access.isCurrent && access.budget?.canContinue != false
    }

    struct Handoff {
        let source: AXActionHandle
        let sourceGeneration: ProcessGeneration?
        let pid: pid_t
        let windowID: CGWindowID
        let element: AXUIElement?

        func isRelevant(in system: any WindowSystemAccess, executor: WindowHandoff) -> Bool {
            guard sourceStillAllowsTransfer(in: system, executor: executor), destinationIsVisible(in: system) else { return false }
            let current = system.frontmostPID()
            return current == nil || current == source.pid || current == pid
        }

        private func sourceStillAllowsTransfer(in system: any WindowSystemAccess,
                                               executor: WindowHandoff) -> Bool {
            let foreground = system.frontmostPID()
            if foreground == pid { return true }
            guard foreground == nil || foreground == source.pid else { return false }
            if system.app(source.pid)?.isTerminated == true { return foreground == nil }
            guard let sourceGeneration, system.generation(source.pid) == sourceGeneration else { return false }
            return executor.sourceAllowsTransfer(source)
        }

        private func destinationIsVisible(in system: any WindowSystemAccess) -> Bool {
            guard let app = system.app(pid), !app.isTerminated, !app.isHidden,
                  let rows = system.windowDescriptions(for: [windowID]), rows.count == 1, let row = rows.first,
                  WindowCommandIdentity.ownerPID(for: windowID, in: rows) == pid,
                  row.layer == 0 else { return false }
            if let visible = row.isOnScreen { return visible }
            let snapshot = CGWindowCapture.capture(windowID: windowID, system: system, descriptions: rows)
            return snapshot.ownerPIDByWindowID[windowID] == pid && snapshot.onScreenWindowIDs.contains(windowID)
        }
    }

    func planHandoff(
        handle: AXActionHandle,
        record: WindowRecord,
        snapshot: DockSnapshot,
        onHandoffTarget: (@Sendable (WindowID) -> Void)?,
        focusedReadBudget: TimeInterval
    ) -> Handoff? {
        let verdict = findBackgroundActivationTarget(
            for: handle, record: record, snapshot: snapshot, focusedReadBudget: focusedReadBudget
        )
        switch verdict {
        case .siblingTakesOver(let windowID):
            guard access.canAct(on: handle) else { return nil }
            onHandoffTarget?(windowID)
            return nil
        case .none:
            return nil
        case .switchTo(let pid, let wid, let windowID):
            guard let candidate = snapshot.windows[windowID], candidate.pid == pid, candidate.cgWindowID == wid else { return nil }
            let element: AXUIElement?
            if let expectedElement = candidate.actionTarget?.element {
                guard let candidateHandle = capture.captureHandleByCGWindowID(wid, pid: pid, title: candidate.title,
                    bounds: candidate.bounds, expectedElement: expectedElement) else { return nil }
                element = candidateHandle.element
            } else {
                element = nil
            }
            guard access.canAct(on: handle) else { return nil }
            onHandoffTarget?(windowID)
            guard canSwitchForHandoff(to: candidate, windowID: wid, element: element,
                                                     from: handle, original: record) else { return nil }
            return Handoff(source: handle, sourceGeneration: record.processGeneration,
                           pid: pid, windowID: wid, element: element)
        }
    }

    func finishHandoff(_ handoff: Handoff?) {
        guard let handoff, access.isCurrent else { return }
        func stillRelevant() -> Bool { handoff.isRelevant(in: system, executor: self) }
        if focus.focusAfterHandoff(pid: handoff.pid, windowID: handoff.windowID,
                                            element: handoff.element, stillRelevant: stillRelevant) { return }
        guard access.isCurrent else { return }
        usleep(Self.postMinimizeActivateDelayMicroseconds)
        guard stillRelevant() else { return }
        _ = focus.activateApplication(pid: handoff.pid, windowID: handoff.windowID, element: handoff.element)
    }
}
