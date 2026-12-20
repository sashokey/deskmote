import AppKit
import ApplicationServices
import Foundation

struct WindowCommandCapture: Sendable {
    let access: AXCommandAccess

    func resolve(_ target: AXWindowTarget, record: WindowRecord, switches: ActionExecutionSwitches,
                 hiddenFinder: Bool, isFinderWindow: Bool) -> WindowHandleCaptureOutcome<AXActionHandle> {
        WindowHandleCapturePlan.capture(
            cachedEnabled: switches.axElementCacheEnabled,
            fastEnabled: switches.fastWindowHandleEnabled,
            cgWindowID: record.cgWindowID,
            justUnhid: hiddenFinder,
            cached: {
                let handle = captureHandleFromCache(
                    $0,
                    pid: record.pid,
                    title: record.title,
                    bounds: record.bounds,
                    expectedElement: target.expectedElement
                )
                return WindowHandleCaptureOutcome(handle, accessDenied: access.reader.wasDenied)
            },
            fast: {
                let handle = captureHandleByCGWindowID(
                    $0,
                    pid: record.pid,
                    title: record.title,
                    bounds: record.bounds,
                    expectedElement: target.expectedElement
                )
                return WindowHandleCaptureOutcome(handle, accessDenied: access.reader.wasDenied)
            },
            fallback: { expectedCGWindowID in
                var fallbackTarget = target
                fallbackTarget.cgWindowID = expectedCGWindowID
                let handle = captureHandle(
                    for: fallbackTarget,
                    attempts: isFinderWindow ? 3 : 1,
                    retryIntervalMicroseconds: isFinderWindow ? 150_000 : 0
                )
                return WindowHandleCaptureOutcome(handle, accessDenied: access.reader.wasDenied)
            }
        )
    }

    func captureHandleFromCache(
        _ cgWindowID: CGWindowID,
        pid: Int32,
        title: String?,
        bounds: CGRect?,
        expectedElement: AXElementKey? = nil
    ) -> AXActionHandle? {
        guard access.isCurrent, access.budget?.canContinue != false else { return nil }
        guard let element = AXElementCache.shared.element(pid: pid, cgWindowID: cgWindowID) else {
            return nil
        }
        if let expectedElement, AXElementKey(e: element) != expectedElement { return nil }
        let matches = access.reader.matchesCGWindowID(cgWindowID, element: element, messagingTimeout: 0.05)
        guard access.isCurrent else { return nil }
        switch matches {
        case .some(true):
            return AXActionHandle(pid: pid, title: title, bounds: bounds, element: element, cgWindowID: cgWindowID)
        case .some(false):
            AXElementCache.shared.remove(pid: pid, cgWindowID: cgWindowID, matching: element)
            return nil
        case .none:
            return nil
        }
    }

    func captureHandleByCGWindowID(
        _ cgWindowID: CGWindowID,
        pid: Int32,
        title: String?,
        bounds: CGRect?,
        expectedElement: AXElementKey? = nil
    ) -> AXActionHandle? {
        guard access.isCurrent, access.budget?.canContinue != false else { return nil }
        let captureBudget = access.budget?.limited(to: 0.1)
            ?? OperationReadBudget(maximumDuration: 0.1, cancellation: access.cancellation)
        guard let handle = AXWindowCapture(session: access.reader.withOperationBudget(captureBudget)).captureHandle(
            forPID: pid,
            cgWindowID: cgWindowID,
            messagingTimeout: 0.1,
            expectedElement: expectedElement
        ) else { return nil }
        return Self.fastHandle(
            from: handle,
            target: AXWindowTarget(pid: pid, title: title, bounds: bounds, cgWindowID: cgWindowID)
        )
    }

    static func fastHandle(from handle: AXWindowHandle, target: AXWindowTarget) -> AXActionHandle {
        return AXActionHandle(
            pid: target.pid,
            title: target.title,
            bounds: target.bounds,
            element: handle.element,
            cgWindowID: target.cgWindowID
        )
    }

    func captureHandle(
        for target: AXWindowTarget,
        attempts: Int = 1,
        retryIntervalMicroseconds: useconds_t = 0
    ) -> AXActionHandle? {
        guard let handle = AXWindowCapture(session: access.reader).captureHandle(
            for: target,
            attempts: attempts,
            retryIntervalMicroseconds: retryIntervalMicroseconds,
            messagingTimeout: 0.5,
            cancellation: access.cancellation
        ) else {
            return nil
        }
        return AXActionHandle(
            pid: target.pid,
            title: handle.title,
            bounds: handle.bounds,
            element: handle.element,
            cgWindowID: target.cgWindowID
        )
    }

}
