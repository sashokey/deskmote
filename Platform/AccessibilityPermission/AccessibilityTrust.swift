import AppKit
import ApplicationServices
import Foundation

struct PermissionService {
    private let trustCheck: () -> Bool
    private let promptRequest: () -> Bool
    private let openSettings: @MainActor (URL) -> Void
    private let readOnlyVolumeCheck: (URL) -> Bool?

    init(
        trustCheck: @escaping () -> Bool = AXIsProcessTrusted,
        promptRequest: @escaping () -> Bool = PermissionService.systemPromptRequest,
        openSettings: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        readOnlyVolumeCheck: @escaping (URL) -> Bool? = PermissionService.systemReadOnlyVolumeCheck
    ) {
        self.trustCheck = trustCheck
        self.promptRequest = promptRequest
        self.openSettings = openSettings
        self.readOnlyVolumeCheck = readOnlyVolumeCheck
    }

    func hasRequiredPermissions() -> Bool {
        trustCheck()
    }

    @MainActor
    func requestAccessibilityPermission() {
        guard !promptRequest(), #available(macOS 27.3, *),
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        openSettings(url)
    }

    func isReadOnlyVolume(_ url: URL) -> Bool? {
        readOnlyVolumeCheck(url)
    }

    private static func systemPromptRequest() -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    static func systemReadOnlyVolumeCheck(_ url: URL) -> Bool? {
        (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly
    }
}
