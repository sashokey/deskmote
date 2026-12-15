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
    private let pitch: CGFloat = 46
    private let store: AppsMenuStore
    private let icons: AppsMenuIcons
    private let observeWorkspace: Bool
    private let reorderTransition: TimeInterval
    private let runningFooterFrameSource: AppsFrameSource
    private var hasSnapshot = false
    private var acceptsMenuActions: Bool { delegate?.acceptsMenuActions == true }
    private let footerRule = AppsMenuBox(radius: 0, fill: .white.withAlphaComponent(0.12))
    private let runningScroll = AppsMenuRunningScrollView(horizontal: true)
    private let runningDocument = AppsMenuCanvas()
    private var runningTiles: [Key: Tile] = [:]
    private var runningExits: [Key: AppsMenuRunningExit] = [:]
    private var runningFooterOrder: [Key] = []
    private var runningFooterMotion: RunningFooterMotion?
    private var runningFooterFrameGeneration: UInt64 = 0
    private var runningFooterDocumentAlignment: CGFloat = 0
    private var stopRunningFooterFrames: (@MainActor () -> Void)?
    var isSettled = false
    private var reconcilingRunningFooter = false
    private var runningApps: [AppsMenuStore.RunningEntry] = []
    private var runningObservation: NSKeyValueObservation?
    private var frontmostObservation: NSKeyValueObservation?
    private var activationObservations: [(application: NSRunningApplication, token: NSKeyValueObservation)] = []

    enum Key: Hashable {
        case fileManager
        case application(String)
    }

    private struct RunningFooterGeometry: Equatable {
        var scrollFrame: CGRect
        var documentFrame: CGRect
        var clipOriginX: CGFloat
        var buttonFrames: [Key: CGRect]

        func constrainedClipX(_ x: CGFloat) -> CGFloat {
            min(max(0, x), max(0, documentFrame.width - scrollFrame.width))
        }
    }

    private struct RunningFooterMotion {
        let source: RunningFooterGeometry
        var target: RunningFooterGeometry
        let startsAt: TimeInterval
        let endsAt: TimeInterval
        let entering: Set<Key>
        var lastFrame: TimeInterval
        var lastClipX: CGFloat
        var clipStartsAt: TimeInterval
        var clipStartX: CGFloat

        init(source: RunningFooterGeometry, target: RunningFooterGeometry, startsAt: TimeInterval,
             endsAt: TimeInterval, entering: Set<Key>) {
            self.source = source
            self.target = target
            self.startsAt = startsAt
            self.endsAt = endsAt
            self.entering = entering
            lastFrame = startsAt
            lastClipX = source.clipOriginX
            clipStartsAt = startsAt
            clipStartX = source.clipOriginX
        }

        mutating func rebaseClip(to x: CGFloat) {
            guard x != lastClipX else { return }
            lastClipX = x
            clipStartX = x
            clipStartsAt = lastFrame
            target.clipOriginX = target.constrainedClipX(x)
        }

        func geometry(at time: TimeInterval) -> RunningFooterGeometry {
            let fraction = Self.easeOut(elapsed: time - startsAt, duration: endsAt - startsAt)
            let clipFraction = Self.easeOut(elapsed: time - clipStartsAt, duration: endsAt - clipStartsAt)
            func interpolate(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * fraction }
            func frame(_ a: CGRect, _ b: CGRect) -> CGRect {
                CGRect(x: interpolate(a.minX, b.minX), y: interpolate(a.minY, b.minY),
                       width: interpolate(a.width, b.width), height: interpolate(a.height, b.height))
            }
            var frames: [Key: CGRect] = [:]
            for (key, destination) in target.buttonFrames {
                frames[key] = frame(source.buttonFrames[key] ?? destination, destination)
            }
            return RunningFooterGeometry(scrollFrame: frame(source.scrollFrame, target.scrollFrame),
                documentFrame: frame(source.documentFrame, target.documentFrame),
                clipOriginX: clipStartX + (target.clipOriginX - clipStartX) * clipFraction,
                buttonFrames: frames)
        }

        private static func easeOut(elapsed: TimeInterval, duration: TimeInterval) -> CGFloat {
            guard duration > 0 else { return 1 }
            let remaining = 1 - min(1, max(0, elapsed / duration))
            return 1 - remaining * remaining * remaining
        }
    }

    struct Content {
        let name: String
        let url: URL?
        let process: NSRunningApplication?
        var fileManager: AppsMenuApplication?
    }

    private struct Tile {
        let button: AppsMenuButton
        let content: Content
        let icon: NSImageView
        let indicator: AppsMenuBox?
    }

    init(store: AppsMenuStore, observeWorkspace: Bool, reorderTransition: TimeInterval,
         frameSource: @escaping AppsFrameSource) {
        self.store = store
        self.icons = AppsMenuIcons(store: store)
        self.observeWorkspace = observeWorkspace
        self.reorderTransition = reorderTransition
        runningFooterFrameSource = frameSource
        super.init(frame: .zero)
        addSubview(footerRule)
        addSubview(runningScroll)
        runningScroll.documentView = runningDocument
        runningScroll.onWheel = { [weak self] event in self?.delegate?.footerScrolled(event) }
        runningScroll.onClipChanged = { [weak self] in self?.runningFooterClipChanged() }
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        stopRunningFooterFrames?()
        stopObserving()
    }

    func captureApplications() {
        hasSnapshot = true
        runningApps = store.runningEntries()
    }

    func showFirstFrame() {
        hasSnapshot = true
        startObserving()
        if runningTiles[.fileManager] == nil { rebuild() }
    }

    func resetScroll() {
        if runningScroll.contentView.bounds.origin != .zero { runningScroll.scrollContent(to: .zero) }
    }

    func resetPresentation(settle: Bool) {
        isSettled = false
        cancelAnimations(settle: settle)
    }

    func cancelAnimations(settle: Bool) {
        stopMotion(settle: settle)
        clearRunningFooterAnimations()
    }

    func content(for key: Key, button: AppsMenuButton) -> Content? {
        guard let tile = runningTiles[key], tile.button === button else { return nil }
        return tile.content
    }

    func startObserving() {
        guard observeWorkspace else {
            refresh()
            return
        }
        runningObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.observeApplicationPolicies() }
        }
        frontmostObservation = NSWorkspace.shared.observe(\.frontmostApplication, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        observeApplicationPolicies()
    }

    func refresh() {
        guard acceptsMenuActions else { return }
        let entries = store.runningEntries()
        guard entries != runningApps else { return }
        runningApps = entries
        rebuild(animateChanges: true)
    }

    private func observeApplicationPolicies() {
        guard runningObservation != nil else { return }
        stopObservingActivationPolicies()
        activationObservations = NSWorkspace.shared.runningApplications.map { app in
            let token = app.observe(\.activationPolicy, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            return (app, token)
        }
        refresh()
    }

    private func stopObservingActivationPolicies() {
        for observer in activationObservations { observer.token.invalidate() }
        activationObservations.removeAll()
    }

    func stopObserving() {
        stopObservingActivationPolicies()
        frontmostObservation?.invalidate()
        frontmostObservation = nil
        runningObservation?.invalidate()
        runningObservation = nil
    }

    func rebuild(animateChanges: Bool = false) {
        guard acceptsMenuActions, let delegate else { return }
        footerRule.frame = CGRect(x: 1, y: 0, width: max(0, bounds.width - 2), height: 1)
        reconcileRunningFooter {
            let current = currentRunningFooterGeometry()
            let oldOrder = runningFooterOrder
            let manager = hasSnapshot ? store.systemFileManager : nil
            let managerProcess = manager.flatMap { manager in
                runningApps.first { $0.bundleIdentifier == manager.id }?.application
            }
            let applications = runningApps.filter { manager == nil || $0.bundleIdentifier != manager?.id }
            let nextOrder = (manager == nil ? [] : [Key.fileManager])
                + applications.map { .application($0.id) }
            let nextKeys = Set(nextOrder)
            let memberChanged = Set(oldOrder) != nextKeys
            let animate = animateChanges && canAnimateRunningFooter
            if !animate { clearRunningFooterAnimations() }
            let inserted = animate ? nextKeys.subtracting(oldOrder) : []
            for key in inserted { runningExits.removeValue(forKey: key)?.removeFromSuperview() }
            for key in oldOrder where !nextKeys.contains(key) {
                guard let tile = runningTiles.removeValue(forKey: key) else { continue }
                if animate, key != .fileManager { animateRunningExit(key, button: tile.button) }
                tile.button.removeFromSuperview()
            }

            let target = runningFooterGeometry(for: nextOrder, preferredClipOriginX: current.clipOriginX)
            let iconSize = AppsCatalogGeometry.tileIconSize
            let dotSize: CGFloat = 3
            let dotGap: CGFloat = 2
            let iconTop = (bounds.height - iconSize - dotGap - dotSize - 3) / 2 - target.scrollFrame.minY
            let iconFrame = CGRect(x: (pitch - iconSize) / 2, y: iconTop, width: iconSize, height: iconSize)
            let dotFrame = CGRect(x: (pitch - dotSize) / 2, y: iconFrame.maxY + dotGap, width: dotSize, height: dotSize)
            if let manager {
                let content = Content(name: manager.name, url: manager.url,
                                      process: managerProcess, fileManager: manager)
                let button = updateRunningTile(.fileManager, content: content, iconFrame: iconFrame,
                                               dotFrame: dotFrame, delegate: delegate)
                if button.parentView == nil { addSubview(button) }
            }
            for app in applications {
                let content = Content(name: app.name, url: app.url, process: app.application)
                _ = updateRunningTile(.application(app.id), content: content, iconFrame: iconFrame,
                                               dotFrame: dotFrame, delegate: delegate)
            }
            runningFooterOrder = nextOrder

            let active = runningFooterMotion
            if animate, active != nil, nextOrder == oldOrder { return }
            var source = current
            source.buttonFrames = target.buttonFrames
            for key in nextOrder {
                if let frame = current.buttonFrames[key] { source.buttonFrames[key] = frame }
            }
            guard animate, source != target, memberChanged || active != nil, reorderTransition > 0 else {
                stopMotion(settle: false)
                setRunningFooterSubviewOrder()
                applyRunningFooterGeometry(target)
                fadeRunningInsertions(inserted, in: target)
                return
            }

            if !memberChanged, let active {
                runningFooterMotion = RunningFooterMotion(source: source, target: target, startsAt: active.lastFrame,
                    endsAt: active.endsAt, entering: active.entering)
                setRunningFooterSubviewOrder(entering: active.entering)
                applyRunningFooterGeometry(source)
                return
            }

            stopMotion(settle: false)
            runningFooterMotion = RunningFooterMotion(source: source, target: target, startsAt: 0,
                endsAt: reorderTransition, entering: inserted)
            setRunningFooterSubviewOrder(entering: inserted)
            applyRunningFooterGeometry(source)
            fadeRunningInsertions(inserted, in: target)
            startRunningFooterMotion()
        }
    }

    private var canAnimateRunningFooter: Bool {
        isSettled && acceptsMenuActions && !isHiddenOrHasHiddenAncestor
            && attachedWindow?.isVisible == true && delegate?.allowsFooterMotion == true
    }

    private func reconcileRunningFooter(_ update: () -> Void) {
        let wasReconciling = reconcilingRunningFooter
        reconcilingRunningFooter = true
        update()
        reconcilingRunningFooter = wasReconciling
        if !wasReconciling { delegate?.footerGeometryChanged() }
    }

    private func currentRunningFooterGeometry() -> RunningFooterGeometry {
        var frames = runningTiles.mapValues { $0.button.frame }
        for key in frames.keys where key != .fileManager {
            frames[key] = frames[key]?.offsetBy(dx: -runningFooterDocumentAlignment, dy: 0)
        }
        return RunningFooterGeometry(scrollFrame: runningScroll.frame, documentFrame: runningDocument.frame,
            clipOriginX: runningScroll.contentView.bounds.origin.x, buttonFrames: frames)
    }

    private func runningFooterGeometry(for keys: [Key], preferredClipOriginX: CGFloat) -> RunningFooterGeometry {
        let available = max(0, bounds.width - AppsCatalogGeometry(width: bounds.width).horizontal(108))
        let scrolling = keys.filter { $0 != .fileManager }
        let fixedWidth = keys.contains(.fileManager) ? min(pitch, available) : 0
        let scrollAvailable = available - fixedWidth
        let total = CGFloat(scrolling.count) * pitch
        let nextIconPreview: CGFloat = 28
        let width = total > scrollAvailable && scrollAvailable >= pitch + nextIconPreview
            ? floor((scrollAvailable - nextIconPreview) / pitch) * pitch + nextIconPreview
            : min(total, scrollAvailable)
        let left = (bounds.width - width - fixedWidth) / 2
        let scrollFrame = CGRect(x: left + fixedWidth, y: 6, width: width, height: 56)
        let documentFrame = CGRect(x: 0, y: 0, width: total, height: 56)
        var frames: [Key: CGRect] = [:]
        for (index, key) in scrolling.enumerated() {
            frames[key] = CGRect(x: CGFloat(index) * pitch, y: 0, width: pitch, height: 50)
        }
        if keys.contains(.fileManager) {
            frames[.fileManager] = CGRect(x: left, y: scrollFrame.minY, width: fixedWidth, height: 50)
        }
        var geometry = RunningFooterGeometry(scrollFrame: scrollFrame, documentFrame: documentFrame,
            clipOriginX: 0, buttonFrames: frames)
        geometry.clipOriginX = geometry.constrainedClipX(preferredClipOriginX)
        return geometry
    }

    private func applyRunningFooterGeometry(_ geometry: RunningFooterGeometry) {
        if runningScroll.frame != geometry.scrollFrame { runningScroll.frame = geometry.scrollFrame }
        if runningDocument.frame != geometry.documentFrame { runningDocument.frame = geometry.documentFrame }
        let scrollable = geometry.documentFrame.width > geometry.scrollFrame.width && geometry.scrollFrame.width > 0
        if runningScroll.hasHorizontalScroller != scrollable { runningScroll.hasHorizontalScroller = scrollable }
        let clip = runningScroll.contentView
        runningScroll.scrollContent(to: CGPoint(x: geometry.clipOriginX, y: clip.bounds.origin.y))
        let expectedOrigin = geometry.scrollFrame.minX - clip.bounds.minX
        runningFooterDocumentAlignment = expectedOrigin - convert(NSPoint.zero, from: runningDocument).x
        for (key, frame) in geometry.buttonFrames {
            guard let button = runningTiles[key]?.button else { continue }
            let aligned = key == .fileManager ? frame : frame.offsetBy(dx: runningFooterDocumentAlignment, dy: 0)
            if button.frame != aligned { button.frame = aligned }
            if key == .fileManager { button.isHidden = frame.width == 0 }
        }
    }

    private func setRunningFooterSubviewOrder(entering: Set<Key> = []) {
        let scrolling = runningFooterOrder.filter { $0 != .fileManager }
        let staged = scrolling.filter { entering.contains($0) } + scrolling.filter { !entering.contains($0) }
        let buttons = staged.compactMap { runningTiles[$0]?.button }
        if !runningDocument.subviews.elementsEqual(buttons, by: { $0 === $1 }) { runningDocument.subviews = buttons }
    }

    private func fadeRunningInsertions(_ keys: Set<Key>, in target: RunningFooterGeometry) {
        let visible = CGRect(x: target.clipOriginX, y: 0, width: target.scrollFrame.width, height: target.scrollFrame.height)
        for key in keys where key != .fileManager {
            guard target.buttonFrames[key]?.intersects(visible) == true, let button = runningTiles[key]?.button else { continue }
            animateRunningOpacity(button, from: 0, to: 1, key: "apps-running-appear")
        }
    }

    private func startRunningFooterMotion() {
        let generation = runningFooterFrameGeneration
        let stop = runningFooterFrameSource(self) { [weak self] time in
            guard let self, self.runningFooterFrameGeneration == generation else { return }
            self.updateRunningFooterMotion(at: time)
        }
        if runningFooterFrameGeneration == generation { stopRunningFooterFrames = stop }
        else { stop() }
    }

    private func updateRunningFooterMotion(at time: TimeInterval) {
        guard var motion = runningFooterMotion, time >= motion.lastFrame else { return }
        guard canAnimateRunningFooter, time < motion.endsAt else {
            stopMotion(settle: acceptsMenuActions)
            if !canAnimateRunningFooter { clearRunningFooterAnimations() }
            return
        }
        reconcileRunningFooter {
            applyRunningFooterGeometry(motion.geometry(at: time))
            motion.lastFrame = time
            motion.lastClipX = runningScroll.contentView.bounds.origin.x
            runningFooterMotion = motion
        }
    }

    func stopMotion(settle: Bool) {
        guard let motion = runningFooterMotion else { return }
        runningFooterMotion = nil
        runningFooterFrameGeneration &+= 1
        let stop = stopRunningFooterFrames
        stopRunningFooterFrames = nil
        stop?()
        guard settle else { return }
        reconcileRunningFooter {
            setRunningFooterSubviewOrder()
            applyRunningFooterGeometry(motion.target)
        }
    }

    private func runningFooterClipChanged() {
        guard !reconcilingRunningFooter else { return }
        runningFooterMotion?.rebaseClip(to: runningScroll.contentView.bounds.origin.x)
        delegate?.footerGeometryChanged()
    }

    private func clearRunningFooterAnimations() {
        for exit in runningExits.values { exit.removeFromSuperview() }
        runningExits.removeAll(keepingCapacity: true)
        for tile in runningTiles.values { tile.button.layer?.removeAnimation(forKey: "apps-running-appear") }
    }

    private func animateRunningExit(_ key: Key, button: AppsMenuButton) {
        let visible = button.convert(runningScroll.documentVisibleRect, from: runningDocument)
        let region = button.bounds.intersection(visible)
        guard !region.isEmpty, let bitmap = button.bitmapImageRepForCachingDisplay(in: region) else { return }
        button.cacheDisplay(in: region, to: bitmap)
        let image = NSImage(size: region.size)
        bitmap.size = region.size
        image.addRepresentation(bitmap)
        let exit = AppsMenuRunningExit(frame: convert(region, from: button))
        exit.image = image
        exit.imageScaling = .scaleAxesIndependently
        exit.setAccessibilityElement(false)
        exit.setAccessibilityHidden(true)
        runningExits.updateValue(exit, forKey: key)?.removeFromSuperview()
        addSubview(exit)
        let opacity = button.layer?.presentation()?.opacity ?? 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak exit] in
            Task { @MainActor in
                guard let self, let exit, self.runningExits[key] === exit else { return }
                self.runningExits[key] = nil
                exit.removeFromSuperview()
            }
        }
        animateRunningOpacity(exit, from: opacity, to: 0, key: "apps-running-exit")
        CATransaction.commit()
    }

    private func animateRunningOpacity(_ view: NSView, from: Float, to: Float, key: String) {
        view.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = from
        fade.toValue = to
        fade.duration = reorderTransition
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.fillMode = .forwards
        fade.isRemovedOnCompletion = to != 0
        view.layer?.add(fade, forKey: key)
    }

    private func updateRunningTile(
        _ key: Key, content: Content, iconFrame: CGRect, dotFrame: CGRect, delegate: any AppsRunningFooterDelegate
    ) -> AppsMenuButton {
        let previous = runningTiles[key]
        let button = previous?.button ?? delegate.makeRunningButton(key, title: content.name)
        if let previous {
            let targetChanged = key == .fileManager
                ? previous.content.fileManager?.url != content.fileManager?.url
                : previous.content.process !== content.process || previous.content.url != content.url
            if targetChanged { button.advanceBinding() }
        }
        if button.title != content.name {
            button.title = content.name
            button.setAccessibilityLabel(content.name)
        }
        let identifier = NSUserInterfaceItemIdentifier(key == .fileManager ? "running-system-file-manager" :
            "running-\(content.process?.processIdentifier ?? 0)")
        if button.identifier != identifier { button.identifier = identifier }
        let icon: NSImageView
        if let previous, previous.content.url == content.url,
           content.url != nil || previous.content.process === content.process {
            icon = previous.icon
            if icon.frame != iconFrame { icon.frame = iconFrame }
        } else {
            previous?.icon.removeFromSuperview()
            if let url = content.url {
                icon = icons.addFileIcon(url, at: iconFrame, to: button)
            } else {
                icon = icons.addIcon(content.process?.icon ?? NSImage(named: NSImage.applicationIconName), at: iconFrame, to: button)
            }
        }
        let indicator: AppsMenuBox?
        if content.process != nil {
            let dot = previous?.indicator ?? AppsMenuBox(radius: dotFrame.width / 2, fill: .labelColor.withAlphaComponent(0.76))
            if dot.frame != dotFrame { dot.frame = dotFrame }
            if dot.parentView == nil { button.addSubview(dot) }
            indicator = dot
        } else {
            previous?.indicator?.removeFromSuperview()
            indicator = nil
        }
        runningTiles[key] = Tile(button: button, content: content, icon: icon, indicator: indicator)
        return button
    }
}

private final class AppsMenuRunningExit: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class AppsMenuRunningScrollView: AppsMenuScrollView {
    private struct FadeGeometry: Equatable {
        let bounds: CGRect
        let clipWidth: CGFloat
        let edgeAlpha: CGFloat
    }

    private let fade = CAGradientLayer()
    private var appliedFade: FadeGeometry?

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        guard clip === contentView else { return }
        let remaining = (documentView?.bounds.width ?? 0) - clip.bounds.maxX
        guard remaining > 0.5, clip.bounds.width > 12 else {
            if clip.layer?.mask === fade { clip.layer?.mask = nil }
            return
        }
        if !clip.wantsLayer { clip.wantsLayer = true }
        guard let layer = clip.layer else { return }
        let geometry = FadeGeometry(bounds: layer.bounds, clipWidth: clip.bounds.width,
                                    edgeAlpha: 1 - 0.8 * min(1, remaining / 12))
        guard appliedFade != geometry || layer.mask !== fade else { return }
        appliedFade = geometry
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = geometry.bounds
        fade.startPoint = CGPoint(x: 0, y: 0.5)
        fade.endPoint = CGPoint(x: 1, y: 0.5)
        fade.locations = [0, NSNumber(value: 1 - 12 / geometry.clipWidth), 1]
        fade.colors = [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 1),
                       CGColor(gray: 0, alpha: geometry.edgeAlpha)]
        if layer.mask !== fade { layer.mask = fade }
        CATransaction.commit()
    }
}
