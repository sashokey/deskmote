import AppKit
import ApplicationServices
import Foundation

struct WindowMinimization: Sendable {
    let access: AXCommandAccess
    let system: any WindowSystemAccess

    enum MinimizeResult {
        case confirmed
        case buttonUnavailable
        case awaitingConfirmation
        case acceptedUnchanged
        case rejected

        var success: Bool { self == .confirmed }
    }

    private func minimizeButton(for handle: AXActionHandle) -> AXUIElement? {
        for _ in 0..<2 {
            guard access.canAct(on: handle), access.prepare(handle.element) else { return nil }
            let (result, value) = access.reader.accessibility.copy(handle.element, kAXMinimizeButtonAttribute as CFString)
            guard access.isCurrent, access.budget?.canContinue != false else { return nil }
            if result == .success {
                return AXElementDecoder.validatedElement(value)
            }
            guard result == .cannotComplete else { return nil }
            let wait = min(0.02, access.budget?.remaining ?? 0.02)
            if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        }
        return nil
    }

    func minimize(_ handle: AXActionHandle) -> MinimizeResult {
        guard access.budget != nil else {
            let budget = OperationReadBudget(maximumDuration: 3, cancellation: access.cancellation)
            return Self(access: access.withBudget(budget), system: system).minimize(handle)
        }
        guard let write = access.setMinimized(true, for: handle) else { return .buttonUnavailable }
        switch write {
        case .success: return verifyMinimization(handle, pending: .acceptedUnchanged)
        case .cannotComplete: return verifyMinimization(handle)
        default: return pressMinimizeButton(for: handle)
        }
    }

    private func pressMinimizeButton(for handle: AXActionHandle) -> MinimizeResult {
        guard let button = minimizeButton(for: handle) else {
            return verifyMinimization(handle).success ? .confirmed : .buttonUnavailable
        }
        return pressMinimizeButton(button, for: handle)
    }

    private func pressMinimizeButton(_ button: AXUIElement, for handle: AXActionHandle) -> MinimizeResult {
        guard access.canAct(on: handle), access.prepare(button), access.canAct(on: handle) else { return .buttonUnavailable }
        let reply = access.reader.accessibility.perform(button, kAXPressAction as CFString)
        guard reply == .success || reply == .cannotComplete else { return .rejected }
        return verifyMinimization(handle)
    }

    private func verifyMinimization(_ handle: AXActionHandle, pending: MinimizeResult = .awaitingConfirmation) -> MinimizeResult {
        guard access.canAct(on: handle), access.prepare(handle.element),
              let minimized = access.reader.boolAttribute(kAXMinimizedAttribute as CFString, from: handle.element),
              access.isCurrent else { return .awaitingConfirmation }
        return minimized ? .confirmed : pending
    }

    private func recoverIgnoredWrite(_ handle: AXActionHandle) -> MinimizeResult {
        guard let id = handle.cgWindowID, let button = minimizeButton(for: handle) else { return .rejected }
        let result = verifyMinimization(handle, pending: .acceptedUnchanged)
        guard result == .acceptedUnchanged else { return result }
        guard let rows = system.windowDescriptions(for: [id]), rows.count == 1,
              WindowCommandIdentity.ownerPID(for: id, in: rows) == handle.pid,
              rows[0].layer == 0,
              rows[0].isOnScreen == true else { return .rejected }
        return pressMinimizeButton(button, for: handle)
    }

    private func waitToConfirm(_ delay: TimeInterval) -> Bool {
        guard access.isCurrent, let budget = access.budget, budget.canContinue else { return false }
        let wait = min(delay, budget.remaining)
        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
        return access.isCurrent && budget.canContinue
    }

    func minimizeAndConfirm(_ handle: AXActionHandle, recoverFinder: (() -> AXActionHandle?)?) -> Bool {
        let delay: TimeInterval = 0.12
        let attempts = 8
        var current = handle
        var result = minimize(current)
        for attempt in 0..<attempts {
            switch result {
            case .confirmed: return true
            case .rejected: return false
            case .awaitingConfirmation, .acceptedUnchanged:
                guard waitToConfirm(delay) else { return false }
                result = verifyMinimization(current, pending: result)
            case .buttonUnavailable:
                let recover = attempt == 0 && recoverFinder != nil
                guard waitToConfirm(recover ? 0.1 : delay) else { return false }
                if recover, let replacement = recoverFinder?() { current = replacement }
                result = minimize(current)
                if result == .acceptedUnchanged { result = .awaitingConfirmation }
            }
        }
        guard result == .acceptedUnchanged else { return result.success }
        result = recoverIgnoredWrite(current)
        for _ in 0..<attempts {
            guard result == .awaitingConfirmation else { break }
            guard waitToConfirm(delay) else { return false }
            result = verifyMinimization(current)
        }
        return result.success
    }
}
