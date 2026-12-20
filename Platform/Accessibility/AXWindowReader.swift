import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXWindowReader: AppTrackerWindowReading, Sendable {
    let session: AXReadSession

    init(accessibility: any AccessibilityOperations = NativeAccessibilityOperations()) {
        session = AXReadSession(accessibility: accessibility)
    }

    init(session: AXReadSession) { self.session = session }

    func withOperationBudget(_ budget: OperationReadBudget) -> Self {
        Self(session: session.withOperationBudget(budget))
    }

    func trackingDenial() -> (Self, OperationAccessibility) {
        let (reader, tracking) = session.trackingDenial()
        return (Self(session: reader), tracking)
    }

    var wasDenied: Bool { session.wasDenied }

    func windows(forPID pid: pid_t) -> [AXWindowSnapshot] {
        windowReadResult(forPID: pid).windowsOrEmpty
    }

    func windowReadResult(forPID pid: pid_t) -> AXWindowReadResult {
        AXWindowInventory(session: session).readWindows(forPID: pid, messagingTimeout: nil)
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval) -> AXWindowReadResult {
        AXWindowInventory(session: session).readWindows(forPID: pid, messagingTimeout: messagingTimeout)
    }

    func inventoryWindows(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXWindowReadResult {
        AXWindowInventory(session: session).readWindows(forPID: pid, messagingTimeout: messagingTimeout, cancellation: cancellation)
    }

    func createdWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                        cancellation: OperationCancellation) -> [AXWindowSnapshot] {
        AXCreatedWindows(session: session).createdWindows(forPID: pid, elements: elements,
            messagingTimeout: messagingTimeout, cancellation: cancellation)
    }

    func finderCreatedWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                              cancellation: OperationCancellation) -> AXFinderCreationRead {
        AXCreatedWindows(session: session).finderCreatedWindows(forPID: pid, elements: elements,
            messagingTimeout: messagingTimeout, cancellation: cancellation)
    }

    func recoverFinderCreatedWindows(forPID pid: pid_t, hints: [AXFinderCreationHint], messagingTimeout: TimeInterval,
                                     cancellation: OperationCancellation,
                                     permitsWindowID: (CGWindowID) -> Bool) -> [AXWindowSnapshot] {
        AXCreatedWindows(session: session).recoverFinderCreatedWindows(forPID: pid, hints: hints,
            messagingTimeout: messagingTimeout, cancellation: cancellation, permitsWindowID: permitsWindowID)
    }

    func focusedWindowRead(forPID pid: pid_t, messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXFocusedWindowObservation {
        AXWindowFocus(session: session).focusedWindowRead(forPID: pid, messagingTimeout: messagingTimeout,
                                                         cancellation: cancellation)
    }

    func systemFocusedWindowRead(messagingTimeout: TimeInterval, cancellation: OperationCancellation) -> AXSystemFocusedWindowObservation {
        AXWindowFocus(session: session).systemFocusedWindowRead(messagingTimeout: messagingTimeout,
                                                               cancellation: cancellation)
    }
}
