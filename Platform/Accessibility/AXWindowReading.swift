import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXReadSession: Sendable {
    typealias WindowIDRead = (id: CGWindowID?, status: AXError)

    private(set) var accessibility: any AccessibilityOperations
    private(set) var budget: OperationReadBudget?
    private(set) var readMessagingTimeout: TimeInterval = 0.1

    init(accessibility: any AccessibilityOperations = NativeAccessibilityOperations()) { self.accessibility = accessibility }

    func trackingDenial() -> (Self, OperationAccessibility) {
        if let tracking = accessibility as? OperationAccessibility { return (self, tracking) }
        var reader = self
        let tracking = OperationAccessibility(accessibility)
        reader.accessibility = tracking
        return (reader, tracking)
    }

    var wasDenied: Bool { (accessibility as? OperationAccessibility)?.wasDenied == true }

    func withOperationBudget(_ budget: OperationReadBudget) -> Self {
        var reader = self
        reader.budget = budget
        return reader
    }

    func limited(to duration: TimeInterval, timeout: TimeInterval?, cancellation: OperationCancellation) -> Self {
        var scoped = self
        if let timeout { scoped.readMessagingTimeout = timeout }
        scoped.budget = budget?.limited(to: duration) ?? OperationReadBudget(maximumDuration: duration, cancellation: cancellation)
        return scoped
    }

    func forFocus(timeout: TimeInterval, cancellation: OperationCancellation) -> Self {
        var scoped = self
        scoped.readMessagingTimeout = timeout
        scoped.budget = OperationReadBudget(maximumDuration: timeout * 2, cancellation: cancellation)
        return scoped
    }

    func stringAttribute(_ attribute: CFString, from element: AXUIElement, maxAttempts: Int = 2) -> String? {
        normalizedString(copyAttributeValue(attribute, from: element, maxAttempts: maxAttempts))
    }

    func normalizedString(_ value: CFTypeRef?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func boolAttribute(_ attribute: CFString, from element: AXUIElement, maxAttempts: Int = 2) -> Bool? {
        guard let value = copyAttributeValue(attribute, from: element, maxAttempts: maxAttempts),
              CFGetTypeID(value) == CFBooleanGetTypeID(), let number = value as? NSNumber else {
            return nil
        }
        return number.boolValue
    }

    func cgWindowID(for element: AXUIElement, maxAttempts: Int = 2, messagingTimeout: TimeInterval? = nil) -> UInt32? {
        readCGWindowID(for: element, maxAttempts: maxAttempts, messagingTimeout: messagingTimeout).id
    }

    func readCGWindowID(for element: AXUIElement, maxAttempts: Int,
                                 messagingTimeout: TimeInterval?) -> WindowIDRead {
        guard budget?.canContinue != false else { return (nil, .cannotComplete) }
        applyMessagingTimeout(messagingTimeout, to: element)
        let (bridgeStatus, bridgedID) = accessibility.windowIDResult(element)
        if let bridgedID { return (bridgedID, bridgeStatus) }

        var status = bridgeStatus
        for name in AXWindowIDBridge.fallbackAttributeNames {
            var value: CFTypeRef?
            let fallbackStatus = copyAttributeValue(name as CFString, from: element, into: &value,
                                                     maxAttempts: maxAttempts)
            if fallbackStatus == .success, let value, let id = AXWindowIDBridge.cgWindowID(from: value) {
                return (id, .success)
            }
            if fallbackStatus == .invalidUIElement || fallbackStatus == .apiDisabled
                || (fallbackStatus == .cannotComplete && status != .invalidUIElement && status != .apiDisabled) {
                status = fallbackStatus
            }
        }
        return (nil, status)
    }

    func matchesCGWindowID(
        _ expected: CGWindowID,
        element: AXUIElement,
        messagingTimeout: TimeInterval
    ) -> Bool? {
        let readBudget = budget?.limited(to: messagingTimeout) ??
            OperationReadBudget(maximumDuration: messagingTimeout, cancellation: OperationCancellation())
        let reader = withOperationBudget(readBudget)
        guard let actual = reader.cgWindowID(for: element, maxAttempts: 1, messagingTimeout: messagingTimeout),
              readBudget.canContinue else { return nil }
        return actual == expected
    }

    func elementAttribute(
        _ attribute: CFString,
        from element: AXUIElement,
        maxAttempts: Int = 2
    ) -> AXUIElement? {
        AXElementDecoder.validatedElement(copyAttributeValue(attribute, from: element, maxAttempts: maxAttempts))
    }

    func copyAttributeValue(
        _ attribute: CFString,
        from element: AXUIElement,
        maxAttempts: Int = 2
    ) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = copyAttributeValue(attribute, from: element, into: &value, maxAttempts: maxAttempts)
        return result == .success ? value : nil
    }

    @discardableResult
    func copyAttributeValue(
        _ attribute: CFString,
        from element: AXUIElement,
        into value: inout CFTypeRef?,
        maxAttempts: Int = 2
    ) -> AXError {
        var attempt = 0
        var lastResult: AXError = .failure
        while attempt < maxAttempts {
            if let budget {
                guard budget.canContinue else { return .cannotComplete }
                applyMessagingTimeout(min(readMessagingTimeout, budget.remaining), to: element)
            }
            let result: AXError
            (result, value) = accessibility.copy(element, attribute)
            if result == .success {
                return result
            }

            lastResult = result
            if result != .cannotComplete {
                return result
            }

            attempt += 1
        }

        return lastResult
    }

    func numericWindowIDAttribute(
        _ attribute: CFString,
        from element: AXUIElement,
        maxAttempts: Int
    ) -> UInt32? {
        guard let value = copyAttributeValue(attribute, from: element, maxAttempts: maxAttempts) else {
            return nil
        }
        return AXWindowIDBridge.cgWindowID(from: value)
    }

    @discardableResult
    func applyMessagingTimeout(_ timeout: TimeInterval?, to element: AXUIElement) -> AXError? {
        guard let timeout else { return nil }
        let boundedTimeout = min(timeout, budget?.remaining ?? timeout)
        guard boundedTimeout > 0 else { return nil }
        return accessibility.setTimeout(element, Float(boundedTimeout))
    }

}
