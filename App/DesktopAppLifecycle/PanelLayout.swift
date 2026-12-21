import AppKit
import Combine

@MainActor
struct PanelPlacement {
    let unitPlacement: TaskbarUnitPlacement
    let screenProvider: @MainActor () -> [NSScreen]
    let mainScreenProvider: @MainActor () -> NSScreen?
    var fixedUnitDisplayUUID: String? {
        if case .fixed(let uuid) = unitPlacement { return uuid }
        return nil
    }

    func initialScreen() -> NSScreen? {
        let fallback = fixedUnitDisplayUUID == nil ? screenProvider().first ?? mainScreenProvider()
            : mainScreenProvider() ?? screenProvider().first
        return resolvedPinnedScreen() ?? fallback
    }

    func target(on panel: NSPanel) -> NSScreen? {
        let primary = fixedUnitDisplayUUID == nil ? screenProvider().first : nil
        return resolvedPinnedScreen() ?? primary ?? panelCurrentScreen(panel: panel)
    }

    func panelCurrentScreen(panel: NSPanel) -> NSScreen? {
        let visualCenter = CGPoint(x: panel.frame.midX, y: panel.frame.minY + TaskbarMetrics.height / 2)
        let screens = screenProvider()
        return screens.first(where: { $0.frame.contains(visualCenter) })
            ?? screens.first(where: { $0.frame.intersects(panel.frame) })
            ?? mainScreenProvider() ?? screens.first
    }

    private func resolvedPinnedScreen() -> NSScreen? {
        guard let pinnedUUID = fixedUnitDisplayUUID else { return nil }
        let screens = screenProvider()
        let outcome = TaskbarScreenResolution.resolve(
            pinnedUUID: pinnedUUID,
            screenUUIDs: screens.map { DisplayIdentity.uuidString(for: $0) },
            mainIndex: mainScreenProvider().flatMap { screens.firstIndex(of: $0) }
        )
        switch outcome {
        case .matched(let index), .fallback(let index):
            return screens[index]
        case nil:
            return nil
        }
    }
}

extension PanelCoordinator {
    func subscribeSettings() {
        guard !presentation.isSuspendedForPermissionLoss else { return }
        displayTopologySubscription = displayTopologyStore.$table
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.relayout() }
    }

    func relayout() {
        guard let panel = dockPanel else { return }
        guard let screen = placement.target(on: panel) else {
            presentation.hidePanel()
            return
        }
        let frame = TaskbarMetrics.panelFrame(on: screen.frame)
        guard panel.frame != frame else { return }
        taskbarView?.taskbarContent.prepareForHiding()
        panel.setFrame(frame, display: panel.isVisible)
        dockContentHost?.layoutContent()
    }

    func screenParametersChanged(displaySetChanged: Bool) {
        guard !presentation.isSuspendedForPermissionLoss else { return }
        if !displaySetChanged || !panelsAreVisible || taskbarView?.taskbarContent.isLeadingSlotPresented != true {
            taskbarView?.taskbarContent.prepareForHiding()
        }
        relayout()
        presentation.applyPanelVisibility()
    }
}
