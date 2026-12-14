import CoreGraphics
import Foundation

struct CoreGraphicsSource {
    struct WindowSnapshot {
        let cgWindowID: UInt32
        let pid: pid_t
        let bundleIdentifier: String?
        let appName: String
        let title: String?
        let bounds: CGRect?
    }

    private var previousWindowsByID: [UInt32: WindowSnapshot] = [:]

    mutating func observations(
        from currentWindows: [WindowSnapshot], at now: Date, inventoryDegradedPIDs: Set<pid_t> = []
    ) -> [SystemObservation] {
        let currentByID = Dictionary(uniqueKeysWithValues: currentWindows.map { ($0.cgWindowID, $0) })

        var events: [SystemObservation] = []

        for window in currentWindows {
            let kind: SystemObservation.ObservationKind
            if let previous = previousWindowsByID[window.cgWindowID], previous.pid == window.pid {
                if previous.title != window.title {
                    kind = .titleChanged
                } else {
                    kind = .unchanged
                }
            } else {
                kind = .appeared
            }

            events.append(
                SystemObservation(
                    timestamp: now,
                    kind: kind,
                    source: .coreGraphics,
                    pid: window.pid,
                    bundleIdentifier: window.bundleIdentifier,
                    cgWindowID: window.cgWindowID,
                    title: window.title,
                    appName: window.appName,
                    bounds: window.bounds
                    ,
                    isMinimized: false,
                    isFocusedWindow: false,
                    isInventoryDegraded: inventoryDegradedPIDs.contains(window.pid)
                )
            )
        }

        for previous in previousWindowsByID.values where currentByID[previous.cgWindowID]?.pid != previous.pid {
            events.append(
                SystemObservation(
                    timestamp: now,
                    kind: .disappeared,
                    source: .coreGraphics,
                    pid: previous.pid,
                    bundleIdentifier: previous.bundleIdentifier,
                    cgWindowID: previous.cgWindowID,
                    title: previous.title,
                    appName: previous.appName,
                    bounds: previous.bounds
                    ,
                    isMinimized: false,
                    isFocusedWindow: false,
                    isInventoryDegraded: inventoryDegradedPIDs.contains(previous.pid)
                )
            )
        }

        previousWindowsByID = currentByID

        return events.sorted { lhs, rhs in
            let lhsID = lhs.cgWindowID ?? 0
            let rhsID = rhs.cgWindowID ?? 0
            if lhsID != rhsID {
                return lhsID < rhsID
            }
            return lhs.kind == .disappeared && rhs.kind != .disappeared
        }
    }
}
