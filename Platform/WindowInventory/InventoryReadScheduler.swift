import CoreGraphics
import Foundation

struct EventReadIntent: Sendable {
    private static let maximumCreatedElements = 8
    var source: InventoryReconcileSource
    var launchProbe = false
    var requestsInventory = true
    var createdElements: [AXElementKey] = []
    var prioritizesCreationRead = false

    var isBackground: Bool {
        source == .frontmostRefresh || source == .absenceProbe || source == .periodicReconcile
    }

    mutating func merge(_ newer: Self) {
        if isBackground || !newer.isBackground { source = newer.source }
        launchProbe = launchProbe || newer.launchProbe
        requestsInventory = requestsInventory || newer.requestsInventory
        prioritizesCreationRead = prioritizesCreationRead || newer.prioritizesCreationRead
        for element in newer.createdElements where createdElements.count < Self.maximumCreatedElements {
            if !createdElements.contains(element) { createdElements.append(element) }
        }
    }

    mutating func clearCreationHints() {
        createdElements.removeAll()
        prioritizesCreationRead = false
    }
}

struct PendingEventRead: Sendable {
    let token: UInt64
    let displayReadStartedAt = ContinuousClock.now
    let mutationGeneration: UInt64
    let identity: ScanAdmissionDecision.ProcessIdentity
    let intent: EventReadIntent
    var launchFocusRevisions: (focus: UInt64, foreground: UInt64)? = nil
    var skipsCGWithoutWindows = false
    var absenceProbes: [AbsentSeatProbeRequest] = []
    var isSuperseded = false
}

struct QueuedPeriodicRead: Sendable {
    let token: UInt64
    let identity: ScanAdmissionDecision.ProcessIdentity
}

@MainActor
final class InventoryReadScheduler {
    struct Context {
        let pid: pid_t
        let mutation: UInt64
        let finderRetryActive: Bool
        let awaitsFirstWindow: Bool
        let launchFocus: (focus: UInt64, foreground: UInt64)?
    }

    struct Admission: Sendable {
        enum Strategy: Sendable {
            case inventory
            case creationThenInventory
            case creationOnly
        }

        let request: PendingEventRead
        let strategy: Strategy
    }

    private struct InventoryTimeout {
        let identity: ScanAdmissionDecision.ProcessIdentity
        let failures: Int
        let nextReadUptime: TimeInterval

        func permitsRead(at now: TimeInterval, isPeriodic: Bool, isWindowEvent: Bool = false) -> Bool {
            if failures <= InventoryReadScheduler.inventoryRetryDelays.count { return now >= nextReadUptime }
            return isPeriodic || (isWindowEvent && now >= nextReadUptime)
        }
    }

    private nonisolated static let inventoryRetryDelays: [TimeInterval] = [0.5, 1, 2]
    private static let eventRetryDelay: TimeInterval = 5

    private let uptimeProvider: () -> TimeInterval
    private var token: UInt64 = 0
    private var pendingEventReads: [pid_t: PendingEventRead] = [:]
    private var queuedPeriodicReads: [pid_t: QueuedPeriodicRead] = [:]
    private var trailingEventReads: [pid_t: EventReadIntent] = [:]
    private var inventoryTimeouts: [pid_t: InventoryTimeout] = [:]

    init(uptimeProvider: @escaping () -> TimeInterval) {
        self.uptimeProvider = uptimeProvider
    }

    func reset() {
        pendingEventReads.removeAll()
        queuedPeriodicReads.removeAll()
        trailingEventReads.removeAll()
        inventoryTimeouts.removeAll()
    }

    func retire(_ pid: pid_t) {
        pendingEventReads[pid] = nil
        queuedPeriodicReads[pid] = nil
        trailingEventReads[pid] = nil
        inventoryTimeouts[pid] = nil
    }

    func nextToken() -> UInt64 {
        token &+= 1
        return token
    }

    func pending(_ pid: pid_t) -> PendingEventRead? { pendingEventReads[pid] }
    func trailing(_ pid: pid_t) -> EventReadIntent? { trailingEventReads[pid] }
    func takeTrailing(_ pid: pid_t) -> EventReadIntent? { trailingEventReads.removeValue(forKey: pid) }
    func hasPeriodicRead(_ pid: pid_t) -> Bool { queuedPeriodicReads[pid] != nil }
    func cancelPeriodicRead(_ pid: pid_t) { queuedPeriodicReads[pid] = nil }

    func readyProcesses(among processes: [pid_t]?, finderRetryActive: (pid_t) -> Bool) -> [pid_t] {
        guard !trailingEventReads.isEmpty else { return [] }
        let now = uptimeProvider()
        return (processes ?? Array(trailingEventReads.keys)).filter { pid in
            guard pendingEventReads[pid] == nil, let intent = trailingEventReads[pid],
                  !finderRetryActive(pid) || !intent.createdElements.isEmpty else { return false }
            return inventoryTimeouts[pid]?.permitsRead(at: now, isPeriodic: true) ?? true
        }
    }

    func admit(_ incoming: EventReadIntent, in context: Context, isPeriodic: Bool,
               currentIdentity: () -> ScanAdmissionDecision.ProcessIdentity?,
               takeProbes: () -> [AbsentSeatProbeRequest]) -> Admission? {
        let pid = context.pid
        let previous = trailingEventReads[pid]
        var intent = previous ?? incoming
        if previous != nil { intent.merge(incoming) }
        if pendingEventReads[pid] != nil || (intent.createdElements.isEmpty && context.finderRetryActive) {
            trailingEventReads[pid] = intent
            return nil
        }

        guard let identity = currentIdentity() else { return nil }
        if !context.awaitsFirstWindow {
            if intent.launchProbe, !intent.requestsInventory, intent.createdElements.isEmpty {
                trailingEventReads.removeValue(forKey: pid)
                return nil
            }
            intent.launchProbe = false
        }
        let canReadInventory = canRetryInventory(identity: identity, isPeriodic: isPeriodic,
            isWindowEvent: !incoming.isBackground && incoming.source != .initialEnumeration)
        let isFinder = FinderWindowRules.isFinder(bundleIdentifier: identity.bundleID)
        let hasCreationHints = !intent.createdElements.isEmpty
        let readsCreationDirectly = hasCreationHints && !isFinder && (intent.prioritizesCreationRead || !canReadInventory)
        guard canReadInventory || readsCreationDirectly else {
            if previous != nil || !intent.isBackground {
                trailingEventReads[pid] = intent
            }
            return nil
        }
        trailingEventReads.removeValue(forKey: pid)
        queuedPeriodicReads.removeValue(forKey: pid)

        let request = PendingEventRead(
            token: nextToken(),
            mutationGeneration: context.mutation,
            identity: identity,
            intent: intent,
            launchFocusRevisions: context.launchFocus,
            skipsCGWithoutWindows: context.awaitsFirstWindow,
            absenceProbes: readsCreationDirectly ? [] : takeProbes()
        )
        pendingEventReads[pid] = request
        let strategy: Admission.Strategy
        if !canReadInventory { strategy = .creationOnly }
        else { strategy = readsCreationDirectly ? .creationThenInventory : .inventory }
        return Admission(request: request, strategy: strategy)
    }

    func queuePeriodic(_ identity: ScanAdmissionDecision.ProcessIdentity) -> QueuedPeriodicRead {
        let request = QueuedPeriodicRead(token: nextToken(), identity: identity)
        queuedPeriodicReads[identity.pid] = request
        return request
    }

    func takePeriodic(_ request: QueuedPeriodicRead) -> Bool {
        guard queuedPeriodicReads[request.identity.pid]?.token == request.token else { return false }
        queuedPeriodicReads[request.identity.pid] = nil
        return true
    }

    func startPeriodic(_ request: QueuedPeriodicRead, mutation: UInt64) -> PendingEventRead {
        let admitted = PendingEventRead(token: request.token, mutationGeneration: mutation, identity: request.identity,
                                        intent: EventReadIntent(source: .periodicReconcile))
        pendingEventReads[request.identity.pid] = admitted
        return admitted
    }

    func finish(pid: pid_t, token: UInt64) -> PendingEventRead? {
        guard pendingEventReads[pid]?.token == token else { return nil }
        return pendingEventReads.removeValue(forKey: pid)
    }

    func supersedeEventRead(pid: pid_t) {
        guard let inFlight = pendingEventReads[pid], !inFlight.isSuperseded else { return }
        pendingEventReads[pid]?.isSuperseded = true
        deferEventRead(pid: pid, mergingOlder: inFlight.intent)
    }

    func deferEventRead(pid: pid_t, mergingOlder intent: EventReadIntent) {
        var combined = intent
        if let trailing = trailingEventReads[pid] { combined.merge(trailing) }
        trailingEventReads[pid] = combined
    }

    func canRetryInventory(identity: ScanAdmissionDecision.ProcessIdentity, isPeriodic: Bool,
                           isWindowEvent: Bool = false) -> Bool {
        guard let timeout = inventoryTimeouts[identity.pid], timeout.identity == identity else { return true }
        return timeout.permitsRead(at: uptimeProvider(), isPeriodic: isPeriodic, isWindowEvent: isWindowEvent)
    }

    func recordInventoryResult(_ result: AXWindowReadResult, identity: ScanAdmissionDecision.ProcessIdentity) {
        switch result {
        case .success:
            inventoryTimeouts.removeValue(forKey: identity.pid)
        case .unread:
            let failures = inventoryTimeouts[identity.pid].flatMap {
                $0.identity == identity ? $0.failures : nil
            } ?? 0
            let delay = Self.inventoryRetryDelays.indices.contains(failures)
                ? Self.inventoryRetryDelays[failures] : Self.eventRetryDelay
            inventoryTimeouts[identity.pid] = InventoryTimeout(
                identity: identity,
                failures: min(failures + 1, Self.inventoryRetryDelays.count + 1),
                nextReadUptime: uptimeProvider() + delay
            )
        }
    }
}
