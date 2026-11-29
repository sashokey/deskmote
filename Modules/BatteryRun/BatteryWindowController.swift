import AppKit
import Combine

@MainActor
final class BatteryWindowController: NSWindowController, NSToolbarDelegate, NSWindowDelegate {
    let dashboard: AppKitDashboard
    private let monitor: BatteryRuntimeMonitor
    private var observation: AnyCancellable?
    private let refreshIdentifier = NSToolbarItem.Identifier("RefreshBattery")
    private static let usableSize = NSSize(width: 520, height: 756)

    init(monitor: BatteryRuntimeMonitor) {
        self.monitor = monitor
        let contentRect = NSRect(origin: .zero, size: Self.usableSize)
        dashboard = AppKitDashboard(frame: contentRect)
        let window = NSWindow(contentRect: contentRect, styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        super.init(window: window)
        window.title = "Show Battery Runtime Estimates"
        window.delegate = self
        window.contentView = dashboard
        window.isReleasedWhenClosed = false
        window.toolbarStyle = .unifiedCompact
        window.standardWindowButton(.zoomButton)?.isEnabled = false

        let toolbar = NSToolbar(identifier: "BatteryToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        window.toolbar = toolbar
        window.layoutIfNeeded()
        let layout = window.contentLayoutRect
        window.setContentSize(NSSize(width: dashboard.bounds.width + Self.usableSize.width - layout.width,
                                     height: dashboard.bounds.height + Self.usableSize.height - layout.height))
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            window.setFrameTopLeftPoint(Self.topLeftPlacement(frameSize: window.frame.size, visibleFrame: visible))
        } else {
            window.center()
        }
        observation = monitor.$snapshot.sink { [weak self] snapshot in
            self?.dashboard.update(model: DashboardModel(snapshot: snapshot))
        }
    }

    required init?(coder: NSCoder) { nil }

    func didPresent() {
        ensureTitleBarIsReachable()
        if monitor.isOpen { monitor.refresh() }
        else { monitor.start() }
    }

    func windowWillClose(_ notification: Notification) {
        monitor.stop()
    }

    static func topLeftPlacement(frameSize: NSSize, visibleFrame: NSRect) -> NSPoint {
        NSPoint(x: frameSize.width <= visibleFrame.width ? visibleFrame.midX - frameSize.width / 2 : visibleFrame.minX,
                y: frameSize.height <= visibleFrame.height ? visibleFrame.midY + frameSize.height / 2 : visibleFrame.maxY)
    }

    private func ensureTitleBarIsReachable() {
        guard let window else { return }
        let frame = window.frame
        let titleHeight = max(1, frame.height - window.contentLayoutRect.height)
        let titleBar = NSRect(x: frame.minX, y: frame.maxY - titleHeight, width: frame.width, height: titleHeight)
        guard !NSScreen.screens.contains(where: { $0.visibleFrame.intersects(titleBar) }),
              let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        window.setFrameTopLeftPoint(Self.topLeftPlacement(frameSize: frame.size, visibleFrame: visible))
    }

    @objc func refreshBatteryData(_ sender: Any?) { monitor.refresh() }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, refreshIdentifier]
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.flexibleSpace, refreshIdentifier]
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard identifier == refreshIdentifier else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = "Refresh Battery Data"
        item.toolTip = "Refresh battery data"
        item.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh Battery Data")
        item.target = self
        item.action = #selector(refreshBatteryData(_:))
        return item
    }
}
