import AppKit
import QuartzCore

extension PanelCoordinator {
    func resolvedPinnedScreen() -> NSScreen? {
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

    func applySpaceFullscreen(_ fullscreen: Bool) {
        setSpaceVisibility(fullscreen ? .fullscreen : .desktop)
    }

    func applySpaceUnavailable() {
        setSpaceVisibility(.unknown)
    }

    func spaceWillChange() {
        guard !isSuspendedForPermissionLoss else { return }
        if hasPendingPanelShow { hidePanel() }
        else { taskbarView?.taskbarContent.prepareForHiding() }
    }

    private func setSpaceVisibility(_ next: PanelVisibilityState) {
        guard !isSuspendedForPermissionLoss else { return }
        if visibilityState != next {
            visibilityState = next
            if next == .fullscreen { lastHideWasForFullscreen = true }
        }
        applyPanelVisibility()
    }

    func applyPanelVisibility() {
        guard !isSuspendedForPermissionLoss else { return }
        guard let panel = dockPanel, canShowPanel(panel) else {
            if panelsAreVisible || hasPendingPanelShow { hidePanel() }
            return
        }
        guard !spaceStore.isAwaitingPanelLayout, !panelsAreVisible, !hasPendingPanelShow else { return }
        guard taskbarPresenter != nil else {
            orderPreparedPanelFront(panel)
            setPanelPresentation(visible: canShowPanel(panel), pending: nil)
            return
        }
        let token = UUID()
        setPanelPresentation(visible: false, pending: token)
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, self.pendingPanelShowToken == token else { return }
            guard let panel, !self.spaceStore.isAwaitingPanelLayout, self.canShowPanel(panel) else {
                self.setPanelPresentation(visible: false, pending: nil)
                self.taskbarPresenter?.setPanelVisible(false)
                return
            }
            self.taskbarPresenter?.setPanelVisible(true)
            guard self.pendingPanelShowToken == token else { return }
            guard !self.spaceStore.isAwaitingPanelLayout, self.canShowPanel(panel) else {
                self.hidePanel()
                return
            }
            self.orderPreparedPanelFront(panel)
            guard self.pendingPanelShowToken == token else { return }
            self.setPanelPresentation(visible: true, pending: nil)
        }
    }

    func hidePanel() {
        setPanelPresentation(visible: false, pending: nil)
        taskbarPresenter?.setPanelVisible(false)
        orderDockSurfaceOut()
        dockPanel?.alphaValue = 1
    }

    private func setPanelPresentation(visible: Bool, pending: UUID?) {
        guard visible != panelsAreVisible || pending != pendingPanelShowToken else { return }
        panelsAreVisible = visible
        pendingPanelShowToken = pending
        onPanelPresentationChanged?()
    }

    private func canShowPanel(_ panel: NSPanel) -> Bool {
        guard !isSuspendedForPermissionLoss, visibilityState.isVisible, dockPanel === panel else { return false }
        guard let currentScreen else { return false }
        guard let fixedUnitDisplayUUID else { return true }
        return DisplayIdentity.uuidString(for: currentScreen) == fixedUnitDisplayUUID
    }

    private func orderPreparedPanelFront(_ panel: NSPanel) {
        let fadeIn = lastHideWasForFullscreen && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastHideWasForFullscreen = false
        if fadeIn { panel.alphaValue = 0 }
        orderDockSurfaceFront()
        if fadeIn, canShowPanel(panel) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
    }
}

