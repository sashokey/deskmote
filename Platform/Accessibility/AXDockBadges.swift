import AppKit
import ApplicationServices

struct AXDockBadges: Sendable {
    let accessibility: any AccessibilityOperations
    private static let attributes = [kAXSubroleAttribute, kAXURLAttribute, "AXStatusLabel"]
    private static let timeout: Float = 0.1

    @concurrent
    static func read() async -> [String: String] {
        guard AXIsProcessTrusted(), !Task.isCancelled,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock")
                .first(where: { !$0.isTerminated }) else { return [:] }
        return AXDockBadges(accessibility: NativeAccessibilityOperations()).labels(for: dock.processIdentifier)
    }

    func labels(for pid: pid_t) -> [String: String] {
        let dock = accessibility.application(pid)
        guard let list = children(of: dock).first(where: isList) else { return [:] }
        var labels: [String: String] = [:]
        let deadline = ContinuousClock.now + .milliseconds(300)
        for item in children(of: list) {
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            guard accessibility.setTimeout(item, Self.timeout) == .success else { continue }
            let (status, values) = accessibility.copyAttributes(item, Self.attributes)
            guard status == .success, let values, values.count == Self.attributes.count,
                  values[0] as? String == kAXApplicationDockItemSubrole,
                  let url = values[1] as? URL, url.isFileURL,
                  let label = values[2] as? String else { continue }
            let text = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { labels[url.standardizedFileURL.path] = text }
        }
        return labels
    }

    private func children(of element: AXUIElement) -> [AXUIElement] {
        guard accessibility.setTimeout(element, Self.timeout) == .success else { return [] }
        let (status, value) = accessibility.copy(element, kAXChildrenAttribute as CFString)
        guard status == .success else { return [] }
        return AXElementDecoder.validatedElements(value) ?? []
    }

    private func isList(_ element: AXUIElement) -> Bool {
        guard accessibility.setTimeout(element, Self.timeout) == .success else { return false }
        let (status, value) = accessibility.copy(element, kAXRoleAttribute as CFString)
        return status == .success && value as? String == kAXListRole
    }
}
