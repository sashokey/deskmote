import AppKit

@MainActor
final class AppsMenuHover {
    private let commands: AppsMenuCommands
    private let reduceMotion: () -> Bool
    weak var reorder: AppsPinDrag?
    private let surface: AppsMenuCanvas

    init(buttonTransition: TimeInterval, commands: AppsMenuCommands, reduceMotion: @escaping () -> Bool,
         surface: AppsMenuCanvas) {
        self.commands = commands
        self.reduceMotion = reduceMotion
        self.surface = surface
        hoverEffects = [AppsMenuHoverEffect(duration: buttonTransition), AppsMenuHoverEffect(duration: buttonTransition)]
    }

    private let hoverEffects: [AppsMenuHoverEffect]
    weak var host: NSView?

    func prepareForReuse(_ button: AppsMenuButton) {
        guard hoveredButton === button else { return }
        activeHoverEffect?.hide(animated: false)
        activeHoverEffect = nil
        hoveredButton = nil
    }

    func hideTooltip() { runningTooltip?.removeFromSuperview() }

    private var activeHoverEffect: AppsMenuHoverEffect?

    private var runningTooltip: AppsMenuRunningTooltip?

    private weak var hoveredButton: AppsMenuButton?
    private var pointer = AppsPointerPosition()
    private var pointerFrame: NSRect?

    func clearPointer() {
        pointer.clear()
        pointerFrame = nil
        if hoveredButton != nil { refreshHover() }
    }

    func attachHover(to button: AppsMenuButton) {
        button.onPointerChanged = { [weak self] event in
            self?.recordPointer(event)
            self?.refreshHover()
        }
    }

    private func recordPointer(_ event: NSEvent) {
        guard let host, commands.isActive, !host.isHiddenOrHasHiddenAncestor,
              pointer.receive(event, in: host.attachedWindow) else { return }
        pointerFrame = host.convert(host.bounds, to: nil)
    }

    func refreshHoverForWheel(_ event: NSEvent) {
        guard let window = host?.attachedWindow else { return }
        let previousPoint = pointer.location(in: window)
        let previousFrame = pointerFrame
        recordPointer(event)
        if previousPoint != pointer.location(in: window) || previousFrame != pointerFrame { refreshHover() }
    }

    func refreshHover() {
        let target: AppsMenuButton?
        if let host, commands.isActive, reorder?.pinDrag == nil, let window = host.attachedWindow, window.isKeyWindow,
           let point = pointer.location(in: window), pointerFrame == host.convert(host.bounds, to: nil),
           let parent = surface.parentView, !host.isHiddenOrHasHiddenAncestor {
            target = surface.hitTest(parent.convert(point, from: nil)) as? AppsMenuButton
        } else {
            target = nil
        }
        if let target, !target.usesGlassHover, commands.isActive {
            let tooltip = runningTooltip ?? AppsMenuRunningTooltip()
            runningTooltip = tooltip
            tooltip.show(above: target, in: surface)
        } else {
            runningTooltip?.removeFromSuperview()
        }
        guard target !== hoveredButton else { return }
        let animated = host?.attachedWindow != nil && !reduceMotion()
        let previous = activeHoverEffect
        previous?.hide(animated: animated)
        activeHoverEffect = nil
        hoveredButton = target
        if let target, target.usesGlassHover {
            let effect = hoverEffects.first { $0 !== previous && $0.parentView == nil }
                ?? hoverEffects.first { $0 !== previous }
            effect?.show(in: target, animated: animated)
            activeHoverEffect = effect
        }
    }
}

@MainActor
final class AppsPinDrag {
    private let catalogScroll: AppsMenuScrollView
    private let commands: AppsMenuCommands
    private let controls: AppsCatalogContent
    private let hover: AppsMenuHover
    private let pinnedItems: AppsPinnedItems
    private let reduceMotion: () -> Bool
    private let reorderTransition: TimeInterval

    init(catalogScroll: AppsMenuScrollView, commands: AppsMenuCommands, controls: AppsCatalogContent,
         hover: AppsMenuHover, pinnedItems: AppsPinnedItems, reduceMotion: @escaping () -> Bool,
         reorderTransition: TimeInterval) {
        self.catalogScroll = catalogScroll
        self.commands = commands
        self.controls = controls
        self.hover = hover
        self.pinnedItems = pinnedItems
        self.reduceMotion = reduceMotion
        self.reorderTransition = reorderTransition
    }

    private static let pinShiftAnimationKey = "apps-pin-shift"

    private(set) var pinDrag: AppsPinnedItems.Drag?

    func dragPin(_ id: UUID, from start: CGPoint, event: NSEvent, finished: Bool) {
        guard commands.isActive, let source = controls.pinButtons[id], let parent = source.parentView else { return }
        if pinDrag == nil, !finished {
            guard let drag = pinnedItems.beginDrag(id, frames: controls.pinButtons.mapValues(\.frame)) else { return }
            pinDrag = drag
            source.wantsLayer = true
            source.layer?.zPosition = 1
            hover.refreshHover()
        }
        guard let drag = pinDrag, drag.source == id, let originalFrame = drag.frames[id] else { return }
        let point = parent.convert(event.locationInWindow, from: nil)
        let clip = catalogScroll.contentView
        let inViewport = clip.bounds.contains(clip.convert(event.locationInWindow, from: nil))
        let drop = inViewport ? drag.destination(at: point) { controls.pinButtons[$0]?.pinArtwork } : nil
        if finished {
            resetPinDrag()
            pinnedItems.finishDrag(drag, drop: drop)
            hover.refreshHover()
            return
        }
        if drag.drop != drop {
            pinDrag?.drop = drop
            showPinDrop(drop, in: drag)
        }
        let initial = parent.convert(start, from: nil)
        let frame = originalFrame.offsetBy(dx: point.x - initial.x, dy: point.y - initial.y)
        if source.frame != frame { source.frame = frame }
    }

    private func showPinDrop(_ drop: AppsPinnedItems.Drop?, in drag: AppsPinnedItems.Drag) {
        if let target = drag.drop?.groupTarget { controls.pinButtons[target]?.isPinDropTarget = false }
        if let target = drop?.groupTarget { controls.pinButtons[target]?.isPinDropTarget = true }
        let reordered = drag.preview(drop: drop)
        let animate = catalogScroll.attachedWindow != nil && !reduceMotion()
        for (pin, slot) in zip(reordered, drag.order) where pin != drag.source {
            guard let button = controls.pinButtons[pin], let frame = drag.frames[slot], button.frame != frame else { continue }
            if animate { slidePin(button, to: frame) }
            else { button.frame = frame }
        }
    }

    private func slidePin(_ button: AppsMenuButton, to frame: CGRect) {
        button.wantsLayer = true
        guard let layer = button.layer else { button.frame = frame; return }
        let position = layer.presentation()?.position ?? layer.position
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        button.frame = frame
        let slide = CABasicAnimation(keyPath: "position")
        slide.fromValue = NSValue(point: position)
        slide.toValue = NSValue(point: layer.position)
        slide.duration = reorderTransition
        slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(slide, forKey: Self.pinShiftAnimationKey)
        CATransaction.commit()
    }

    func resetPinDrag() {
        guard let drag = pinDrag else { return }
        if let target = drag.drop?.groupTarget { controls.pinButtons[target]?.isPinDropTarget = false }
        for (id, frame) in drag.frames {
            controls.pinButtons[id]?.layer?.removeAnimation(forKey: Self.pinShiftAnimationKey)
            controls.pinButtons[id]?.frame = frame
        }
        controls.pinButtons[drag.source]?.layer?.zPosition = 0
        controls.pinButtons[drag.source]?.cancelDragTracking()
        pinDrag = nil
    }
}

@MainActor
final class AppsCatalogMotion {
    private let browsingDocument: AppsMenuCanvas
    private let hover: AppsMenuHover
    private let reduceMotion: () -> Bool
    private let reorderTransition: TimeInterval
    private let surface: AppsMenuCanvas

    init(browsingDocument: AppsMenuCanvas, hover: AppsMenuHover, reduceMotion: @escaping () -> Bool,
         reorderTransition: TimeInterval, surface: AppsMenuCanvas) {
        self.browsingDocument = browsingDocument
        self.hover = hover
        self.reduceMotion = reduceMotion
        self.reorderTransition = reorderTransition
        self.surface = surface
    }

    func animatePinnedTiles(previous: [UUID: AppsMenuButton], current: [UUID: AppsMenuButton], animateRemoval: Bool) {
        guard surface.attachedWindow != nil, !reduceMotion() else { return }
        for (id, tile) in current where previous[id] == nil && tile.pendingContent == nil {
            tile.wantsLayer = true
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = 0.35
            fade.timingFunction = CAMediaTimingFunction(name: .linear)
            tile.layer?.add(fade, forKey: "apps-pin-fade")
        }
        guard animateRemoval else { return }
        for (id, tile) in previous where current[id] == nil && tile.pendingContent == nil {
            let opacity = tile.layer?.presentation()?.opacity ?? 1
            tile.isEnabled = false
            tile.setAccessibilityHidden(true)
            tile.removeFromSuperview()
            browsingDocument.addSubview(tile)
            tile.wantsLayer = true
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = opacity
            fade.toValue = 0
            fade.duration = 0.13
            fade.fillMode = .forwards
            fade.isRemovedOnCompletion = false
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak tile] in
                Task { @MainActor in tile?.removeFromSuperview() }
            }
            tile.layer?.add(fade, forKey: "apps-pin-fade")
            CATransaction.commit()
        }
    }

    func animateEntry(_ view: NSView) {
        guard surface.attachedWindow != nil, !reduceMotion() else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let duration = reorderTransition
        let timing = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in self?.hover.refreshHover() }
        }
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = layer.superlayer?.isGeometryFlipped == true ? 6 : -6
        move.toValue = 0
        move.duration = duration
        move.timingFunction = timing
        layer.add(move, forKey: AppsMenuCanvas.moveAnimationKey)
        let appear = CABasicAnimation(keyPath: "opacity")
        appear.fromValue = 0.55
        appear.toValue = 1
        appear.duration = duration
        appear.timingFunction = timing
        layer.add(appear, forKey: "apps-catalog-fade")
        CATransaction.commit()
        hover.refreshHover()
    }
}

private final class AppsMenuHoverEffect: NSView {
    private static let animationKey = "apps-hover-opacity"
    private let glass = NSGlassEffectView()
    private var revision = 0
    private var duration: TimeInterval

    init(duration: TimeInterval) {
        self.duration = duration
        super.init(frame: .zero)
        glass.style = .regular
        glass.contentView = NSView()
        glass.autoresizingMask = [.width, .height]
        glass.setAccessibilityElement(false)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.masksToBounds = true
        addSubview(glass)
    }

    required init?(coder: NSCoder) { nil }

    func show(in button: AppsMenuButton, animated: Bool) {
        revision &+= 1
        layer?.removeAnimation(forKey: Self.animationKey)
        removeFromSuperview()
        frame = button.bounds
        layer?.cornerRadius = button.selectionCornerRadius
        glass.cornerRadius = button.selectionCornerRadius
        glass.frame = bounds
        duration = button.hoverTransitionDuration
        button.addSubview(self, positioned: .below, relativeTo: nil)
        if animated { fade(from: 0, to: 1) }
    }

    func hide(animated: Bool) {
        revision &+= 1
        guard animated, parentView != nil, let layer else {
            removeFromSuperview()
            return
        }
        let revision = self.revision
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            Task { @MainActor in
                guard let self, self.revision == revision else { return }
                self.removeFromSuperview()
            }
        }
        fade(from: layer.presentation()?.opacity ?? 1, to: 0)
        CATransaction.commit()
    }

    private func fade(from: Float, to: Float) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = duration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if to == 0 {
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
        }
        layer?.add(animation, forKey: Self.animationKey)
    }
}

private final class AppsMenuRunningTooltip: NSGlassEffectView {
    private let label = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        style = .regular
        cornerRadius = 13
        setAccessibilityElement(false)
        let body = NSView()
        body.autoresizingMask = [.width, .height]
        contentView = body
        label.font = .systemFont(ofSize: 13)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityElement(false)
        body.addSubview(label)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(above button: NSButton, in surface: NSView) {
        if label.stringValue != button.title { label.stringValue = button.title }
        let anchor = button.convert(button.bounds, to: surface)
        let height: CGFloat = 26
        let inset: CGFloat = 8
        let width = min(label.intrinsicContentSize.width + 24, max(0, surface.bounds.width - inset * 2))
        let x = min(max(inset, anchor.midX - width / 2), surface.bounds.width - inset - width)
        frame = CGRect(x: x, y: anchor.minY - height - 8, width: width, height: height)
        contentView?.frame = bounds
        label.frame = bounds.insetBy(dx: min(inset, width / 2), dy: 4)
        if parentView !== surface { surface.addSubview(self) }
    }
}
