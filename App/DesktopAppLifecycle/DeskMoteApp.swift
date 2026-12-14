import AppKit
import SwiftUI

@main
struct DeskMoteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {}
            CommandGroup(replacing: .appInfo) {
                Button {
                    NSApplication.shared.orderFrontStandardAboutPanel(nil)
                } label: {
                    Text("About DeskMote")
                }
            }
        }
    }
}
