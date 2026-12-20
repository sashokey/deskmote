import AppKit
import ApplicationServices
import Foundation

struct WindowClosing: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess

    func close(_ handle: AXActionHandle, recoverHandle: (() -> AXActionHandle?)? = nil) -> Bool {
        let localBudget = access.budget?.limited(to: 0.6)
            ?? OperationReadBudget(maximumDuration: 0.6, cancellation: access.cancellation)
        let attempt = Self(access: access.withBudget(localBudget), system: system)
        if let button = attempt.closeButton(for: handle) {
            return attempt.pressCloseButton(button, for: handle)
        }
        guard access.isCurrent, access.budget?.canContinue != false, let replacement = recoverHandle?() else { return false }
        return close(replacement)
    }

    private func closeButton(for handle: AXActionHandle) -> AXUIElement? {
        guard let budget = access.budget else { return nil }
        repeat {
            guard access.canAct(on: handle), access.prepare(handle.element) else { return nil }
            let (status, raw) = access.reader.accessibility.copy(handle.element, kAXCloseButtonAttribute as CFString)
            if status == .success { return AXElementDecoder.validatedElement(raw) }
            guard status == .cannotComplete else { return nil }
            let wait = min(0.05, budget.remaining)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        } while budget.canContinue
        return nil
    }

    private func pressCloseButton(_ button: AXUIElement, for handle: AXActionHandle) -> Bool {
        guard access.canAct(on: handle), access.prepare(button), access.canAct(on: handle),
              access.cancellation.beginConfirmation() else { return false }
        let status = access.reader.accessibility.perform(button, kAXPressAction as CFString)
        if status == .success { return true }
        guard status == .cannotComplete, access.prepare(handle.element) else { return false }
        return access.reader.accessibility.copy(handle.element, kAXRoleAttribute as CFString).0 == .invalidUIElement
    }

    func windowDidClose(_ id: CGWindowID) -> Bool {
        let deadline = ContinuousClock.now + .milliseconds(200)
        while access.isCurrent, ContinuousClock.now < deadline {
            guard let remaining = system.windowDescriptions(for: [id]) else { return false }
            if remaining.isEmpty { return true }
            usleep(20_000)
        }
        return false
    }
}
