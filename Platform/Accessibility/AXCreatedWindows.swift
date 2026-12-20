import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import Synchronization

struct AXCreatedWindows: Sendable {
    let session: AXReadSession

    private enum CreatedWindowRead {
        case window(AXWindowSnapshot)
        case transient(AXFinderCreationHint)
        case ineligible
    }

    func createdWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                        cancellation: OperationCancellation) -> [AXWindowSnapshot] {
        readCreatedWindows(forPID: pid, elements: elements, messagingTimeout: messagingTimeout,
                           cancellation: cancellation) { reader, element in
            let result = AXSnapshotReader(session: reader.session).readInventorySnapshots(elements: [element.e], pid: pid, maxAttempts: 1,
                                                       focusedElement: nil, focusReadUptime: nil)
            guard let window = result.windowsOrEmpty.first, window.role == kAXWindowRole,
                  let id = window.cgWindowID, id != 0 else { return .ineligible }
            return .window(window)
        }.windows
    }

    func finderCreatedWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                              cancellation: OperationCancellation) -> AXFinderCreationRead {
        readCreatedWindows(forPID: pid, elements: elements, messagingTimeout: messagingTimeout,
                           cancellation: cancellation) { reader, element in
            reader.readFinderCreation(element, pid: pid)
        }
    }

    func recoverFinderCreatedWindows(forPID pid: pid_t, hints: [AXFinderCreationHint], messagingTimeout: TimeInterval,
                                     cancellation: OperationCancellation,
                                     permitsWindowID: (CGWindowID) -> Bool) -> [AXWindowSnapshot] {
        readCreatedWindows(forPID: pid, elements: hints.map(\.element), messagingTimeout: messagingTimeout,
                           cancellation: cancellation) { reader, element in
            guard let hint = hints.first(where: { $0.element == element }) else { return .ineligible }
            return reader.recoverFinderCreation(hint, pid: pid, permitsWindowID: permitsWindowID)
        }.windows
    }

    private func readCreatedWindows(forPID pid: pid_t, elements: [AXElementKey], messagingTimeout: TimeInterval,
                                    cancellation: OperationCancellation,
                                    read: (Self, AXElementKey) -> CreatedWindowRead) -> AXFinderCreationRead {
        guard messagingTimeout.isFinite, messagingTimeout > 0, !cancellation.isCancelled,
              !elements.isEmpty else { return AXFinderCreationRead() }
        let application = session.accessibility.application(pid)
        let reader = session.limited(to: messagingTimeout * 2, timeout: messagingTimeout, cancellation: cancellation)
        var creation = AXFinderCreationRead()
        for element in elements {
            guard !cancellation.isCancelled, reader.budget?.canContinue == true else { break }
            guard !CFEqual(application, element.e) else { continue }
            let (scoped, tracking) = reader.trackingDenial()
            let result = read(Self(session: scoped), element)
            if tracking.wasDenied { break }
            switch result {
            case .window(let window): creation.windows.append(window)
            case .transient(let hint): creation.unresolved.append(hint)
            case .ineligible: break
            }
        }
        return creation
    }

    private func readFinderCreation(_ element: AXElementKey, pid: pid_t) -> CreatedWindowRead {
        guard session.accessibility.pid(element.e) == pid else { return .ineligible }
        let result = AXSnapshotReader(session: session).readInventorySnapshot(element.e, pid: pid, maxAttempts: 1,
                                           focusedElement: nil, focusReadUptime: nil, batchRecovery: .deferred)
        switch result {
        case .snapshot(let window):
            guard window.role == kAXWindowRole else { return .ineligible }
            if let id = window.cgWindowID, id != 0 {
                return session.budget?.canContinue == false ? .ineligible : .window(window)
            }
            return window.isWindowIDTemporarilyUnreadable
                ? .transient(AXFinderCreationHint(element: element, identifier: .temporarilyUnreadable)) : .ineligible
        case .unread(.cannotComplete, let roleRead):
            if let roleRead, roleRead.error != .cannotComplete {
                guard roleRead.error == .success, session.normalizedString(roleRead.value) == kAXWindowRole as String else {
                    return .ineligible
                }
            }
            return .transient(AXFinderCreationHint(element: element, identifier: .notRead))
        case .unread:
            return .ineligible
        }
    }

    private func recoverFinderCreation(_ hint: AXFinderCreationHint, pid: pid_t,
                                       permitsWindowID: (CGWindowID) -> Bool) -> CreatedWindowRead {
        let element = hint.element.e
        guard session.accessibility.pid(element) == pid else { return .ineligible }
        var expectedID = hint.windowID
        if case .notRead = hint.identifier {
            guard let id = session.cgWindowID(for: element, maxAttempts: 1, messagingTimeout: session.readMessagingTimeout),
                  id != 0, permitsWindowID(id) else { return .ineligible }
            expectedID = id
        }
        guard case .snapshot(let window) = AXSnapshotReader(session: session).readInventorySnapshot(element, pid: pid, maxAttempts: 1,
                focusedElement: nil, focusReadUptime: nil, batchRecovery: .deferred),
              window.role == kAXWindowRole, let id = window.cgWindowID, id != 0, permitsWindowID(id),
              expectedID == nil || expectedID == id, session.budget?.canContinue != false else { return .ineligible }
        return .window(window)
    }

}
