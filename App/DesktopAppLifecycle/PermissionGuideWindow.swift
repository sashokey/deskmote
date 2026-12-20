import AppKit
import SwiftUI

@MainActor
final class PermissionGuideWindow {
    private let makeWindow: @MainActor @Sendable (NSRect, NSWindow.StyleMask) -> NSWindow
    private let activate: @MainActor @Sendable () -> Void
    private var permissionWindow: NSWindow?

    init(environment: ApplicationEnvironment) {
        makeWindow = environment.makePermissionWindow
        activate = environment.activateApplication
    }

    private static var localizedDisplayName: String {
        (Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? "DeskMote"
    }

    func show(for coordinator: PermissionRecoveryCoordinator) {
        if let permissionWindow {
            resizePermissionWindowToFit(coordinator)
            permissionWindow.makeKeyAndOrderFront(nil)
            activate()
            return
        }

        let hosting = NSHostingView(rootView: PermissionOnboardingWindowContent(coordinator: coordinator))
        let window = makeWindow(
            NSRect(x: 0, y: 0, width: PermissionOnboardingView.contentWidth, height: 260), [.titled, .miniaturizable]
        )
        window.title = Self.localizedDisplayName
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        permissionWindow = window
        resizePermissionWindowToFit(coordinator)
        window.center()
        window.makeKeyAndOrderFront(nil)
        activate()
    }

    private func resizePermissionWindowToFit(_ coordinator: PermissionRecoveryCoordinator) {
        guard let window = permissionWindow else { return }

        let probe = NSHostingView(rootView: PermissionOnboardingView(coordinator: coordinator))
        probe.setFrameSize(NSSize(width: PermissionOnboardingView.contentWidth, height: 0))
        probe.layoutSubtreeIfNeeded()
        let natural = probe.fittingSize.height

        let available = (window.screen ?? NSScreen.main)?.visibleFrame.height ?? 900
        let height = max(200, min(natural, available - 80))
        let size = NSSize(width: PermissionOnboardingView.contentWidth, height: height)
        guard window.contentView?.frame.size != size else { return }

        let before = window.frame
        window.setContentSize(size)
        let after = window.frame
        window.setFrameOrigin(NSPoint(
            x: before.midX - after.width / 2,
            y: before.midY - after.height / 2
        ))
    }
}

@MainActor
final class SpaceCompatibilityNotice {
    private var spaceCompatibilityAlert: NSAlert?

    func show(code: String, details: String) {
        let alert = spaceCompatibilityAlert ?? NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "DeskMote Couldn’t Read Spaces")
        let macOS = ProcessInfo.processInfo.operatingSystemVersionString
        let build = Bundle.main.object(forInfoDictionaryKey: "DeskMoteSourceRevision") as? String ?? "-"
        let diagnostic = "\(code)\n\(details)\n\(macOS) · \(build)"
        alert.informativeText = diagnostic
        let button = alert.buttons.first ?? alert.addButton(withTitle: String(localized: "OK"))
        let window = alert.window
        window.isReleasedWhenClosed = false
        window.styleMask.insert(.closable)
        window.level = .floating
        button.target = window
        button.action = #selector(NSWindow.performClose(_:))
        spaceCompatibilityAlert = alert
        alert.layout()
        window.center()
        window.orderFrontRegardless()
    }
}
