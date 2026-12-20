import AppKit
import QuartzCore

@MainActor
protocol PanelSurface: AnyObject {
    var dockPanel: NSPanel? { get }
    var taskbarPresenter: TaskbarPresenter? { get }
    func dismissInteractions()
    func orderDockSurfaceFront()
    func orderDockSurfaceOut()
}

@MainActor
final class PanelPresentation {
    weak var surface: (any PanelSurface)?
    private let placement: PanelPlacement
    private let spaceStore: TaskbarSpaceStore
    private(set) var isSuspendedForPermissionLoss = false
    private var lastHideWasForFullscreen = false
    private(set) var visibilityState = PanelVisibilityState.unknown
    private(set) var panelsAreVisible = false
    private var pendingPanelShowToken: UUID?
    var hasPendingPanelShow: Bool { pendingPanelShowToken != nil }
    var onPanelPresentationChanged: (() -> Void)?

    init(placement: PanelPlacement, spaceStore: TaskbarSpaceStore) {
        self.placement = placement
        self.spaceStore = spaceStore
    }

    func suspend() -> Bool {
        guard !isSuspendedForPermissionLoss else { return false }
        isSuspendedForPermissionLoss = true
        visibilityState = .unknown
        return true
    }

    #if DESKMOTE_TEST
    func assumeVisibleForTesting() { panelsAreVisible = true }
    #endif

    func applySpaceFullscreen(_ fullscreen: Bool) {
        setSpaceVisibility(fullscreen ? .fullscreen : .desktop)
    }

    func applySpaceUnavailable() {
        setSpaceVisibility(.unknown)
    }

    func spaceWillChange() {
        guard !isSuspendedForPermissionLoss else { return }
        if hasPendingPanelShow { hidePanel() }
        else { surface?.dismissInteractions() }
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
        guard let panel = surface?.dockPanel, canShowPanel(panel) else {
            if panelsAreVisible || hasPendingPanelShow { hidePanel() }
            return
        }
        guard !spaceStore.isAwaitingPanelLayout, !panelsAreVisible, !hasPendingPanelShow else { return }
        guard surface?.taskbarPresenter != nil else {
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
                self.surface?.taskbarPresenter?.setPanelVisible(false)
                return
            }
            self.surface?.taskbarPresenter?.setPanelVisible(true)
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
        surface?.taskbarPresenter?.setPanelVisible(false)
        surface?.orderDockSurfaceOut()
        surface?.dockPanel?.alphaValue = 1
    }

    private func setPanelPresentation(visible: Bool, pending: UUID?) {
        guard visible != panelsAreVisible || pending != pendingPanelShowToken else { return }
        panelsAreVisible = visible
        pendingPanelShowToken = pending
        onPanelPresentationChanged?()
    }

    private func canShowPanel(_ panel: NSPanel) -> Bool {
        guard !isSuspendedForPermissionLoss, visibilityState.isVisible, surface?.dockPanel === panel else { return false }
        guard let currentScreen = placement.panelCurrentScreen(panel: panel) else { return false }
        guard let fixedUnitDisplayUUID = placement.fixedUnitDisplayUUID else { return true }
        return DisplayIdentity.uuidString(for: currentScreen) == fixedUnitDisplayUUID
    }

    private func orderPreparedPanelFront(_ panel: NSPanel) {
        let fadeIn = lastHideWasForFullscreen && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        lastHideWasForFullscreen = false
        if fadeIn { panel.alphaValue = 0 }
        surface?.orderDockSurfaceFront()
        if fadeIn, canShowPanel(panel) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
        }
    }
}
