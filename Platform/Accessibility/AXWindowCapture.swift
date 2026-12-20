import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXWindowCapture: Sendable {
    let session: AXReadSession

    init(session: AXReadSession) { self.session = session }
    init(accessibility: any AccessibilityOperations) { self.init(session: AXReadSession(accessibility: accessibility)) }

    func captureHandle(
        for target: AXWindowTarget,
        attempts: Int = 1,
        retryIntervalMicroseconds: useconds_t = 0,
        messagingTimeout: TimeInterval? = nil,
        cancellation: OperationCancellation = OperationCancellation()
    ) -> AXWindowHandle? {
        guard !cancellation.isCancelled, !session.wasDenied, session.budget?.canContinue != false else { return nil }
        let boundedAttempts = max(1, attempts)

        for attempt in 0..<boundedAttempts {
            guard !cancellation.isCancelled, session.budget?.canContinue != false else { return nil }
            let candidates: [AXWindowSnapshot]
            switch AXWindowInventory(session: session).readWindows(forPID: target.pid, messagingTimeout: messagingTimeout,
                               cancellation: cancellation, expectedElement: target.expectedElement) {
            case .success(let snapshots): candidates = snapshots
            case .unread(.apiDisabled): return nil
            case .unread: candidates = []
            }
            guard !cancellation.isCancelled, session.budget?.canContinue != false else { return nil }
            if let snapshot = bestMatch(for: target, from: candidates) {
                return AXWindowHandle(
                    pid: target.pid,
                    title: snapshot.title,
                    bounds: snapshot.bounds,
                    element: snapshot.element
                )
            }

            if attempt < boundedAttempts - 1, retryIntervalMicroseconds > 0 {
                let interval = Double(retryIntervalMicroseconds) / 1_000_000
                let wait = min(interval, session.budget?.remaining ?? interval)
                if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
            }
        }

        return nil
    }

    func captureHandle(
        forPID pid: pid_t,
        cgWindowID: CGWindowID,
        messagingTimeout: TimeInterval = 0.1,
        expectedElement: AXElementKey? = nil
    ) -> AXWindowHandle? {
        guard session.budget?.canContinue != false, !session.wasDenied,
              cgWindowID != 0,
              messagingTimeout.isFinite,
              messagingTimeout > 0 else {
            return nil
        }

        let deadline = ProcessInfo.processInfo.systemUptime + min(messagingTimeout, session.budget?.remaining ?? messagingTimeout)
        let appElement = session.accessibility.application(pid)

        func remainingTimeout() -> TimeInterval? {
            guard session.budget?.canContinue != false, !session.wasDenied else { return nil }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            return remaining > 0 ? remaining : nil
        }

        func matches(_ element: AXUIElement) -> Bool {
            if let expectedElement, AXElementKey(e: element) != expectedElement { return false }
            guard session.accessibility.pid(element) == pid, let timeout = remainingTimeout() else { return false }
            session.applyMessagingTimeout(timeout, to: element)
            if let bridgedID = session.accessibility.windowID(element) {
                return bridgedID == cgWindowID
            }

            for attribute in AXWindowIDBridge.fallbackAttributeNames {
                guard let timeout = remainingTimeout() else { return false }
                session.applyMessagingTimeout(timeout, to: element)
                if let id = session.numericWindowIDAttribute(attribute as CFString, from: element, maxAttempts: 1) {
                    return id == cgWindowID
                }
            }
            return false
        }

        func elementAttributeWithinDeadline(_ attribute: CFString) -> AXUIElement? {
            guard let timeout = remainingTimeout() else { return nil }
            session.applyMessagingTimeout(timeout, to: appElement)
            return session.elementAttribute(attribute, from: appElement, maxAttempts: 1)
        }

        if let focused = elementAttributeWithinDeadline(kAXFocusedWindowAttribute as CFString),
           matches(focused) {
            return AXWindowHandle(pid: pid, title: nil, bounds: nil, element: focused)
        }
        if let main = elementAttributeWithinDeadline(kAXMainWindowAttribute as CFString),
           matches(main) {
            return AXWindowHandle(pid: pid, title: nil, bounds: nil, element: main)
        }

        guard let timeout = remainingTimeout() else { return nil }
        session.applyMessagingTimeout(timeout, to: appElement)
        var rawWindows: CFTypeRef?
        guard session.copyAttributeValue(
            kAXWindowsAttribute as CFString,
            from: appElement,
            into: &rawWindows,
            maxAttempts: 1
        ) == .success,
              let elements = AXElementDecoder.validatedElements(rawWindows, budget: session.budget),
              let element = elements.first(where: matches) else {
            return nil
        }

        return AXWindowHandle(
            pid: pid,
            title: nil,
            bounds: nil,
            element: element
        )
    }

    private func bestMatch(
        for target: AXWindowTarget,
        from snapshots: [AXWindowSnapshot]
    ) -> AXWindowSnapshot? {
        if target.expectedElement != nil, target.cgWindowID == nil {
            return snapshots.first
        }
        let candidates = snapshots.map {
            AXWindowMatchPolicy.Candidate(title: $0.title, bounds: $0.bounds, cgWindowID: $0.cgWindowID)
        }
        guard let index = AXWindowMatchPolicy.unambiguousCandidateIndex(
            targetTitle: target.title,
            targetBounds: target.bounds,
            candidates: candidates,
            expectedCGWindowID: target.cgWindowID
        ) else { return nil }
        return snapshots[index]
    }

}
