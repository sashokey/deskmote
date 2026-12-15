import AppKit
import XCTest

@MainActor
final class NonConstrainingPanelTests: XCTestCase {
    private func makePanel() -> NonConstrainingPanel {
        let panel = NonConstrainingPanel(contentRect: NSRect(x: 300, y: 200, width: 500, height: 60),
                                         styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        return panel
    }

    func testAccessibilityPositionAndSizeAreNotSettable() {
        let panel = makePanel()
        XCTAssertFalse(panel.isAccessibilitySelectorAllowed(#selector(NSPanel.setAccessibilityFrame(_:))))
        XCTAssertTrue(panel.isAccessibilitySelectorAllowed(#selector(panel.accessibilityFrame as () -> NSRect)))
    }

    func testAccessibilityPositionAndSizeWritesLeaveTheFrameAlone() {
        let panel = makePanel()
        let frame = panel.frame
        let accessibleFrame = panel.accessibilityFrame()
        panel.setAccessibilityFrame(NSRect(origin: NSPoint(x: 10, y: 10), size: frame.size))
        XCTAssertEqual(panel.frame, frame)
        panel.setAccessibilityFrame(NSRect(origin: frame.origin, size: NSSize(width: 10, height: 10)))
        XCTAssertEqual(panel.frame, frame)
        XCTAssertEqual(panel.accessibilityFrame(), accessibleFrame)
    }

    func testFrameIsNotConstrainedToTheScreen() {
        let panel = makePanel()
        let offscreen = NSRect(x: -5000, y: -5000, width: 500, height: 60)
        XCTAssertEqual(panel.constrainFrameRect(offscreen, to: NSScreen.main), offscreen)
    }
}
