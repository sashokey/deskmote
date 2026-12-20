import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXWindowInventory: Sendable {
    let session: AXReadSession

    func readWindows(forPID pid: pid_t, messagingTimeout: TimeInterval?,
                             cancellation: OperationCancellation = OperationCancellation(),
                             expectedElement: AXElementKey? = nil) -> AXWindowReadResult {
        let (scoped, tracking) = session.trackingDenial()
        if let messagingTimeout {
            guard messagingTimeout.isFinite, messagingTimeout > 0 else { return .unread(.illegalArgument) }
        }
        let reader = scoped.limited(to: 2, timeout: messagingTimeout, cancellation: cancellation)
        let result = Self(session: reader).readWindowsWithinBudget(forPID: pid, messagingTimeout: messagingTimeout,
                                                                  expectedElement: expectedElement)
        return tracking.wasDenied ? .unread(.apiDisabled) : result
    }

    private func readWindowsWithinBudget(forPID pid: pid_t, messagingTimeout: TimeInterval?,
                                         expectedElement: AXElementKey?) -> AXWindowReadResult {
        guard session.budget?.canContinue ?? true else { return .unread(.cannotComplete) }
        let appElement = session.accessibility.application(pid)
        session.applyMessagingTimeout(messagingTimeout, to: appElement)

        var rawWindows: CFTypeRef?
        let maxAttempts = messagingTimeout == nil ? 2 : 1
        let result = session.copyAttributeValue(
            kAXWindowsAttribute as CFString,
            from: appElement,
            into: &rawWindows,
            maxAttempts: maxAttempts
        )
        guard result == .success else { return .unread(result) }
        guard var elements = AXElementDecoder.validatedElements(rawWindows, budget: session.budget) else {
            return .unread(session.budget?.canContinue == false ? .cannotComplete : .failure)
        }

        let focusedElement: AXUIElement?
        let focusReadUptime: TimeInterval?
        switch AXWindowFocus(session: session).readFocusedElement(forPID: pid, from: appElement, maxAttempts: maxAttempts) {
        case .window(let element, let sampleTime):
            focusedElement = element
            focusReadUptime = sampleTime
        case .none(let sampleTime):
            focusedElement = nil
            focusReadUptime = sampleTime
        case .unread:
            focusedElement = nil
            focusReadUptime = nil
        }
        let mainElement = session.elementAttribute(kAXMainWindowAttribute as CFString, from: appElement, maxAttempts: maxAttempts)
        for element in [focusedElement, mainElement].compactMap({ $0 }) {
            guard !elements.contains(where: { CFEqual($0, element) }) else { continue }
            elements.append(element)
        }
        if let expectedElement {
            guard let element = elements.first(where: { AXElementKey(e: $0) == expectedElement }) else {
                return .success([])
            }
            elements = [element]
        }
        return AXSnapshotReader(session: session).readInventorySnapshots(elements: elements, pid: pid, maxAttempts: maxAttempts,
                                      focusedElement: focusedElement, focusReadUptime: focusReadUptime)
    }

}

struct AXSnapshotReader: Sendable {
    let session: AXReadSession
    typealias AttributeRead = (error: AXError, value: CFTypeRef?)
    enum InventorySnapshotRead {
        case snapshot(AXWindowSnapshot)
        case unread(AXError, roleRead: AttributeRead? = nil)
    }

    enum TransientBatchRecovery {
        case synchronous, deferred
    }

    private static let inventoryWindowAttributes = AXWindowGeometry.inventoryGeometryAttributes + [kAXRoleAttribute, kAXSubroleAttribute].map { $0 as String }
    private static let inventoryAttributes = [kAXMinimizedAttribute, kAXTitleAttribute].map { $0 as String } + inventoryWindowAttributes

    func readInventorySnapshots(elements: [AXUIElement], pid: pid_t, maxAttempts: Int,
                                        focusedElement: AXUIElement?, focusReadUptime: TimeInterval?) -> AXWindowReadResult {
        var snapshots: [AXWindowSnapshot] = []
        for element in elements {
            guard session.budget?.canContinue ?? true else { return .unread(.cannotComplete) }
            guard let ownerPID = session.accessibility.pid(element) else { return .unread(.cannotComplete) }
            guard ownerPID == pid else { continue }
            switch readInventorySnapshot(element, pid: pid, maxAttempts: maxAttempts, focusedElement: focusedElement,
                                         focusReadUptime: focusReadUptime) {
            case .snapshot(let snapshot): snapshots.append(snapshot)
            case .unread(let error, _): return .unread(error)
            }
        }
        guard session.budget?.canContinue ?? true else { return .unread(.cannotComplete) }
        return .success(snapshots)
    }

    func readInventorySnapshot(_ element: AXUIElement, pid: pid_t, maxAttempts: Int,
                                       focusedElement: AXUIElement?, focusReadUptime: TimeInterval?,
                                       batchRecovery: TransientBatchRecovery = .synchronous) -> InventorySnapshotRead {
        let batch = readInventoryAttributes(from: element)
        func attribute(_ name: String, recoveringTransientError: Bool = false) -> AttributeRead {
            if let read = batch[name] {
                let malformed = read.error == .success && !isValidInventoryValue(read.value, attribute: name)
                let recoverable = recoveringTransientError && Self.isTransientInventoryError(read.error)
                    && (batchRecovery == .synchronous || read.error != .cannotComplete)
                if !malformed && !recoverable { return read }
            }
            var value: CFTypeRef?
            let error = session.copyAttributeValue(name as CFString, from: element, into: &value, maxAttempts: maxAttempts)
            guard error == .success else { return (error, nil) }
            guard isValidInventoryValue(value, attribute: name) else { return (.failure, nil) }
            return (.success, value)
        }
        let minimizedRead = attribute(kAXMinimizedAttribute as String)
        let minimized: Bool?
        switch minimizedRead.error {
        case .success:
            guard let value = minimizedRead.value as? NSNumber else { return .unread(.failure) }
            minimized = value.boolValue
        case .attributeUnsupported, .noValue:
            minimized = nil
        default:
            return .unread(minimizedRead.error, roleRead: batch[kAXRoleAttribute as String])
        }
        let titleRead = attribute(kAXTitleAttribute as String)
        let title = AXWindowTitleRead.classify(result: titleRead.error, value: titleRead.value)
        var values: [String: CFTypeRef] = [:]
        for name in Self.inventoryWindowAttributes {
            let read = attribute(name, recoveringTransientError: true)
            switch read.error {
            case .success: values[name] = read.value
            case .attributeUnsupported, .noValue: break
            default:
                let needsRecovery = batchRecovery == .deferred && read.error == .cannotComplete
                guard !needsRecovery, minimized == true, AXWindowGeometry.inventoryGeometryAttributes.contains(name),
                      Self.isTransientInventoryError(read.error) else {
                    let roleName = kAXRoleAttribute as String
                    let role: AttributeRead? = if name == roleName { read }
                        else if let value = values[roleName] { (.success, value) }
                        else { batch[roleName] }
                    return .unread(read.error, roleRead: role)
                }
            }
        }
        let windowID = session.readCGWindowID(for: element, maxAttempts: maxAttempts, messagingTimeout: nil)
        let bounds = values[kAXPositionAttribute as String].flatMap { position in
            AXWindowGeometry.frame(position: position, size: values[kAXSizeAttribute as String])
        }
        let role = session.normalizedString(values[kAXRoleAttribute as String])
        let subrole = session.normalizedString(values[kAXSubroleAttribute as String])
        var isModal: Bool?
        var isTopLevel: Bool?
        if subrole == kAXDialogSubrole as String || subrole == kAXUnknownSubrole as String {
            isModal = session.boolAttribute(kAXModalAttribute as CFString, from: element, maxAttempts: maxAttempts)
            if let parent = session.elementAttribute(kAXParentAttribute as CFString, from: element, maxAttempts: maxAttempts) {
                isTopLevel = session.accessibility.pid(parent) == pid
                    && session.stringAttribute(kAXRoleAttribute as CFString, from: parent, maxAttempts: maxAttempts) == kAXApplicationRole as String
            }
        }
        return .snapshot(AXWindowSnapshot(
            pid: pid,
            cgWindowID: windowID.id,
            titleRead: title,
            bounds: bounds,
            role: role,
            subrole: subrole,
            isMinimized: minimized ?? false,
            isFocusedWindow: focusedElement.map { CFEqual($0, element) } ?? false,
            element: element,
            isMinimizedRead: minimized,
            focusReadUptime: focusReadUptime,
            isModal: isModal, isTopLevel: isTopLevel,
            isWindowIDTemporarilyUnreadable: windowID.id == nil && windowID.status == .cannotComplete
        ))
    }

    private static func isTransientInventoryError(_ error: AXError) -> Bool {
        error == .cannotComplete || error == .failure
    }

    private func isValidInventoryValue(_ value: CFTypeRef?, attribute: String) -> Bool {
        guard let value else { return false }
        switch attribute {
        case kAXPositionAttribute: return axValue(from: value).map(AXValueGetType) == .cgPoint
        case kAXSizeAttribute: return axValue(from: value).map(AXValueGetType) == .cgSize
        case kAXMinimizedAttribute: return CFGetTypeID(value) == CFBooleanGetTypeID()
        default: return CFGetTypeID(value) == CFStringGetTypeID()
        }
    }

    private func readInventoryAttributes(from element: AXUIElement) -> [String: AttributeRead] {
        let attributes = Self.inventoryAttributes
        guard session.budget?.canContinue ?? true else {
            return [kAXMinimizedAttribute as String: (.cannotComplete, nil)]
        }
        session.applyMessagingTimeout(min(session.readMessagingTimeout, session.budget?.remaining ?? session.readMessagingTimeout), to: element)
        let (error, values) = session.accessibility.copyAttributes(element, attributes)
        switch error {
        case .notImplemented, .attributeUnsupported, .illegalArgument, .failure:
            return [:]
        case .success:
            guard let values, values.count == attributes.count else { return [:] }
            var result: [String: AttributeRead] = [:]
            for (attribute, value) in zip(attributes, values) {
                if CFGetTypeID(value) == CFNullGetTypeID() { continue }
                var error = AXError.failure
                if let axValue = axValue(from: value), readAXError(axValue, into: &error) {
                    result[attribute] = (error, nil)
                } else {
                    result[attribute] = (.success, value)
                }
            }
            return result
        default:
            return [kAXMinimizedAttribute as String: (error, nil)]
        }
    }

}
