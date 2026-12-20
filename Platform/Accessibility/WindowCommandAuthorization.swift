import AppKit
import ApplicationServices
import Foundation

struct WindowCommandAuthorization: Sendable {
    let record: WindowRecord
    let kind: PlatformActionRequest.ActionKind
    let snapshot: DockSnapshot
    let reader: AXReadSession
    let system: any WindowSystemAccess
    let cancellation: OperationCancellation
    let budget: OperationReadBudget?

    func permits(pid: pid_t, windowID: CGWindowID?, element: AXUIElement?) -> Bool {
        let authorizationRecord: WindowRecord
        if pid == record.pid {
            var selected = record
            if let windowID {
                if let expected = record.cgWindowID {
                    if expected != windowID {
                        guard kind == .activateWindow, let element,
                              record.actionTarget?.element == AXElementKey(e: element),
                              !snapshot.windows.values.contains(where: { $0.id != record.id && $0.cgWindowID == windowID })
                        else { return false }
                        selected.cgWindowID = windowID
                    }
                } else if snapshot.windows.values.contains(where: {
                    $0.id != record.id && $0.pid == pid && $0.cgWindowID == windowID
                }) {
                    return false
                }
            }
            authorizationRecord = selected
        } else {
            guard let windowID, let candidate = snapshot.windows.values.first(where: {
                $0.pid == pid && $0.cgWindowID == windowID
            }) else { return false }
            authorizationRecord = candidate
        }
        if windowID == nil, element == nil {
            return WindowCommandIdentity.validateProcess(authorizationRecord, system: system)
        }
        let identityBudget = budget?.limited(to: 0.05)
            ?? OperationReadBudget(maximumDuration: 0.05, cancellation: cancellation)
        return WindowCommandIdentity.validate(authorizationRecord, element: element,
            reader: AXWindowReader(session: reader.withOperationBudget(identityBudget)), system: system,
            requiresCGOwner: pid == record.pid && authorizationRecord.cgWindowID != record.cgWindowID)
    }
}

struct AXActionHandle {
    let pid: Int32
    let title: String?
    let bounds: CGRect?
    let element: AXUIElement
    var cgWindowID: CGWindowID? = nil
}

struct AXCommandAccess: Sendable {
    let reader: AXReadSession
    let cancellation: OperationCancellation
    let budget: OperationReadBudget?
    private let authorization: @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool

    init(reader: AXReadSession, cancellation: OperationCancellation, budget: OperationReadBudget? = nil,
         authorization: @escaping @Sendable (pid_t, CGWindowID?, AXUIElement?) -> Bool) {
        self.reader = budget.map { reader.withOperationBudget($0) } ?? reader
        self.cancellation = cancellation
        self.budget = budget
        self.authorization = authorization
    }

    func withBudget(_ budget: OperationReadBudget) -> Self {
        Self(reader: reader, cancellation: cancellation, budget: budget, authorization: authorization)
    }

    var isCurrent: Bool { !cancellation.isCancelled && !reader.wasDenied }

    func prepare(_ element: AXUIElement) -> Bool {
        let remaining = budget?.remaining ?? 0.1
        guard isCurrent, remaining > 0,
              reader.accessibility.setTimeout(element, Float(min(0.1, remaining))) == .success else { return false }
        return isCurrent && budget?.canContinue != false
    }

    func canAct(pid: pid_t, windowID: CGWindowID? = nil, element: AXUIElement? = nil) -> Bool {
        isCurrent && budget?.canContinue != false
            && authorization(pid, windowID, element)
            && isCurrent && budget?.canContinue != false
    }

    func canAct(on handle: AXActionHandle) -> Bool {
        canAct(pid: handle.pid, windowID: handle.cgWindowID ?? reader.cgWindowID(for: handle.element),
               element: handle.element)
    }

    func setMinimized(_ minimized: Bool, for handle: AXActionHandle) -> AXError? {
        guard canAct(on: handle) else { return nil }
        if budget != nil, !prepare(handle.element) { return nil }
        guard canAct(on: handle) else { return nil }
        let value: CFTypeRef = minimized ? kCFBooleanTrue : kCFBooleanFalse
        return reader.accessibility.set(handle.element, kAXMinimizedAttribute as CFString, value)
    }
}
