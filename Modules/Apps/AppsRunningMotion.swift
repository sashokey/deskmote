import AppKit

@MainActor
final class AppsRunningMotion {
    typealias Key = AppsRunningFooter.Key
    let transitions: AppsRunningTransitions
    private let viewport: AppsRunningViewport
    private let reorderTransition: TimeInterval
    private let runningFooterFrameSource: AppsFrameSource
    var canAnimate: () -> Bool = { false }
    var acceptsChanges: () -> Bool = { false }
    private var runningFooterMotion: RunningFooterMotion?
    private var runningFooterFrameGeneration: UInt64 = 0
    private var stopRunningFooterFrames: (@MainActor () -> Void)?

    init(viewport: AppsRunningViewport, duration: TimeInterval, frames: @escaping AppsFrameSource) {
        self.viewport = viewport
        reorderTransition = duration
        runningFooterFrameSource = frames
        transitions = AppsRunningTransitions(viewport: viewport, duration: duration)
    }

    private struct RunningFooterMotion {
        let source: AppsRunningFooterGeometry
        var target: AppsRunningFooterGeometry
        let startsAt: TimeInterval
        let endsAt: TimeInterval
        let entering: Set<Key>
        var lastFrame: TimeInterval
        var lastClipX: CGFloat
        var clipStartsAt: TimeInterval
        var clipStartX: CGFloat

        init(source: AppsRunningFooterGeometry, target: AppsRunningFooterGeometry, startsAt: TimeInterval,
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

        func geometry(at time: TimeInterval) -> AppsRunningFooterGeometry {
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
            return AppsRunningFooterGeometry(scrollFrame: frame(source.scrollFrame, target.scrollFrame),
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

    func update(from current: AppsRunningFooterGeometry, change: AppsRunningTiles.Change, animate: Bool) {
        let target = change.target
        let inserted = change.inserted
        let active = runningFooterMotion
        if animate, active != nil, !change.orderChanged { return }
        var source = current
        source.buttonFrames = target.buttonFrames
        for key in target.buttonFrames.keys {
            if let frame = current.buttonFrames[key] { source.buttonFrames[key] = frame }
        }
        guard animate, source != target, change.hasNewMembers || active != nil, reorderTransition > 0 else {
            stopMotion(settle: false)
            viewport.setRunningFooterSubviewOrder()
            viewport.apply(target)
            transitions.fadeRunningInsertions(inserted, in: target)
            return
        }

        if !change.hasNewMembers, let active {
            runningFooterMotion = RunningFooterMotion(source: source, target: target, startsAt: active.lastFrame,
                endsAt: active.endsAt, entering: active.entering)
            viewport.setRunningFooterSubviewOrder(entering: active.entering)
            viewport.apply(source)
            return
        }

        stopMotion(settle: false)
        runningFooterMotion = RunningFooterMotion(source: source, target: target, startsAt: 0,
            endsAt: reorderTransition, entering: inserted)
        viewport.setRunningFooterSubviewOrder(entering: inserted)
        viewport.apply(source)
        transitions.fadeRunningInsertions(inserted, in: target)
        startRunningFooterMotion()
    }

    private func startRunningFooterMotion() {
        let generation = runningFooterFrameGeneration
        guard let host = viewport.host else { return }
        let stop = runningFooterFrameSource(host) { [weak self] time in
            guard let self, self.runningFooterFrameGeneration == generation else { return }
            self.updateRunningFooterMotion(at: time)
        }
        if runningFooterFrameGeneration == generation { stopRunningFooterFrames = stop }
        else { stop() }
    }

    private func updateRunningFooterMotion(at time: TimeInterval) {
        guard var motion = runningFooterMotion, time >= motion.lastFrame else { return }
        guard canAnimate(), time < motion.endsAt else {
            stopMotion(settle: acceptsChanges())
            if !canAnimate() { transitions.clear() }
            return
        }
        viewport.reconcileRunningFooter {
            viewport.apply(motion.geometry(at: time))
            motion.lastFrame = time
            motion.lastClipX = viewport.runningScroll.contentView.bounds.origin.x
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
        viewport.reconcileRunningFooter {
            viewport.setRunningFooterSubviewOrder()
            viewport.apply(motion.target)
        }
    }

    func runningFooterClipChanged() {
        guard !viewport.reconcilingRunningFooter else { return }
        runningFooterMotion?.rebaseClip(to: viewport.runningScroll.contentView.bounds.origin.x)
        viewport.geometryChanged()
    }

    func stopFrames() { stopRunningFooterFrames?() }
}

@MainActor
final class AppsRunningTransitions {
    typealias Key = AppsRunningFooter.Key
    private let viewport: AppsRunningViewport
    private let reorderTransition: TimeInterval
    private var runningExits: [Key: AppsMenuRunningExit] = [:]

    init(viewport: AppsRunningViewport, duration: TimeInterval) {
        self.viewport = viewport
        reorderTransition = duration
    }

    func cancelExit(for key: Key) { runningExits.removeValue(forKey: key)?.removeFromSuperview() }

    func fadeRunningInsertions(_ keys: Set<Key>, in target: AppsRunningFooterGeometry) {
        let visible = CGRect(x: target.clipOriginX, y: 0, width: target.scrollFrame.width, height: target.scrollFrame.height)
        for key in keys where key != .fileManager {
            guard target.buttonFrames[key]?.intersects(visible) == true, let button = viewport.tiles.button(for: key) else { continue }
            animateRunningOpacity(button, from: 0, to: 1, key: "apps-running-appear")
        }
    }

    func clear() {
        for exit in runningExits.values { exit.removeFromSuperview() }
        runningExits.removeAll(keepingCapacity: true)
        viewport.tiles.removeInsertionAnimations()
    }

    func animateRunningExit(_ key: Key, button: AppsMenuButton) {
        guard let host = viewport.host else { return }
        let visible = button.convert(viewport.runningScroll.documentVisibleRect, from: viewport.runningDocument)
        let region = button.bounds.intersection(visible)
        guard !region.isEmpty, let bitmap = button.bitmapImageRepForCachingDisplay(in: region) else { return }
        button.cacheDisplay(in: region, to: bitmap)
        let image = NSImage(size: region.size)
        bitmap.size = region.size
        image.addRepresentation(bitmap)
        let exit = AppsMenuRunningExit(frame: host.convert(region, from: button))
        exit.image = image
        exit.imageScaling = .scaleAxesIndependently
        exit.setAccessibilityElement(false)
        exit.setAccessibilityHidden(true)
        runningExits.updateValue(exit, forKey: key)?.removeFromSuperview()
        host.addSubview(exit)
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
}

private final class AppsMenuRunningExit: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
