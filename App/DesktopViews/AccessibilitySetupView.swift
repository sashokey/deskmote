import AppKit
import SwiftUI

struct PermissionOnboardingWindowContent: View {
    let coordinator: PermissionRecoveryCoordinator

    var body: some View {
        ScrollView(.vertical) {
            PermissionOnboardingView(coordinator: coordinator)
        }
        .frame(width: PermissionOnboardingView.contentWidth)
    }
}

struct PermissionOnboardingView: View {
    let coordinator: PermissionRecoveryCoordinator

    static let contentWidth: CGFloat = 520

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 28))
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Move DeskMote to Applications")
                        .font(.title3.weight(.semibold))
                    Text("This copy is running from a temporary or read-only location.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Spacer()
                Button("Quit") { coordinator.quit() }
                Button("Open Applications Folder") { coordinator.openApplications() }
            }
        }
        .padding(28)
        .frame(width: Self.contentWidth, alignment: .leading)
    }

    private var message: String {
        String(localized: """
            macOS ties Accessibility permission to one specific copy of an app. This copy is running from a \
            temporary or read-only location, so turning the switch on will not take effect — and the permission \
            record stays behind in System Settings after the disk image is ejected. \
            Drag DeskMote to your Applications folder and open it from there.
            """)
    }
}
