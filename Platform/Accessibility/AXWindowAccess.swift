import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXElementKey: Hashable, @unchecked Sendable {
    let e: AXUIElement

    static func == (lhs: AXElementKey, rhs: AXElementKey) -> Bool { CFEqual(lhs.e, rhs.e) }

    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(e)) }
}

enum AXWindowTitleRead: Equatable {
    case value(String)
    case empty
    case unread(AXError)

    var title: String? {
        if case .value(let title) = self { return title }
        return nil
    }

    func resolvedTitle(previousTitle: String? = nil) -> String {
        switch self {
        case .value(let title): return title
        case .empty: return ""
        case .unread: return previousTitle ?? ""
        }
    }

    static func classify(result: AXError, value: CFTypeRef?) -> Self {
        switch result {
        case .success:
            guard let text = value as? String else { return .unread(.failure) }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? .empty : .value(text)
        case .attributeUnsupported, .noValue:
            return .empty
        default:
            return .unread(result)
        }
    }
}

struct AXWindowSnapshot: Sendable {
    let pid: Int32
    let cgWindowID: UInt32?
    let titleRead: AXWindowTitleRead
    let bounds: CGRect?
    let role: String?
    let subrole: String?
    let isMinimized: Bool
    var isFocusedWindow: Bool
    private let elementKey: AXElementKey
    var element: AXUIElement { elementKey.e }

    let isMinimizedRead: Bool?
    let focusReadUptime: TimeInterval?
    let isModal: Bool?
    let isTopLevel: Bool?
    let isWindowIDTemporarilyUnreadable: Bool

    var title: String? { titleRead.title }

    init(pid: Int32, cgWindowID: UInt32?, titleRead: AXWindowTitleRead, bounds: CGRect?,
         role: String?, subrole: String?, isMinimized: Bool, isFocusedWindow: Bool, element: AXUIElement,
         isMinimizedRead: Bool? = nil, focusReadUptime: TimeInterval? = nil,
         isModal: Bool? = nil, isTopLevel: Bool? = nil, isWindowIDTemporarilyUnreadable: Bool = false) {
        self.pid = pid
        self.cgWindowID = cgWindowID
        self.titleRead = titleRead
        self.bounds = bounds
        self.role = role
        self.subrole = subrole
        self.isMinimized = isMinimized
        self.isFocusedWindow = isFocusedWindow
        elementKey = AXElementKey(e: element)
        self.isMinimizedRead = isMinimizedRead
        self.focusReadUptime = focusReadUptime
        self.isModal = isModal
        self.isTopLevel = isTopLevel
        self.isWindowIDTemporarilyUnreadable = isWindowIDTemporarilyUnreadable
    }
}

struct AXWindowTarget {
    let pid: Int32
    let title: String?
    let bounds: CGRect?
    var cgWindowID: CGWindowID? = nil
    var expectedElement: AXElementKey? = nil
}

struct AXWindowHandle {
    let pid: Int32
    let title: String?
    let bounds: CGRect?
    let element: AXUIElement
}

enum AXWindowReadResult: Sendable {
    case success([AXWindowSnapshot])
    case unread(AXError)

    var windowsOrEmpty: [AXWindowSnapshot] {
        switch self {
        case .success(let windows): return windows
        case .unread: return []
        }
    }

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

struct AXFinderCreationHint: Sendable {
    enum IdentifierEvidence: Sendable {
        case observed(CGWindowID)
        case temporarilyUnreadable
        case notRead
    }

    let element: AXElementKey
    let identifier: IdentifierEvidence

    var windowID: CGWindowID? {
        if case .observed(let id) = identifier { return id }
        return nil
    }
}

struct AXFinderCreationRead {
    var windows: [AXWindowSnapshot] = []
    var unresolved: [AXFinderCreationHint] = []
}

enum AXFocusedWindowRead: Equatable, Sendable {
    case window(CGWindowID)
    case none
    case unread(AXError)
}

struct AXFocusedWindowObservation: Sendable {
    let result: AXFocusedWindowRead
    let observedAt: TimeInterval
    let windowElement: AXElementKey?

    init(result: AXFocusedWindowRead, observedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
         windowElement: AXElementKey? = nil) {
        self.result = result
        self.observedAt = observedAt
        self.windowElement = windowElement
    }
}

enum AXSystemFocusedWindowRead: Equatable, Sendable {
    case window(pid: pid_t, windowID: CGWindowID)
    case none
    case unread(AXError)
}

struct AXSystemFocusedWindowObservation: Sendable {
    let result: AXSystemFocusedWindowRead
    let windowElement: AXElementKey?

    init(result: AXSystemFocusedWindowRead, windowElement: AXElementKey? = nil) {
        self.result = result
        self.windowElement = windowElement
    }
}

protocol AppTrackerWindowReading: Sendable {
    func windows(forPID pid: pid_t) -> [AXWindowSnapshot]
    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult
    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXWindowReadResult
    func createdWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                        cancellation: OperationCancellation) -> [AXWindowSnapshot]
    func finderCreatedWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                              cancellation: OperationCancellation) -> AXFinderCreationRead
    func recoverFinderCreatedWindows(forPID pid: pid_t, hints: [AXFinderCreationHint], messagingTimeout: TimeInterval,
                                     cancellation: OperationCancellation,
                                     permitsWindowID: (CGWindowID) -> Bool) -> [AXWindowSnapshot]
    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation
    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation
}

extension AppTrackerWindowReading {
    func createdWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                        cancellation: OperationCancellation) -> [AXWindowSnapshot] { [] }

    func finderCreatedWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                              cancellation: OperationCancellation) -> AXFinderCreationRead {
        AXFinderCreationRead(windows: createdWindows(forPID: pid, elements: elements,
            messagingTimeout: messagingTimeout, cancellation: cancellation))
    }

    func recoverFinderCreatedWindows(forPID pid: pid_t, hints: [AXFinderCreationHint], messagingTimeout: TimeInterval,
                                     cancellation: OperationCancellation,
                                     permitsWindowID: (CGWindowID) -> Bool) -> [AXWindowSnapshot] {
        let result = finderCreatedWindows(forPID: pid, elements: hints.map(\.element), messagingTimeout: messagingTimeout,
                                          cancellation: cancellation)
        return result.windows.filter { $0.cgWindowID.map(permitsWindowID) == true }
    }

    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        .init(result: .unread(.notImplemented))
    }

    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        AXFocusedWindowObservation(result: .unread(.notImplemented))
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXWindowReadResult {
        guard !cancellation.isCancelled else { return .unread(.cannotComplete) }
        return inventoryWindows(forPID: pid, messagingTimeout: messagingTimeout)
    }
}

protocol AccessibilityOperations: Sendable {
    func application(_ pid: pid_t) -> AXUIElement
    func systemWide() -> AXUIElement?
    func copy(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?)
    func copyAttributes(_ element: AXUIElement, _ attributes: [String]) -> (AXError, [CFTypeRef]?)
    func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError
    func perform(_ element: AXUIElement, _ action: CFString) -> AXError
    func pid(_ element: AXUIElement) -> pid_t?
    func pidResult(_ element: AXUIElement) -> (AXError, pid_t?)
    func windowID(_ element: AXUIElement) -> CGWindowID?
    func windowIDResult(_ element: AXUIElement) -> (AXError, CGWindowID?)
    func setTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError
    func isSettable(_ element: AXUIElement, _ attribute: CFString) -> (AXError, Bool)
}

extension AccessibilityOperations {
    func pidResult(_ element: AXUIElement) -> (AXError, pid_t?) {
        guard let id = pid(element) else { return (.noValue, nil) }
        return (.success, id)
    }

    func windowIDResult(_ element: AXUIElement) -> (AXError, CGWindowID?) {
        guard let id = windowID(element) else { return (.noValue, nil) }
        return (.success, id)
    }

    func systemWide() -> AXUIElement? { nil }
    func copyAttributes(_ element: AXUIElement, _ attributes: [String]) -> (AXError, [CFTypeRef]?) {
        (.notImplemented, nil)
    }
}

func axValue(from value: CFTypeRef) -> AXValue? {
    guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
    return unsafe unsafeDowncast(value, to: AXValue.self)
}

func readAXError(_ value: AXValue, into error: inout AXError) -> Bool {
    unsafe AXValueGetValue(value, .axError, &error)
}

struct NativeAccessibilityOperations: AccessibilityOperations {
    func application(_ pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
    func systemWide() -> AXUIElement? { AXUIElementCreateSystemWide() }

    func copy(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        var value: CFTypeRef?
        let error = unsafe AXUIElementCopyAttributeValue(element, attribute, &value)
        return (error, value)
    }

    func copyAttributes(_ element: AXUIElement, _ attributes: [String]) -> (AXError, [CFTypeRef]?) {
        var values: CFArray?
        let error = unsafe AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
        return (error, values as? [CFTypeRef])
    }

    static func batchStatus(_ batch: (AXError, [CFTypeRef]?)) -> AXError {
        guard batch.0 == .success, let values = batch.1 else { return batch.0 }
        for value in values {
            guard let wrapped = axValue(from: value) else { continue }
            var error = AXError.failure
            if readAXError(wrapped, into: &error), error == .apiDisabled {
                return error
            }
        }
        return .success
    }
    func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
        AXUIElementSetAttributeValue(element, attribute, value)
    }
    func perform(_ element: AXUIElement, _ action: CFString) -> AXError {
        AXUIElementPerformAction(element, action)
    }
    func pid(_ element: AXUIElement) -> pid_t? { pidResult(element).1 }

    func pidResult(_ element: AXUIElement) -> (AXError, pid_t?) {
        var value: pid_t = 0
        let status = unsafe AXUIElementGetPid(element, &value)
        return (status, status == .success ? value : nil)
    }

    func windowID(_ element: AXUIElement) -> CGWindowID? { windowIDResult(element).1 }

    func windowIDResult(_ element: AXUIElement) -> (AXError, CGWindowID?) {
        AXWindowIDBridge.cgWindowIDResult(for: element)
    }
    func setTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError {
        AXUIElementSetMessagingTimeout(element, timeout)
    }
    func isSettable(_ element: AXUIElement, _ attribute: CFString) -> (AXError, Bool) {
        var value = DarwinBoolean(false)
        let error = unsafe AXUIElementIsAttributeSettable(element, attribute, &value)
        return (error, value.boolValue)
    }
}

final class OperationAccessibility: AccessibilityOperations {
    private let base: any AccessibilityOperations
    private let denied = Mutex(false)

    init(_ base: any AccessibilityOperations) { self.base = base }

    var wasDenied: Bool { denied.withLock { $0 } }

    private func call<Value>(whenDenied: Value, status: (Value) -> AXError, _ operation: () -> Value) -> Value {
        guard !wasDenied else { return whenDenied }
        let value = operation()
        if status(value) == .apiDisabled { denied.withLock { $0 = true } }
        return value
    }

    func application(_ pid: pid_t) -> AXUIElement { base.application(pid) }
    func systemWide() -> AXUIElement? { wasDenied ? nil : base.systemWide() }

    func copy(_ element: AXUIElement, _ attribute: CFString) -> (AXError, CFTypeRef?) {
        call(whenDenied: (.apiDisabled, nil), status: { $0.0 }) { base.copy(element, attribute) }
    }

    func copyAttributes(_ element: AXUIElement, _ attributes: [String]) -> (AXError, [CFTypeRef]?) {
        call(whenDenied: (.apiDisabled, nil), status: NativeAccessibilityOperations.batchStatus) {
            base.copyAttributes(element, attributes)
        }
    }

    func set(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
        call(whenDenied: .apiDisabled, status: { $0 }) { base.set(element, attribute, value) }
    }

    func perform(_ element: AXUIElement, _ action: CFString) -> AXError {
        call(whenDenied: .apiDisabled, status: { $0 }) { base.perform(element, action) }
    }

    func pid(_ element: AXUIElement) -> pid_t? { pidResult(element).1 }

    func pidResult(_ element: AXUIElement) -> (AXError, pid_t?) {
        call(whenDenied: (.apiDisabled, nil), status: { $0.0 }) { base.pidResult(element) }
    }

    func windowID(_ element: AXUIElement) -> CGWindowID? { windowIDResult(element).1 }

    func windowIDResult(_ element: AXUIElement) -> (AXError, CGWindowID?) {
        call(whenDenied: (.apiDisabled, nil), status: { $0.0 }) { base.windowIDResult(element) }
    }

    func setTimeout(_ element: AXUIElement, _ timeout: Float) -> AXError {
        call(whenDenied: .apiDisabled, status: { $0 }) { base.setTimeout(element, timeout) }
    }

    func isSettable(_ element: AXUIElement, _ attribute: CFString) -> (AXError, Bool) {
        call(whenDenied: (.apiDisabled, false), status: { $0.0 }) { base.isSettable(element, attribute) }
    }
}

enum AXElementDecoder {
    static func validatedElement(_ value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafe unsafeDowncast(value, to: AXUIElement.self)
    }

    static func validatedElements(_ value: CFTypeRef?, budget: OperationReadBudget? = nil) -> [AXUIElement]? {
        guard let value, CFGetTypeID(value) == CFArrayGetTypeID(), let values = value as? [AnyObject] else { return nil }
        var result: [AXUIElement] = []
        for value in values {
            guard budget?.canContinue ?? true, let element = validatedElement(value) else { return nil }
            result.append(element)
        }
        return result
    }
}

struct AXWindowGeometry: Sendable {
    private let session: AXReadSession
    private var accessibility: any AccessibilityOperations { session.accessibility }

    init(accessibility: any AccessibilityOperations) {
        session = AXReadSession(accessibility: accessibility)
    }

    static let inventoryGeometryAttributes = [kAXPositionAttribute, kAXSizeAttribute].map { $0 as String }

    static func frame(position positionAX: CFTypeRef, size sizeAX: CFTypeRef?) -> CGRect? {
        guard let sizeAX, let position = axValue(from: positionAX),
              let sizeValueRef = axValue(from: sizeAX) else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetType(position) == .cgPoint,
              AXValueGetType(sizeValueRef) == .cgSize,
              unsafe AXValueGetValue(position, .cgPoint, &point),
              unsafe AXValueGetValue(sizeValueRef, .cgSize, &size) else {
            return nil
        }

        let frame = CGRect(origin: point, size: size)
        return WindowFrameMatchPolicy.isValid(frame) ? frame : nil
    }

    func heightAdjustmentFrame(of element: AXUIElement) -> CGRect? {
        guard session.applyMessagingTimeout(0.1, to: element) != .apiDisabled else { return nil }
        let (error, values) = accessibility.copyAttributes(element, Self.inventoryGeometryAttributes + [
            kAXMinimizedAttribute as String, "AXFullScreen",
        ])
        guard error == .success, let values, values.count == 4 else {
            return nil
        }
        guard isInactiveWindowFlag(values[2]), isInactiveWindowFlag(values[3]) else {
            return nil
        }
        let measured = Self.frame(position: values[0], size: values[1])
        return measured
    }

    private func isInactiveWindowFlag(_ value: CFTypeRef) -> Bool {
        if CFGetTypeID(value) == CFNullGetTypeID() { return true }
        if CFGetTypeID(value) == CFBooleanGetTypeID(), let flag = value as? NSNumber { return !flag.boolValue }
        guard let axValue = axValue(from: value) else { return false }
        var error = AXError.failure
        return readAXError(axValue, into: &error) && (error == .attributeUnsupported || error == .noValue)
    }

    func writeWindowSize(_ size: CGSize, to element: AXUIElement) -> AXError {
        var size = size
        guard let value = unsafe AXValueCreate(.cgSize, &size) else { return .illegalArgument }
        return accessibility.set(element, kAXSizeAttribute as CFString, value)
    }

    func writeWindowPosition(_ position: CGPoint, to element: AXUIElement) -> AXError {
        var position = position
        guard let value = unsafe AXValueCreate(.cgPoint, &position) else { return .illegalArgument }
        return accessibility.set(element, kAXPositionAttribute as CFString, value)
    }

}

enum WindowPlatformABI {
    static let validatedMajorVersion = 27
    static let isValidated = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == validatedMajorVersion
}

enum AXWindowIDBridge {
    typealias GetWindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

    static let fallbackAttributeNames = ["AXWindowID", "AXWindowNumber"]

    private static let getWindowFunction: GetWindowFunction? = {
        guard WindowPlatformABI.isValidated else { return nil }
        let frameworkPaths = [
            "/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
            "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"
        ]
        let symbolNames = [
            "_AXUIElementGetWindow",
            "AXUIElementGetWindow"
        ]

        for path in frameworkPaths {
            guard let handle = unsafe dlopen(path, RTLD_LAZY) else { continue }
            for symbolName in symbolNames {
                if let symbol = unsafe dlsym(handle, symbolName) {
                    return unsafe unsafeBitCast(symbol, to: GetWindowFunction.self)
                }
            }
            unsafe dlclose(handle)
        }

        return nil
    }()

    static func cgWindowIDResult(for element: AXUIElement) -> (AXError, UInt32?) {
        guard let getWindowFunction = unsafe getWindowFunction else { return (.notImplemented, nil) }

        var windowID = CGWindowID(0)
        let status = unsafe getWindowFunction(element, &windowID)
        return (status, status == .success && windowID != 0 ? windowID : nil)
    }

    static func cgWindowID(from value: CFTypeRef) -> UInt32? {
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let id = UInt32(exactly: number.doubleValue), id != 0 else { return nil }
            return id
        }

        if let string = value as? String,
           let id = UInt32(string.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return id == 0 ? nil : id
        }

        return nil
    }
}
