import AppKit

@MainActor
protocol AppsRunningFooterDelegate: AnyObject {
    var acceptsMenuActions: Bool { get }
    var allowsFooterMotion: Bool { get }
    func makeRunningButton(_ key: AppsRunningFooter.Key, title: String) -> AppsMenuButton
    func footerGeometryChanged()
    func footerScrolled(_ event: NSEvent)
}

@MainActor
final class AppsRunningFooter: AppsMenuCanvas {
    weak var delegate: (any AppsRunningFooterDelegate)?
    private let store: AppsMenuStore
    private var hasSnapshot = false
    private var acceptsMenuActions: Bool { delegate?.acceptsMenuActions == true }
    private let footerRule = AppsMenuBox(radius: 0, fill: .white.withAlphaComponent(0.12))
    var isSettled = false
    private let observation: AppsRunningObservation
    private var isObserving = false
    private var badgeTask: Task<Void, Never>?
    private let viewport: AppsRunningViewport
    private let motion: AppsRunningMotion

    enum Key: Hashable {
        case fileManager
        case application(String)
    }

    struct Content {
        let name: String
        let url: URL?
        let process: NSRunningApplication?
        var fileManager: AppsMenuApplication?
        var processRevision: UInt64 = 0
    }

    init(store: AppsMenuStore, observeWorkspace: Bool, reorderTransition: TimeInterval,
         frameSource: @escaping AppsFrameSource) {
        self.store = store
        observation = AppsRunningObservation(applications: store.running, observeWorkspace: observeWorkspace)
        let tiles = AppsRunningTiles(icons: AppsMenuIcons(queue: store.icons))
        viewport = AppsRunningViewport(tiles: tiles)
        motion = AppsRunningMotion(viewport: viewport, duration: reorderTransition, frames: frameSource)
        super.init(frame: .zero)
        addSubview(footerRule)
        addSubview(viewport.runningScroll)
        viewport.host = self
        viewport.runningScroll.documentView = viewport.runningDocument
        viewport.runningScroll.onWheel = { [weak self] event in self?.delegate?.footerScrolled(event) }
        viewport.runningScroll.onClipChanged = { [weak motion] in motion?.runningFooterClipChanged() }
        viewport.geometryChanged = { [weak self] in self?.delegate?.footerGeometryChanged() }
        motion.canAnimate = { [weak self] in self?.canAnimateRunningFooter == true }
        motion.acceptsChanges = { [weak self] in self?.acceptsMenuActions == true }
        observation.acceptsChanges = motion.acceptsChanges
        observation.onChange = { [weak self] in self?.rebuild(animateChanges: true) }
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        badgeTask?.cancel()
        motion.stopFrames()
        observation.stopObserving()
    }

    func captureApplications() {
        hasSnapshot = true
        observation.capture()
    }

    func showFirstFrame() {
        hasSnapshot = true
        startObserving()
        if !viewport.tiles.hasManager { rebuild() }
    }

    func resetScroll() { viewport.resetScroll() }

    func resetPresentation(settle: Bool) {
        isSettled = false
        cancelAnimations(settle: settle)
    }

    func cancelAnimations(settle: Bool) {
        stopMotion(settle: settle)
        motion.transitions.clear()
    }

    func content(for key: Key, button: AppsMenuButton) -> Content? {
        viewport.tiles.content(for: key, button: button)
    }

    func startObserving() {
        isObserving = true
        observation.startObserving()
        startBadgeUpdates()
    }

    func stopObserving() {
        isObserving = false
        observation.stopObserving()
        stopBadgeUpdates()
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopBadgeUpdates()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        startBadgeUpdates()
    }

    private func startBadgeUpdates() {
        guard isObserving, badgeTask == nil, acceptsMenuActions, !isHiddenOrHasHiddenAncestor,
              let read = store.readDockBadges else { return }
        badgeTask = Task { [weak self] in
            while !Task.isCancelled {
                let labels = await read()
                guard !Task.isCancelled, self?.acceptsMenuActions == true else { return }
                self?.viewport.tiles.updateBadges(labels)
                do {
                    try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(100))
                } catch { return }
            }
        }
    }

    private func stopBadgeUpdates() {
        badgeTask?.cancel()
        badgeTask = nil
        viewport.tiles.updateBadges([:])
    }

    func refresh() { observation.refresh() }
    func stopMotion(settle: Bool) { motion.stopMotion(settle: settle) }

    func rebuild(animateChanges: Bool = false) {
        guard acceptsMenuActions, let delegate else { return }
        footerRule.frame = CGRect(x: 1, y: 0, width: max(0, bounds.width - 2), height: 1)
        viewport.reconcileRunningFooter {
            let current = viewport.currentGeometry()
            let manager = hasSnapshot ? store.systemFileManager : nil
            let animate = animateChanges && canAnimateRunningFooter
            let change = viewport.tiles.reconcile(observation.runningApps, manager: manager, in: self,
                                                   delegate: delegate, current: current, animate: animate,
                                                   transitions: motion.transitions)
            motion.update(from: current, change: change, animate: animate)
        }
    }

    private var canAnimateRunningFooter: Bool {
        isSettled && acceptsMenuActions && !isHiddenOrHasHiddenAncestor
            && attachedWindow?.isVisible == true && delegate?.allowsFooterMotion == true
    }
}
