import AppKit
import Combine
import SwiftUI
import XCTest

@MainActor
final class ManualPanelHostTests: XCTestCase {
    private struct SizedProbeView: View {
        let size: CGSize

        var body: some View {
            Color.clear.frame(width: size.width, height: size.height)
        }
    }

    private final class FittingProbeView: NSView {
        var desiredSize = NSSize(width: 240, height: 80)

        override var fittingSize: NSSize { desiredSize }
        override var intrinsicContentSize: NSSize { desiredSize }
    }

    @MainActor
    override func setUp() async throws {
        _ = NSApplication.shared
    }

    func testHierarchyReadsReflectAttachmentAndRemoval() {
        let view = NSView()
        let panel = NSPanel(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        panel.contentView?.addSubview(view)
        XCTAssertTrue(view.attachedWindow === panel)
        XCTAssertTrue(view.parentView === panel.contentView)
        view.removeFromSuperview()
        XCTAssertNil(view.attachedWindow)
        XCTAssertNil(view.parentView)
    }

    func testHostedViewIsIsolatedFromPanelContentView() {
        let panel = makePanel()
        let content = NSView()

        let host = ManualPanelHost(contentView: content, in: panel)

        XCTAssertTrue(host.contentView === content)
        XCTAssertFalse(panel.contentView === content)
        XCTAssertEqual(panel.contentView?.subviews.count, 1)
        XCTAssertTrue(panel.contentView?.subviews.first === content)
    }

    func testHostedViewTracksPanelContentBounds() {
        let panel = makePanel(size: NSSize(width: 320, height: 100))
        let content = NSView()
        _ = ManualPanelHost(contentView: content, in: panel)

        XCTAssertEqual(content.frame, panel.contentView?.bounds)

        panel.setContentSize(NSSize(width: 640, height: 180))

        XCTAssertEqual(content.frame, panel.contentView?.bounds)
        XCTAssertEqual(content.frame.size, NSSize(width: 640, height: 180))
    }

    func testHostedDesiredSizeChangeDoesNotResizePanel() {
        let panel = makePanel(size: NSSize(width: 500, height: 120))
        let content = FittingProbeView()
        _ = ManualPanelHost(contentView: content, in: panel)
        let originalFrame = panel.frame

        content.desiredSize = NSSize(width: 900, height: 400)
        content.invalidateIntrinsicContentSize()
        content.needsLayout = true
        panel.layoutIfNeeded()

        XCTAssertEqual(panel.frame, originalFrame)
    }

    func testHostingViewSizeChangeDoesNotResizeDetachedPanel() {
        let panel = makePanel(size: NSSize(width: 500, height: 120))
        let content = NSHostingView(rootView: SizedProbeView(size: CGSize(width: 240, height: 80)))
        _ = ManualPanelHost(contentView: content, in: panel)
        panel.layoutIfNeeded()
        let originalFrame = panel.frame
        XCTAssertEqual(content.fittingSize, CGSize(width: 240, height: 80))

        content.rootView = SizedProbeView(size: CGSize(width: 900, height: 400))
        content.invalidateIntrinsicContentSize()
        content.needsLayout = true
        panel.layoutIfNeeded()

        XCTAssertEqual(panel.frame, originalFrame)
        XCTAssertEqual(content.fittingSize, CGSize(width: 900, height: 400))
        XCTAssertFalse(panel.isVisible)
    }

    func testZeroSizedPanelStillMeasuresHostingContent() {
        let panel = makePanel(size: .zero)
        let content = NSHostingView(rootView: SizedProbeView(size: CGSize(width: 380, height: 36)))
        _ = ManualPanelHost(contentView: content, in: panel)

        panel.layoutIfNeeded()

        XCTAssertEqual(content.fittingSize, NSSize(width: 380, height: 36))
        XCTAssertEqual(panel.frame.size, .zero)
    }

    func testReplacingPanelContentDetachesHostedViewFromWindow() {
        let panel = makePanel()
        let content = NSView()
        let host = ManualPanelHost(contentView: content, in: panel)
        XCTAssertTrue(content.attachedWindow === panel)

        panel.contentView = NSView()

        XCTAssertNil(content.attachedWindow)
        XCTAssertFalse(panel.contentView === content)
        XCTAssertTrue(host.contentView === content)
    }

    private func makePanel(size: NSSize = NSSize(width: 400, height: 100)) -> NonConstrainingPanel {
        NonConstrainingPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
    }
}
