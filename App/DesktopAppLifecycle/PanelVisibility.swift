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

    func applySpaceFullscreen(_ fullscreen: Bool, source: String) {
        setSpaceVisibility(fullscreen ? .fullscreen : .desktop, source: source)
    }

    func applySpaceUnavailable(source: String) {
        setSpaceVisibility(.unknown, source: source)
    }

    func spaceWillChange() {
        guard !isSuspendedForPermissionLoss else { return }
        if hasPendingPanelShow { hidePanel(source: "space-change") }
        else { taskbarView?.taskbarContent.prepareForHiding() }
    }

    private func setSpaceVisibility(_ next: PanelVisibilityState, source: String) {
        guard !isSuspendedForPermissionLoss else { return }
        if visibilityState != next {
            visibilityState = next
            if next == .fullscreen { lastHideWasForFullscreen = true }
        }
        applyPanelVisibility(source: source)
    }

    func applyPanelVisibility(source: String = "visibility-reconcile") {
        guard !isSuspendedForPermissionLoss else { return }
        guard let panel = dockPanel, canShowPanel(panel) else {
            if panelsAreVisible || hasPendingPanelShow { hidePanel(source: source) }
            return
        }
        guard !spaceStore.isAwaitingPanelLayout, !panelsAreVisible, !hasPendingPanelShow else { return }
        guard taskbarPresenter != nil else {
            orderPreparedPanelFront(panel, source: source)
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
                self.hidePanel(source: source)
                return
            }
            self.orderPreparedPanelFront(panel, source: source)
            guard self.pendingPanelShowToken == token else { return }
            self.setPanelPresentation(visible: true, pending: nil)
        }
    }

    func hidePanel(source: String) {
        setPanelPresentation(visible: false, pending: nil)
        taskbarPresenter?.setPanelVisible(false)
        orderDockSurfaceOut(source: source)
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

    private func orderPreparedPanelFront(_ panel: NSPanel, source: String) {
        let fadeIn = lastHideWasForFullscreen && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastHideWasForFullscreen = false
        if fadeIn { panel.alphaValue = 0 }
        orderDockSurfaceFront(source: source)
        if fadeIn, canShowPanel(panel) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
    }
}

