import AppKit

@MainActor
final class AppsRunningViewport {
    typealias Key = AppsRunningFooter.Key
    weak var host: NSView?
    let tiles: AppsRunningTiles
    let runningScroll: AppsMenuScrollView = AppsMenuRunningScrollView(horizontal: true)
    let runningDocument = AppsMenuCanvas()
    var geometryChanged: () -> Void = {}
    private var runningFooterDocumentAlignment: CGFloat = 0
    private(set) var reconcilingRunningFooter = false

    init(tiles: AppsRunningTiles) { self.tiles = tiles }

    func resetScroll() {
        if runningScroll.contentView.bounds.origin != .zero { runningScroll.scrollContent(to: .zero) }
    }

    func reconcileRunningFooter(_ update: () -> Void) {
        let wasReconciling = reconcilingRunningFooter
        reconcilingRunningFooter = true
        update()
        reconcilingRunningFooter = wasReconciling
        if !wasReconciling { geometryChanged() }
    }

    func currentGeometry() -> AppsRunningFooterGeometry {
        var frames = tiles.frames
        for key in frames.keys where key != .fileManager {
            frames[key] = frames[key]?.offsetBy(dx: -runningFooterDocumentAlignment, dy: 0)
        }
        return AppsRunningFooterGeometry(scrollFrame: runningScroll.frame, documentFrame: runningDocument.frame,
            clipOriginX: runningScroll.contentView.bounds.origin.x, buttonFrames: frames)
    }

    func apply(_ geometry: AppsRunningFooterGeometry) {
        guard let host else { return }
        if runningScroll.frame != geometry.scrollFrame { runningScroll.frame = geometry.scrollFrame }
        if runningDocument.frame != geometry.documentFrame { runningDocument.frame = geometry.documentFrame }
        let scrollable = geometry.documentFrame.width > geometry.scrollFrame.width && geometry.scrollFrame.width > 0
        if runningScroll.hasHorizontalScroller != scrollable { runningScroll.hasHorizontalScroller = scrollable }
        let clip = runningScroll.contentView
        runningScroll.scrollContent(to: CGPoint(x: geometry.clipOriginX, y: clip.bounds.origin.y))
        let expectedOrigin = geometry.scrollFrame.minX - clip.bounds.minX
        runningFooterDocumentAlignment = expectedOrigin - host.convert(NSPoint.zero, from: runningDocument).x
        for (key, frame) in geometry.buttonFrames {
            guard let button = tiles.button(for: key) else { continue }
            let aligned = key == .fileManager ? frame : frame.offsetBy(dx: runningFooterDocumentAlignment, dy: 0)
            if button.frame != aligned { button.frame = aligned }
            if key == .fileManager { button.isHidden = frame.width == 0 }
        }
    }

    func setRunningFooterSubviewOrder(entering: Set<Key> = []) {
        let buttons = tiles.orderedButtons(entering: entering)
        if !runningDocument.subviews.elementsEqual(buttons, by: { $0 === $1 }) { runningDocument.subviews = buttons }
    }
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
