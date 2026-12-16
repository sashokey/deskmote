import AppKit
import XCTest

@MainActor
final class TaskbarDrawingTests: XCTestCase {
    private func button(dark: Bool) -> TaskbarButtonView {
        _ = NSApplication.shared
        let button = TaskbarButtonView(frame: CGRect(x: 0, y: 0, width: 140, height: 28))
        button.reduceMotion = { true }
        button.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        return button
    }

    private func render(_ view: NSView, scale: CGFloat) throws -> NSBitmapImageRep {
        view.layoutSubtreeIfNeeded()
        let cache = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            view.cacheDisplay(in: view.bounds, to: cache)
            view.displayIfNeeded()
        }
        let image = try XCTUnwrap(unsafe NSBitmapImageRep(bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width * scale), pixelsHigh: Int(view.bounds.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: image)).cgContext
        context.setFillColor(NSColor(white: 0.5, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: image.pixelsWide, height: image.pixelsHigh))
        context.translateBy(x: 0, y: CGFloat(image.pixelsHigh))
        context.scaleBy(x: scale, y: -scale)
        try XCTUnwrap(view.layer).render(in: context)
        return image
    }

    private func difference(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, x: Int, y: Int) throws -> CGFloat {
        let lhs = try XCTUnwrap(a.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        let rhs = try XCTUnwrap(b.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
        return max(abs(lhs.redComponent - rhs.redComponent), abs(lhs.greenComponent - rhs.greenComponent),
                   abs(lhs.blueComponent - rhs.blueComponent))
    }

    private func changedPixels(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep,
                               region: CGRect, scale: CGFloat) throws -> [CGPoint] {
        var points: [CGPoint] = []
        for y in Int(region.minY * scale)..<Int(region.maxY * scale) {
            for x in Int(region.minX * scale)..<Int(region.maxX * scale) {
                if try difference(a, b, x: x, y: y) > 0.03 { points.append(CGPoint(x: x, y: y)) }
            }
        }
        return points
    }

    private func borderContrast(_ image: NSBitmapImageRep) throws -> CGFloat {
        var contrast: CGFloat = 0
        for x in 40..<240 {
            let interior = try XCTUnwrap(image.colorAt(x: x, y: 8)?.usingColorSpace(.deviceRGB))
            for y in 0..<4 {
                let edge = try XCTUnwrap(image.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB))
                contrast += abs(edge.redComponent - interior.redComponent)
                    + abs(edge.greenComponent - interior.greenComponent)
                    + abs(edge.blueComponent - interior.blueComponent)
            }
        }
        return contrast
    }

    func testOpaqueSurfaceRendersBlackAndKeepsContent() throws {
        let view = TaskbarView(frame: CGRect(x: 0, y: 0, width: 150, height: 32))
        let content = view.taskbarContent
        let root = NSView(frame: view.frame)
        root.addSubview(view)
        view.setTaskbarTransparent(false)
        XCTAssertFalse(view.isTaskbarTransparent)
        for scale: CGFloat in [1, 2] {
            let bitmap = try render(view, scale: scale)
            let samples = [(0, 0), (bitmap.pixelsWide - 1, bitmap.pixelsHigh - 1),
                           (bitmap.pixelsWide / 2, bitmap.pixelsHigh / 2)]
            for (x, y) in samples {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
                XCTAssertEqual(color.redComponent, 0, accuracy: 1.0 / 255)
                XCTAssertEqual(color.greenComponent, 0, accuracy: 1.0 / 255)
                XCTAssertEqual(color.blueComponent, 0, accuracy: 1.0 / 255)
                XCTAssertEqual(color.alphaComponent, 1, accuracy: 1.0 / 255)
            }
        }
        XCTAssertTrue(view.taskbarContent === content)
        view.setTaskbarTransparent(true)
        let glass = try XCTUnwrap(view.subviews.compactMap { $0 as? NSGlassEffectView }.first)
        XCTAssertTrue(glass.contentView === content)
        XCTAssertEqual(glass.style, .regular)
        XCTAssertEqual(glass.cornerRadius, 0)
        XCTAssertNil(glass.tintColor)
    }

    func testExplicitLineSeparatorsRenderOneCaptionWithoutChangingTheTitle() throws {
        let expectedTitle = "Find in page Your Repositories"
        for separator in ["\n", "\r\n", "\r", "\u{2028}", "\u{2029}"] {
            let rawTitle = "Find in page" + separator + "Your Repositories"
            for dark in [false, true] {
                for scale: CGFloat in [1, 2] {
                    let reference = button(dark: dark)
                    reference.titleLabel.usesSingleLineMode = false
                    reference.title = expectedTitle
                    let expected = try render(reference, scale: scale)
                    let view = button(dark: dark)
                    view.title = rawTitle
                    let actual = try render(view, scale: scale)
                    XCTAssertEqual(view.titleLabel.alignmentRect(forFrame: view.titleLabel.frame),
                                   reference.titleLabel.alignmentRect(forFrame: reference.titleLabel.frame),
                                   "Caption geometry changed for \(separator.debugDescription)")
                    XCTAssertTrue(try changedPixels(expected, actual, region: view.bounds, scale: scale).isEmpty,
                                  "Caption must render on one baseline for \(separator.debugDescription), dark=\(dark), scale=\(scale)")
                    XCTAssertEqual(view.title, rawTitle)
                    XCTAssertEqual(view.accessibilityLabel(), rawTitle)
                    XCTAssertEqual(view.iconView.frame, reference.iconView.frame)
                    XCTAssertEqual(view.indicator.frame, reference.indicator.frame)
                }
            }
        }
    }

    func testCaptionUsesNativePixelAlignmentAroundTheTaskbarCenter() throws {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 400, height: 64),
                            styleMask: .borderless, backing: .buffered, defer: true)
        defer { panel.close() }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 64))
        panel.contentView = content
        for scale: CGFloat in [1, 2] {
            content.bounds.size = CGSize(width: 400 * panel.backingScaleFactor / scale,
                                         height: 64 * panel.backingScaleFactor / scale)
            for title in [".", "Windows", "Note", "Find in page\nYour Repositories", "Settings 😀", "ቅንብሮች"] {
                for height: CGFloat in [28, 30] {
                    let view = button(dark: true)
                    view.frame = CGRect(x: 10, y: 2, width: 140, height: height)
                    view.title = title
                    content.addSubview(view)
                    defer { view.removeFromSuperview() }
                    view.layoutSubtreeIfNeeded()
                    XCTAssertEqual(view.convertToBacking(CGRect(x: 0, y: 0, width: 1, height: 1)).width, scale)
                    let caption = view.titleLabel.alignmentRect(forFrame: view.titleLabel.frame)
                    XCTAssertEqual(view.frame.minY + view.iconView.frame.midY, 16, accuracy: 0.000_001)
                    XCTAssertEqual(view.frame.minY + caption.midY, scale == 1 ? 16.5 : 16, accuracy: 0.000_001,
                                   "title=\(title.debugDescription), scale=\(scale), height=\(height)")
                }
            }
        }
        XCTAssertFalse(panel.isVisible)
    }

    func testCaptionRasterMatchesNativeCenterAlignmentAtBothBackingScales() throws {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 400, height: 64),
                            styleMask: .borderless, backing: .buffered, defer: true)
        defer { panel.close() }
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 400, height: 64))
        panel.contentView = content
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                content.bounds.size = CGSize(width: 400 * panel.backingScaleFactor / scale,
                                             height: 64 * panel.backingScaleFactor / scale)
                for title in ["Windows", "Note", "A long window title that must truncate", "Settings 😀", "ቅንብሮች"] {
                    let view = button(dark: dark)
                    view.title = title
                    content.addSubview(view)
                    defer { view.removeFromSuperview() }
                    let reference = CaptionAlignmentReferenceView(frame: view.frame)
                    reference.appearance = view.appearance
                    reference.wantsLayer = true
                    content.addSubview(reference)
                    defer { reference.removeFromSuperview() }
                    let label = NSTextField(labelWithString: title)
                    label.font = NSFont.systemFont(ofSize: 12)
                    label.textColor = .labelColor
                    label.lineBreakMode = .byTruncatingTail
                    label.maximumNumberOfLines = 1
                    label.usesSingleLineMode = true
                    label.translatesAutoresizingMaskIntoConstraints = false
                    reference.addSubview(label)
                    let icon = NSImageView()
                    icon.translatesAutoresizingMaskIntoConstraints = false
                    reference.addSubview(icon)
                    NSLayoutConstraint.activate([
                        icon.leadingAnchor.constraint(equalTo: reference.leadingAnchor, constant: 6),
                        icon.topAnchor.constraint(equalTo: reference.topAnchor, constant: 6),
                        icon.widthAnchor.constraint(equalToConstant: 16),
                        icon.heightAnchor.constraint(equalToConstant: 16),
                        label.leadingAnchor.constraint(equalTo: reference.leadingAnchor, constant: 28),
                        label.trailingAnchor.constraint(equalTo: reference.trailingAnchor, constant: -8),
                        label.centerYAnchor.constraint(equalTo: icon.centerYAnchor)
                    ])
                    let expected = try render(reference, scale: scale)
                    let actual = try render(view, scale: scale)
                    XCTAssertEqual(view.convertToBacking(CGRect(x: 0, y: 0, width: 1, height: 1)).width, scale)
                    XCTAssertFalse(try changedPixels(try render(CaptionAlignmentReferenceView(frame: view.frame), scale: scale),
                                                expected, region: CGRect(x: 28, y: 0, width: 104, height: 28), scale: scale).isEmpty)
                    XCTAssertTrue(try changedPixels(expected, actual,
                        region: CGRect(x: 28, y: 0, width: 104, height: 28), scale: scale).isEmpty,
                        "Native centered caption differs: title=\(title.debugDescription), dark=\(dark), scale=\(scale), expected=\(label.alignmentRect(forFrame: label.frame)), actual=\(view.titleLabel.alignmentRect(forFrame: view.titleLabel.frame))")
                }
            }
        }
        XCTAssertFalse(panel.isVisible)
    }

    func testNativeIconAndLabelActuallyDrawAtBothScales() throws {
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                let view = button(dark: dark)
                let empty = try render(view, scale: scale)
                view.title = "DeskMote"
                view.image = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: nil)
                let populated = try render(view, scale: scale)
                XCTAssertGreaterThan(try changedPixels(empty, populated, region: CGRect(x: 6, y: 6, width: 16, height: 16), scale: scale).count,
                                     Int(20 * scale * scale))
                XCTAssertGreaterThan(try changedPixels(empty, populated, region: CGRect(x: 28, y: 4, width: 104, height: 20), scale: scale).count,
                                     Int(30 * scale * scale))
            }
        }
    }

    func testExtendingTheHitTargetLeavesEveryVisiblePixelUnchanged() throws {
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                for state in 0..<3 {
                    let reference = button(dark: dark)
                    let extended = button(dark: dark)
                    extended.frame.size.height = 30
                    for view in [reference, extended] {
                        view.title = "DeskMote"
                        view.image = NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: nil)
                        view.isActiveWindow = state == 2
                        if state == 1 {
                            view.mouseEntered(with: try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered,
                                location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                windowNumber: 0, context: nil,
                                eventNumber: 0, trackingNumber: 0, userData: nil)))
                            XCTAssertGreaterThan(view.selectionView.alphaValue, 0)
                        }
                    }
                    let original = try render(reference, scale: scale)
                    let enlarged = try render(extended, scale: scale)
                    XCTAssertTrue(try changedPixels(original, enlarged, region: reference.bounds, scale: scale).isEmpty,
                                  "Visible geometry changed for dark=\(dark), scale=\(scale), state=\(state)")
                    let empty = NSView(frame: extended.bounds)
                    empty.wantsLayer = true
                    let background = try render(empty, scale: scale)
                    XCTAssertTrue(try changedPixels(background, enlarged,
                        region: CGRect(x: 0, y: 28, width: 140, height: 2), scale: scale).isEmpty)
                }
            }
        }
    }

    func testPopupRowsDrawTheirIconTitleAndCloseControl() throws {
        let record = WindowRecord(id: WindowID(rawValue: "first"), appID: AppID(rawValue: "test"), pid: 42,
                                  bundleIdentifier: "test.drawing", title: "First window", bounds: nil, status: .inactive)
        let item = TaskbarWindowPresentation(item: StripItem(record: record), title: record.title, isActive: false)
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                let list = TaskbarWindowListView(windows: [item], availableHeight: 120,
                    icon: { _ in NSImage(systemSymbolName: "doc.text.fill", accessibilityDescription: nil) },
                    activate: { _ in }, close: { _ in }, fileHover: { _ in })
                list.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                list.tableView.scrollRowToVisible(0)
                list.layoutSubtreeIfNeeded()
                let row = try XCTUnwrap(list.tableView.view(atColumn: 0, row: 0, makeIfNecessary: true) as? TaskbarWindowListRow)
                row.wantsLayer = true
                unsafe row.imageView?.isHidden = true
                unsafe row.textField?.isHidden = true
                row.closeButton.isHidden = true
                let empty = try render(row, scale: scale)
                unsafe row.imageView?.isHidden = false
                unsafe row.textField?.isHidden = false
                row.closeButton.isHidden = false
                let populated = try render(row, scale: scale)
                for region in [CGRect(x: 8, y: 12, width: 16, height: 16),
                               CGRect(x: 32, y: 12, width: 148, height: 20),
                               CGRect(x: 180, y: 4, width: 32, height: 32)] {
                    XCTAssertGreaterThan(try changedPixels(empty, populated, region: region, scale: scale).count, Int(8 * scale * scale))
                }
            }
        }
    }

    func testRenderedIndicatorIsCenteredUnderTheRenderedIcon() throws {
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 280, height: 56),
                            styleMask: .borderless, backing: .buffered, defer: true)
        let content = NSView(frame: CGRect(x: 0, y: 0, width: 280, height: 56))
        panel.contentView = content
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                content.bounds.size = CGSize(width: 280 * panel.backingScaleFactor / scale,
                                             height: 56 * panel.backingScaleFactor / scale)
                for active in [false, true] {
                    let view = button(dark: dark)
                    view.frame.origin = CGPoint(x: 28, y: 2)
                    content.addSubview(view)
                    defer { view.removeFromSuperview() }
                    XCTAssertEqual(view.convertToBacking(CGRect(x: 0, y: 0, width: 1, height: 1)).width, scale)
                    view.image = NSImage(size: CGSize(width: 16, height: 16), flipped: false) { rect in
                        NSColor.systemGreen.setFill()
                        rect.fill()
                        return true
                    }
                    view.isActiveWindow = active
                    view.iconView.isHidden = true
                    view.indicator.isHidden = true
                    let empty = try render(view, scale: scale)
                    view.iconView.isHidden = false
                    let icon = try render(view, scale: scale)
                    view.iconView.isHidden = true
                    view.indicator.isHidden = false
                    let indicator = try render(view, scale: scale)
                    let iconPoints = try changedPixels(empty, icon, region: view.bounds, scale: scale)
                    let indicatorPoints = try changedPixels(empty, indicator, region: view.bounds, scale: scale)
                    let iconCenter = (try XCTUnwrap(iconPoints.map(\.x).min()) + XCTUnwrap(iconPoints.map(\.x).max()) + 1) / 2
                    let indicatorCenter = (try XCTUnwrap(indicatorPoints.map(\.x).min()) + XCTUnwrap(indicatorPoints.map(\.x).max()) + 1) / 2
                    XCTAssertEqual(indicatorCenter, iconCenter, accuracy: 0.000_001,
                                   "dark=\(dark), scale=\(scale), active=\(active)")
                }
            }
        }
        XCTAssertFalse(panel.isVisible)
    }

    func testRasterizedActiveIndicatorIsElevenByTwoPointsAndInactiveIsFourByTwo() throws {
        for dark in [false, true] {
            for scale: CGFloat in [1, 2] {
                for active in [false, true] {
                    let view = button(dark: dark)
                    view.isActiveWindow = active
                    view.indicator.isHidden = true
                    let without = try render(view, scale: scale)
                    view.indicator.isHidden = false
                    let with = try render(view, scale: scale)
                    let points = try changedPixels(without, with, region: view.bounds, scale: scale)
                    let minX = try XCTUnwrap(points.map(\.x).min())
                    let maxX = try XCTUnwrap(points.map(\.x).max())
                    let minY = try XCTUnwrap(points.map(\.y).min())
                    let maxY = try XCTUnwrap(points.map(\.y).max())
                    XCTAssertEqual(maxX - minX + 1, (active ? 11 : 4) * scale, accuracy: 1)
                    XCTAssertEqual(maxY - minY + 1, 2 * scale, accuracy: 1)
                    XCTAssertEqual(minY, 25 * scale, accuracy: 1)
                }
            }
        }
    }

    func testHoverAndActiveDrawDistinctBordersAndPressedStateChangesPixels() throws {
        for dark in [false, true] {
            let view = button(dark: dark)
            let normal = try render(view, scale: 2)
            let entered = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseEntered, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, eventNumber: 0,
                trackingNumber: 0, userData: nil))
            view.mouseEntered(with: entered)
            let hover = try render(view, scale: 2)
            let exit = try XCTUnwrap(unsafe NSEvent.enterExitEvent(with: .mouseExited, location: .zero,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0, context: nil, eventNumber: 0,
                trackingNumber: 0, userData: nil))
            view.mouseExited(with: exit)
            view.isActiveWindow = true
            let active = try render(view, scale: 2)
            let border = CGRect(x: 20, y: 0, width: 100, height: 2)
            let hoverContrast = try changedPixels(normal, hover, region: border, scale: 2).count
            let activeContrast = try changedPixels(normal, active, region: border, scale: 2).count
            XCTAssertGreaterThan(hoverContrast, 0)
            XCTAssertGreaterThanOrEqual(activeContrast, hoverContrast)
            XCTAssertGreaterThan(try borderContrast(active), try borderContrast(hover))
            view.mouseDown(with: try XCTUnwrap(NSEvent.mouseEvent(with: .leftMouseDown,
                location: CGPoint(x: 50, y: 14), modifierFlags: [], timestamp: 0, windowNumber: 0,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            let pressed = try render(view, scale: 2)
            XCTAssertGreaterThan(try changedPixels(active, pressed, region: CGRect(x: 30, y: 4, width: 100, height: 18), scale: 2).count, 100)
            view.cancelPendingPress()
        }
    }
}

@MainActor
private final class CaptionAlignmentReferenceView: NSView {
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }
}
