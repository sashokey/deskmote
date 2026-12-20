import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

struct EventWindowObservations: Sendable {
    let reader: any AppTrackerWindowReading

    func read(pid: pid_t, admission: InventoryReadScheduler.Admission, cancellation: OperationCancellation) -> EventAXRead? {
        let request = admission.request
        if admission.strategy != .inventory {
            let windows = reader.createdWindows(forPID: pid, elements: request.intent.createdElements,
                                                messagingTimeout: 0.1, cancellation: cancellation)
            if !windows.isEmpty { return .created(windows) }
        }
        guard !cancellation.isCancelled else { return nil }
        guard admission.strategy != .creationOnly else { return .deferred }
        let inventory = reader.inventoryWindows(forPID: pid, messagingTimeout: 0.1, cancellation: cancellation)
        if admission.strategy == .inventory, !request.intent.createdElements.isEmpty {
            let isFinder = FinderWindowRules.isFinder(bundleIdentifier: request.identity.bundleID)
            return Self.supplementCreationInventory(inventory, pid: pid, elements: request.intent.createdElements,
                                                    isFinder: isFinder, reader: reader, cancellation: cancellation)
        }
        return .inventory(inventory)
    }

    nonisolated private static func supplementCreationInventory(
        _ inventory: AXWindowReadResult,
        pid: pid_t,
        elements: [AXElementKey],
        isFinder: Bool,
        reader: any AppTrackerWindowReading,
        cancellation: OperationCancellation
    ) -> EventAXRead {
        guard !cancellation.isCancelled else { return .inventory(inventory) }
        if case .unread(let error) = inventory, !isFinder, error != .apiDisabled {
            let created = reader.createdWindows(forPID: pid, elements: elements,
                messagingTimeout: 0.1, cancellation: cancellation)
            if !created.isEmpty { return .created(created, inventoryError: error) }
        }
        guard case .success(var windows) = inventory else { return .inventory(inventory) }
        var missingElements: [AXElementKey] = []
        var finderRetries: [AXFinderCreationHint] = []
        for element in elements {
            if let window = windows.first(where: { CFEqual($0.element, element.e) }) {
                if isFinder, let hint = finderCreationHint(for: window, pid: pid) { finderRetries.append(hint) }
            } else {
                missingElements.append(element)
            }
        }
        guard !missingElements.isEmpty else { return .inventory(inventory, finderRetries: finderRetries) }

        let finderCreation = isFinder ? reader.finderCreatedWindows(forPID: pid, elements: missingElements,
            messagingTimeout: 0.1, cancellation: cancellation) : nil
        let created = finderCreation?.windows ?? reader.createdWindows(forPID: pid, elements: missingElements,
            messagingTimeout: 0.1, cancellation: cancellation)
        for window in created {
            guard window.pid == pid, let id = window.cgWindowID, id != 0,
                  !windows.contains(where: { $0.cgWindowID == id || CFEqual($0.element, window.element) }) else { continue }
            windows.append(window)
            if isFinder, let hint = finderCreationHint(for: window, pid: pid) { finderRetries.append(hint) }
        }
        finderRetries.append(contentsOf: finderCreation?.unresolved ?? [])
        return .inventory(.success(windows), finderRetries: finderRetries)
    }

    nonisolated private static func finderCreationHint(for window: AXWindowSnapshot, pid: pid_t) -> AXFinderCreationHint? {
        guard window.pid == pid, window.role == kAXWindowRole else { return nil }
        if window.isWindowIDTemporarilyUnreadable {
            return AXFinderCreationHint(element: AXElementKey(e: window.element), identifier: .temporarilyUnreadable)
        }
        guard case .unread(.cannotComplete) = window.titleRead, let id = window.cgWindowID, id != 0 else { return nil }
        return AXFinderCreationHint(element: AXElementKey(e: window.element), identifier: .observed(id))
    }
}

struct EventSnapshotAcquisition: Sendable {
    let cgSnapshotProvider: @Sendable () -> AppTrackerCGWindowSnapshot
    let probeProvider: @Sendable () -> Set<CGWindowID>?
    let prober: any AbsentSeatProbing

    func capture(_ result: EventAXRead, request: PendingEventRead, ticket: CGSnapshotReuseTicket,
                 cancellation: OperationCancellation) -> (EventAXRead, CGSnapshotAcquisition, [AbsentSeatProbeEvidence])? {
        if result.windows.isEmpty, request.skipsCGWithoutWindows || result.inventory == nil {
            return (result, CGSnapshotAcquisition(snapshot: .failed, probeIDs: nil, fresh: false, ticket: ticket),
                    [AbsentSeatProbeEvidence]())
        }
        let inventory = result.inventory
        var evidence: [AbsentSeatProbeEvidence] = []
        if !request.absenceProbes.isEmpty, inventory?.isSuccess == true {
            for probeRequest in request.absenceProbes {
                guard !cancellation.isCancelled,
                      let observation = prober.probe(probeRequest, messagingTimeout: 0.1,
                                                     cancellation: cancellation) else { return nil }
                evidence.append(observation)
            }
        }
        guard !cancellation.isCancelled else { return nil }
        func captureFreshCG(probe: Set<CGWindowID>?) -> CGSnapshotAcquisition? {
            guard !cancellation.isCancelled else { return nil }
            return CGSnapshotAcquisition(snapshot: cgSnapshotProvider(), probeIDs: probe, fresh: true, ticket: ticket)
        }
        let acquisition: CGSnapshotAcquisition?
        let verdict = request.absenceProbes.isEmpty
            ? CGSnapshotReuseDecision.decideBeforeProbe(ticket.input) : .captureWithoutProbe
        switch verdict {
        case .captureWithoutProbe:
            acquisition = captureFreshCG(probe: nil)
        case .captureAndPrime:
            acquisition = captureFreshCG(probe: probeProvider())
        case .probeThenCompare:
            guard let probe = probeProvider() else {
                acquisition = captureFreshCG(probe: nil)
                break
            }
            switch CGSnapshotReuseDecision.decideAfterProbe(
                probe: probe, cachedProbe: ticket.cachedProbeIDs ?? []
            ) {
            case .reuse:
                if let cached = ticket.cachedSnapshot,
                   !CGSnapshotReuseDecision.cacheHasNonstandardLayer(
                       axWindowIDs: Set(result.windows.compactMap(\.cgWindowID)),
                       cachedBelowNormalLayerIDs: cached.belowNormalLayerWindowIDs
                   ), !CGSnapshotReuseDecision.cachedParentVetoApplies(
                       windowIDs: ticket.seatedWindowIDs.union(result.windows.compactMap(\.cgWindowID)),
                       cachedParentWindowIDs: cached.parentWindowIDs
                   ) {
                    acquisition = CGSnapshotAcquisition(
                        snapshot: cached, probeIDs: probe, fresh: false, ticket: ticket
                    )
                } else {
                    acquisition = captureFreshCG(probe: probe)
                }
            case .captureAndPrime:
                acquisition = captureFreshCG(probe: probe)
            }
        }
        guard let acquisition else { return nil }
        return (result, acquisition, evidence)
    }
}
