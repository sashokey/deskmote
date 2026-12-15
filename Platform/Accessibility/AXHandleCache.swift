import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization

final class AXElementCache: Sendable {
    static let shared = AXElementCache()

    private struct Key: Hashable {
        let pid: pid_t
        let cgWindowID: CGWindowID
    }

    private let elements = Mutex<[Key: AXElementKey]>([:])

    func store(pid: pid_t, cgWindowID: CGWindowID, element: AXUIElement) {
        guard pid > 0, cgWindowID != 0 else { return }
        let key = Key(pid: pid, cgWindowID: cgWindowID)
        let value = AXElementKey(e: element)
        elements.withLock { $0[key] = value }
    }

    func element(pid: pid_t, cgWindowID: CGWindowID) -> AXUIElement? {
        guard pid > 0, cgWindowID != 0 else { return nil }
        let key = Key(pid: pid, cgWindowID: cgWindowID)
        return elements.withLock { $0[key] }?.e
    }

    func remove(pid: pid_t, cgWindowID: CGWindowID, matching expected: AXUIElement? = nil) {
        let key = Key(pid: pid, cgWindowID: cgWindowID)
        let expected = expected.map(AXElementKey.init)
        elements.withLock { entries in
            if let expected, entries[key] != expected { return }
            entries[key] = nil
        }
    }

    func removeAll(pid: pid_t) {
        retain(pid: pid, liveCGWindowIDs: [])
    }

    func retain(pid: pid_t, liveCGWindowIDs: Set<CGWindowID>) {
        elements.withLock { entries in
            entries = entries.filter { $0.key.pid != pid || liveCGWindowIDs.contains($0.key.cgWindowID) }
        }
    }

    #if DESKMOTE_TEST
    var countForTesting: Int { elements.withLock { $0.count } }

    func containsForTesting(pid: pid_t, cgWindowID: CGWindowID) -> Bool {
        element(pid: pid, cgWindowID: cgWindowID) != nil
    }
    #endif
}
