import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXWindowFocus: Sendable {
    let session: AXReadSession

    enum FocusedElementRead {
        case window(AXUIElement, observedAt: TimeInterval)
        case none(observedAt: TimeInterval)
        case unread(AXError)
    }

    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        let (scoped, tracking) = session.trackingDenial()
        let result = Self(session: scoped).readLocalFocus(forPID: pid, messagingTimeout: messagingTimeout, cancellation: cancellation)
        return tracking.wasDenied ? .init(result: .unread(.apiDisabled)) : result
    }

    private func readLocalFocus(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        guard messagingTimeout.isFinite, messagingTimeout > 0 else { return .init(result: .unread(.illegalArgument)) }
        let reader = session.forFocus(timeout: messagingTimeout, cancellation: cancellation)
        let application = session.accessibility.application(pid)
        let focus = Self(session: reader).readFocusedElement(forPID: pid, from: application, maxAttempts: 1)
        let element: AXUIElement
        let observedAt: TimeInterval
        switch focus {
        case .window(let focused, let sampleTime):
            element = focused
            observedAt = sampleTime
        case .none(let sampleTime): return .init(result: .none, observedAt: sampleTime)
        case .unread(let error): return .init(result: .unread(error))
        }
        guard let remaining = reader.budget?.remaining, remaining > 0 else { return .init(result: .unread(.cannotComplete)) }
        reader.applyMessagingTimeout(min(messagingTimeout, remaining), to: element)
        guard let id = reader.cgWindowID(for: element, maxAttempts: 1), id != 0 else { return .init(result: .unread(.failure)) }
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        return .init(result: .window(id), observedAt: observedAt, windowElement: AXElementKey(e: element))
    }

    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        let (scoped, tracking) = session.trackingDenial()
        let result = Self(session: scoped).readSystemFocus(messagingTimeout: messagingTimeout, cancellation: cancellation)
        return tracking.wasDenied ? .init(result: .unread(.apiDisabled)) : result
    }

    private func readSystemFocus(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        guard messagingTimeout.isFinite, messagingTimeout > 0 else { return .init(result: .unread(.illegalArgument)) }
        let reader = session.forFocus(timeout: messagingTimeout, cancellation: cancellation)
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        guard let system = session.accessibility.systemWide() else { return .init(result: .unread(.notImplemented)) }
        let (error, value) = session.accessibility.copy(system, kAXFocusedUIElementAttribute as CFString)
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        if error == .noValue { return .init(result: .none) }
        guard error == .success else { return .init(result: .unread(error)) }
        guard let focused = AXElementDecoder.validatedElement(value) else { return .init(result: .unread(.failure)) }
        guard let pid = session.accessibility.pid(focused) else { return .init(result: .unread(.invalidUIElement)) }
        var role: CFTypeRef?
        let roleError = reader.copyAttributeValue(kAXRoleAttribute as CFString, from: focused, into: &role, maxAttempts: 1)
        guard roleError == .success else { return .init(result: .unread(roleError)) }
        let window: AXUIElement?
        if role as? String == kAXWindowRole as String {
            window = focused
        } else {
            var windowValue: CFTypeRef?
            let windowError = reader.copyAttributeValue(kAXWindowAttribute as CFString, from: focused, into: &windowValue, maxAttempts: 1)
            switch windowError {
            case .noValue: window = nil
            case .success:
                guard let element = AXElementDecoder.validatedElement(windowValue) else { return .init(result: .unread(.failure)) }
                window = element
            default: return .init(result: .unread(windowError))
            }
        }
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        let observation: AXSystemFocusedWindowObservation
        if let window {
            guard session.accessibility.pid(window) == pid else { return .init(result: .unread(.invalidUIElement)) }
            guard let remaining = reader.budget?.remaining, remaining > 0 else { return .init(result: .unread(.cannotComplete)) }
            reader.applyMessagingTimeout(min(messagingTimeout, remaining), to: window)
            guard let id = reader.cgWindowID(for: window, maxAttempts: 1), id != 0 else { return .init(result: .unread(.failure)) }
            observation = .init(result: .window(pid: pid, windowID: id), windowElement: AXElementKey(e: window))
        } else {
            observation = .init(result: .none)
        }
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        let (latestError, latest) = session.accessibility.copy(system, kAXFocusedUIElementAttribute as CFString)
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        guard latestError == .success else { return .init(result: .unread(latestError)) }
        guard let latest = AXElementDecoder.validatedElement(latest), CFEqual(latest, focused), session.accessibility.pid(focused) == pid,
              window.map({ session.accessibility.pid($0) == pid }) ?? true else { return .init(result: .unread(.invalidUIElement)) }
        guard reader.budget?.canContinue == true else { return .init(result: .unread(.cannotComplete)) }
        return observation
    }

    func focusedWindow(forPID pid: pid_t, messagingTimeout: TimeInterval? = nil) -> AXUIElement? {
        let app = session.accessibility.application(pid)
        session.applyMessagingTimeout(messagingTimeout, to: app)
        guard case .window(let element, _) = readFocusedElement(forPID: pid, from: app,
            maxAttempts: messagingTimeout == nil ? 2 : 1) else { return nil }
        return element
    }

    func readFocusedElement(forPID pid: pid_t, from application: AXUIElement, maxAttempts: Int) -> FocusedElementRead {
        var value: CFTypeRef?
        let error = session.copyAttributeValue(kAXFocusedWindowAttribute as CFString, from: application, into: &value,
                                       maxAttempts: maxAttempts)
        let observedAt = ProcessInfo.processInfo.systemUptime
        guard session.budget?.canContinue != false else { return .unread(.cannotComplete) }
        if error == .noValue { return .none(observedAt: observedAt) }
        guard error == .success else { return .unread(error) }
        guard let element = AXElementDecoder.validatedElement(value) else { return .unread(.failure) }
        guard session.accessibility.pid(element) == pid else { return .unread(.invalidUIElement) }
        guard session.budget?.canContinue != false else { return .unread(.cannotComplete) }
        return .window(element, observedAt: observedAt)
    }

}
