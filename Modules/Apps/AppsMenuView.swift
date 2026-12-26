import AppKit

@MainActor
final class AppsMenuView: NSGlassEffectView, NSSearchFieldDelegate {
    static let searchBottom: CGFloat = 65
    private static let footerHeight: CGFloat = 65
    private let store: AppsMenuStore
    private let commands: AppsMenuCommands
    private let runningMenu: AppsRunningMenu
    private let surface = AppsMenuCanvas()
    private let searchBacking = AppsMenuBox(radius: 16, fill: .white.withAlphaComponent(0.08),
                                          border: .white.withAlphaComponent(0.17))
    private let searchField = NSSearchField()
    private let catalogScroll = AppsMenuScrollView(horizontal: false)
    private let browsingDocument = AppsMenuCanvas()
    private let footer: AppsRunningFooter
    private let catalog = AppsCatalogPresentation()

    private var refreshCatalogAfterOpening = false
    private var lastSize = CGSize.zero

    private var query: String { catalog.search.query }
    #if DESKMOTE_TEST
    var searchResults: [AppsMenuApplication] { catalog.search.currentPage?.rows ?? [] }
    #endif

    private let pinnedItems: AppsPinnedItems
    private var folderID: UUID? { pinnedItems.folderID }

    var acceptsMenuActions: Bool { commands.isActive }
    private(set) var catalogDeferredUntilFrame: Bool
    private var hasPresented = false
    private let hover: AppsMenuHover
    private let motion: AppsCatalogMotion
    private let controls: AppsCatalogContent
    private let reorder: AppsPinDrag
    private let navigation: AppsCatalogNavigation
    private let preparation: AppsCatalogPreparation
    private let picker: AppsCatalogModePicker
    private let viewport: AppsCatalogViewport
    private let browser: AppsCatalogBrowser
    private let folderEditor: AppsMenuFolder
    private let runningButtons: AppsFooterButtons

    #if DESKMOTE_TEST
    var preparedViewModes: Set<AppsMenuCatalogMode> { preparation.preparedModes }
    var catalogClipReconciliationCount: Int { viewport.catalogClipReconciliationCount }
    #endif

    init(observeWorkspace: Bool = true, makeMenuItem: @escaping AppsMenuItemFactory, frame: CGRect, store: AppsMenuStore,
         reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
         runningWindows: @escaping (pid_t) -> [AppsWindowAction] = { _ in [] },
         buttonTransition: TimeInterval = 0.12, reorderTransition: TimeInterval = 0.16,
         runningFooterFrameSource: @escaping AppsFrameSource = startAppsFrames,
         quitFocusEnvironment: AppsQuitFocusEnvironment = .production,
         deferCatalog: Bool = false,
         dismiss: @escaping () -> Void) {
        let icons = AppsMenuIcons(queue: store.icons)
        footer = AppsRunningFooter(store: store, observeWorkspace: observeWorkspace,
                                   reorderTransition: reorderTransition, frameSource: runningFooterFrameSource)
        self.store = store
        let commands = AppsMenuCommands(factory: makeMenuItem)
        self.commands = commands
        pinnedItems = AppsPinnedItems(store: store, catalog: catalog, commands: commands)
        runningMenu = AppsRunningMenu(commands: commands, environment: quitFocusEnvironment,
                                      searchField: searchField, pins: pinnedItems,
                                      runningWindows: runningWindows, dismiss: dismiss)
        catalogDeferredUntilFrame = deferCatalog
        hover = AppsMenuHover(buttonTransition: buttonTransition, commands: commands, reduceMotion: reduceMotion,
                              surface: surface)
        let selectionActions = AppsMenuSelection(commands: commands, dismiss: dismiss, footer: footer,
                                             runningMenu: runningMenu, store: store)
        motion = AppsCatalogMotion(browsingDocument: browsingDocument, hover: hover, reduceMotion: reduceMotion,
                                   reorderTransition: reorderTransition, surface: surface)
        controls = AppsCatalogContent(buttonTransition: buttonTransition, hover: hover, icons: icons,
                                      pinnedItems: pinnedItems, selectionActions: selectionActions, surface: surface)
        reorder = AppsPinDrag(catalogScroll: catalogScroll, commands: commands, controls: controls, hover: hover,
                              pinnedItems: pinnedItems, reduceMotion: reduceMotion,
                              reorderTransition: reorderTransition)
        navigation = AppsCatalogNavigation(browsingDocument: browsingDocument, catalog: catalog,
                                           catalogScroll: catalogScroll, searchField: searchField, preferences: store.preferences)
        let sections = AppsCatalogSections(buttonTransition: buttonTransition, catalog: catalog, controls: controls,
                                       icons: icons, navigation: navigation, pinnedItems: pinnedItems,
                                       reorder: reorder, selectionActions: selectionActions, preferences: store.preferences,
                                       surface: surface)
        preparation = AppsCatalogPreparation(catalog: catalog, commands: commands, controls: controls,
                                             navigation: navigation, sections: sections)
        picker = AppsCatalogModePicker(browsingDocument: browsingDocument, catalog: catalog,
                                       catalogScroll: catalogScroll, commands: commands, controls: controls,
                                       navigation: navigation, pinnedItems: pinnedItems, preferences: store.preferences)
        viewport = AppsCatalogViewport(browsingDocument: browsingDocument, buttonTransition: buttonTransition,
                                       catalog: catalog, catalogScroll: catalogScroll, commands: commands,
                                       controls: controls, hover: hover, navigation: navigation,
                                       pinnedItems: pinnedItems, preparation: preparation,
                                       selectionActions: selectionActions, preferences: store.preferences)
        browser = AppsCatalogBrowser(browsingDocument: browsingDocument, catalog: catalog,
                                     catalogScroll: catalogScroll, controls: controls,
                                     footer: footer, motion: motion, navigation: navigation, picker: picker,
                                     pinnedItems: pinnedItems, reorder: reorder, preparation: preparation, preferences: store.preferences,
                                     surface: surface, viewport: viewport)
        folderEditor = AppsMenuFolder(browser: browser, buttonTransition: buttonTransition,
                                      catalogScroll: catalogScroll, controls: controls, footer: footer,
                                      hover: hover, motion: motion, picker: picker, pinnedItems: pinnedItems,
                                      runningMenu: runningMenu, searchField: searchField, surface: surface)
        runningButtons = AppsFooterButtons(buttonTransition: buttonTransition, commands: commands, footer: footer,
                                           hover: hover, pinnedItems: pinnedItems, reduceMotion: reduceMotion,
                                           runningMenu: runningMenu, selectionActions: selectionActions,
                                           store: store)
        super.init(frame: frame)
        hover.reorder = reorder
        hover.host = self
        selectionActions.folderEditor = folderEditor
        selectionActions.host = self
        navigation.browser = browser
        navigation.picker = picker
        navigation.viewport = viewport
        picker.host = self
        pinnedItems.onChange = { [weak self] change in self?.presentPins(change) }
        style = .regular
        cornerRadius = 20
        surface.autoresizingMask = [.width, .height]
        surface.clipsToBounds = true
        contentView = surface
        surface.addSubview(searchBacking)
        surface.addSubview(searchField)
        surface.addSubview(catalogScroll)
        catalogScroll.clipsToBounds = true
        viewport.connect()
        surface.addSubview(footer)
        footer.delegate = runningButtons
        searchField.cell = AppsMenuSearchFieldCell(textCell: "")
        searchField.isEditable = true
        searchField.controlSize = .large
        searchField.font = .systemFont(ofSize: 13)
        searchField.isBordered = false
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.backgroundColor = .clear
        searchField.focusRingType = .none
        let placeholder = String(localized: "Search for apps", table: "Apps")
        searchField.placeholderAttributedString = NSAttributedString(string: placeholder, attributes: [
            .font: NSFont.systemFont(ofSize: 13),
            .foregroundColor: NSColor.placeholderTextColor,
            .baselineOffset: -1.75,
        ])
        searchField.setAccessibilityLabel(placeholder)
        searchField.sendsSearchStringImmediately = true
        searchField.target = self
        searchField.action = #selector(searchFieldChanged)
        searchField.delegate = self
        if !deferCatalog {
            if let snapshot = store.catalogSnapshot { browser.applyCatalog(snapshot) }
            footer.captureApplications()
        }
        layoutContents()
        if !deferCatalog, catalog.snapshot == nil { loadCatalog() }
    }

    required init?(coder: NSCoder) { nil }

    func clearPointer() { hover.clearPointer() }

    @objc private func searchFieldChanged() { navigation.searchFieldChanged() }

    override func layout() {
        super.layout()
        if bounds.size != lastSize {
            clearPointer()
            layoutContents()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        runningMenu.invalidate()
        clearPointer()
        footer.stopObserving()
        if attachedWindow == nil {
            picker.invalidateCatalogModeControl()
            footer.resetPresentation(settle: true)
        }
        if attachedWindow != nil { picker.restoreMountedCatalogModeControl() }
        guard attachedWindow != nil, !catalogDeferredUntilFrame else {
            hover.refreshHover()
            return
        }
        footer.startObserving()
    }

    override func viewDidHide() {
        super.viewDidHide()
        picker.invalidateCatalogModeControl()
        runningMenu.invalidate()
        clearPointer()
        footer.cancelAnimations(settle: true)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        picker.restoreMountedCatalogModeControl()
    }

    func catalogPanelFrameWillChange(to size: CGSize) {
        picker.invalidateCatalogModeControl()
        if size == lastSize { picker.restoreMountedCatalogModeControl() }
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        if frame.origin != newOrigin { clearPointer() }
        super.setFrameOrigin(newOrigin)
    }

    override var frame: NSRect {
        didSet { if frame != oldValue { clearPointer() } }
    }

    #if DESKMOTE_TEST
    func withTrackedPressForTest(on control: NSButton, _ action: () -> Void) {
        (control as? AppsMenuButton)?.trackNativePress(action)
    }
    #endif

    fileprivate var presentationRevision: UInt64 { commands.revision }

    func prepareForPresentation(size: CGSize) {
        picker.invalidateCatalogModeControl()
        runningMenu.invalidate()
        commands.begin()
        clearPointer()
        viewport.allViewport.clearAccessibilityItems()
        footer.resetPresentation(settle: false)
        var rebuild = false
        if hasPresented {
            rebuild = !query.isEmpty || navigation.alphabetAnchor != nil || navigation.category != nil
            navigation.reset()
            searchField.stringValue = ""
            folderEditor.clearFolder()
        }
        if !catalogDeferredUntilFrame {
            footer.captureApplications()
            if let latest = store.catalogSnapshot, catalog.snapshot != latest {
                browser.applyCatalog(latest)
                rebuild = true
            }
            rebuild = rebuild || browser.displayedMode != store.preferences.catalogMode ||
                preparation.pinnedLayout != pinnedItems.layout
        }
        hasPresented = true
        setFrameSize(size)
        if size != lastSize {
            layoutContents()
        } else {
            if rebuild { browser.rebuildCatalog(position: .zero) }
            if !catalogDeferredUntilFrame { footer.rebuild() }
        }
        if catalogScroll.contentView.bounds.origin != .zero { catalogScroll.scrollContent(to: .zero) }
        footer.resetScroll()
        picker.restoreMountedCatalogModeControl()
        refreshCatalogAfterOpening = !catalogDeferredUntilFrame && catalog.snapshot != nil
        if !catalogDeferredUntilFrame, catalog.snapshot == nil { loadCatalog() }
    }

    func presentedFirstFrame() {
        guard catalogDeferredUntilFrame, acceptsMenuActions, attachedWindow != nil else { return }
        catalogDeferredUntilFrame = false
        footer.showFirstFrame()
        loadCatalog()
    }

    func presentedOpeningFinished() {
        footer.isSettled = acceptsMenuActions
        guard acceptsMenuActions, refreshCatalogAfterOpening else { return }
        refreshCatalogAfterOpening = false
        loadCatalog()
    }

    func focusSearch() {
        attachedWindow?.makeFirstResponder(searchField)
    }

    func stopMenuActions() {
        commands.stop()
        footer.stopObserving()
        picker.invalidateCatalogModeControl()
        runningMenu.invalidate()
        clearPointer()
        footer.resetPresentation(settle: false)
        refreshCatalogAfterOpening = false
        catalog.cancelLoading()
        preparation.cancelPreparation()
        reorder.resetPinDrag()
        hover.hideTooltip()
    }

    #if DESKMOTE_TEST
    func refreshRunningApps() { footer.refresh() }
    #endif

    private func layoutContents() {
        lastSize = bounds.size
        surface.frame = bounds
        let width = surface.bounds.width
        let height = surface.bounds.height
        let inset = controls.horizontal(33)
        searchBacking.frame = CGRect(x: inset, y: 17, width: max(0, width - inset * 2), height: 32)
        searchField.frame = searchBacking.frame.insetBy(dx: min(8, searchBacking.frame.width / 2), dy: 6)
        footer.frame = CGRect(x: 0, y: max(Self.searchBottom, height - Self.footerHeight),
                              width: width, height: Self.footerHeight)
        browser.rebuildCatalog()
        footer.rebuild()
        if folderID != nil { folderEditor.rebuildFolder() }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === searchField { navigation.searchFieldChanged() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === searchField, commandSelector == #selector(NSResponder.insertNewline(_:)),
              !textView.hasMarkedText(), acceptsMenuActions, folderID == nil,
              searchField.isEnabled, !searchField.isHiddenOrHasHiddenAncestor else { return false }
        navigation.searchFieldChanged(textView.string)
        guard !query.isEmpty else { return false }
        if catalog.snapshot == store.catalogSnapshot { viewport.search.openFirstResult(from: searchField) }
        return true
    }

    @objc func selectCatalogMode(_ sender: NSMenuItem) {
        guard acceptsMenuActions, !isHiddenOrHasHiddenAncestor, let window = attachedWindow, !window.ignoresMouseEvents,
              query.isEmpty, navigation.alphabetAnchor == nil, folderID == nil,
              catalogScroll.documentView === browsingDocument,
              let header = picker.mountedCatalogHeader, let button = picker.catalogModeControl,
              button.attachedWindow === window, button.parentView === header,
              let menu = button.menu, unsafe sender.menu === menu,
              let rawValue = sender.representedObject as? String,
              let mode = AppsMenuCatalogMode(rawValue: rawValue) else { return }
        navigation.applyCatalogMode(mode)
    }

    private func presentPins(_ change: AppsPinnedItems.Change) {
        switch change {
        case .pins(let reveal):
            browser.rebuildCatalog(transition: .pinned)
            if folderID != nil { folderEditor.rebuildFolder() }
            else if let reveal, let button = controls.pinButtons[reveal] { button.scrollToVisible(button.bounds) }
        case .expand:
            browser.rebuildCatalog(reveal: "expand", transition: .expand)
        case .folder(let draft):
            picker.invalidateCatalogModeControl()
            folderEditor.rebuildFolder(draft: draft)
            if let glass = folderEditor.folderGlass { motion.animateEntry(glass) }
        }
    }

    private func loadCatalog() {
        catalog.load(from: store) { [weak self] snapshot in
            guard let self else { return }
            browser.applyCatalog(snapshot)
            browser.rebuildCatalog()
            if folderID != nil { folderEditor.rebuildFolder() }
        }
    }
}

final class AppsMenuListIconView: NSImageView {
    private let artworkSize: CGFloat
    private var renderedScale: CGFloat?
    private var renderedAppearance: NSAppearance?

    var artwork: NSImage? {
        didSet {
            renderedScale = nil
            updateArtwork()
        }
    }

    init(frame: CGRect, artworkSize: CGFloat) {
        self.artworkSize = artworkSize
        super.init(frame: frame)
        imageScaling = .scaleProportionallyUpOrDown
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if attachedWindow != nil { updateArtwork() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if attachedWindow != nil { updateArtwork() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        if attachedWindow != nil { updateArtwork() }
    }

    private func updateArtwork() {
        guard let artwork else {
            image = nil
            return
        }
        let scale = attachedWindow?.backingScaleFactor ?? 1
        let appearance = effectiveAppearance
        guard renderedScale != scale || renderedAppearance !== appearance else { return }
        renderedScale = scale
        renderedAppearance = appearance
        let pixels = Int((artworkSize * scale).rounded(.up))
        guard let bitmap = unsafe NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            image = artwork
            return
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.scaleBy(x: scale, y: scale)
        context.cgContext.clear(CGRect(x: 0, y: 0, width: artworkSize, height: artworkSize))
        appearance.performAsCurrentDrawingAppearance {
            artwork.draw(in: CGRect(x: 0, y: 0, width: artworkSize, height: artworkSize))
        }
        NSGraphicsContext.restoreGraphicsState()

        let rendered = NSImage(size: bounds.size)
        bitmap.size = bounds.size
        rendered.addRepresentation(bitmap)
        image = rendered
    }
}

@MainActor
struct AppsMenuIcons {
    let queue: AppsIconQueue

    @discardableResult
    func addFileIcon(_ url: URL, at frame: CGRect, to view: NSView) -> NSImageView {
        let icon = addIcon(nil, at: frame, to: view)
        queue.requestIcon(at: url) { [weak icon] image in icon?.image = image }
        return icon
    }

    @discardableResult
    func addIcon(_ image: NSImage?, at frame: CGRect, to view: NSView) -> NSImageView {
        let icon = NSImageView(frame: frame)
        icon.image = image
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.setAccessibilityElement(false)
        view.addSubview(icon)
        return icon
    }
}

class AppsMenuCanvas: NSView {
    static let moveAnimationKey = "apps-catalog-move"
    override var isFlipped: Bool { true }
    var onClick: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        if let onClick { onClick() } else { super.mouseDown(with: event) }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard layer?.animation(forKey: Self.moveAnimationKey) == nil else { return nil }
        return super.hitTest(point)
    }
}

final class AppsAllDocument: AppsMenuCanvas {
    var catalogAccessibilityChildren: (() -> [any NSAccessibilityProtocol]?)?

    override func accessibilityChildren() -> [Any]? {
        catalogAccessibilityChildren?() ?? super.accessibilityChildren()
    }
}

final class AppsAlphabeticalAccessibilityItem: NSAccessibilityElement {
    enum Action {
        case focus
        case press
        case contextMenu
    }

    let target: AppsAlphabeticalLayout.Item.Target
    private let perform: (AppsAlphabeticalAccessibilityItem, Action) -> Bool

    init(item: AppsAlphabeticalLayout.Item, parent: AppsAllDocument,
         perform: @escaping (AppsAlphabeticalAccessibilityItem, Action) -> Bool) {
        target = item.role.target
        self.perform = perform
        super.init()
        setAccessibilityRole(.button)
        setAccessibilityLabel(item.role.label)
        setAccessibilityParent(parent)
        setAccessibilityFrameInParentSpace(item.frame)
    }

    override func accessibilityPerformPress() -> Bool {
        perform(self, .press)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        perform(self, .contextMenu)
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        if !focused || perform(self, .focus) { super.setAccessibilityFocused(focused) }
    }
}

final class AppsMenuBox: NSBox {
    init(radius: CGFloat, fill: NSColor, border: NSColor? = nil) {
        super.init(frame: .zero)
        boxType = .custom
        titlePosition = .noTitle
        contentViewMargins = .zero
        fillColor = fill
        cornerRadius = radius
        borderWidth = border == nil ? 0 : 1
        if let border { borderColor = border }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

@MainActor
private struct AppsButtonBinding {
    private(set) var revision: UInt64 = 0

    private struct PressIdentity: Equatable {
        let owner: ObjectIdentifier
        let presentation: UInt64
        let binding: UInt64
    }

    private var pressIdentity: PressIdentity?

    mutating func advance() { revision &+= 1 }
    mutating func begin(in button: NSView) { pressIdentity = identity(in: button) }
    mutating func end() { pressIdentity = nil }

    func permitsActivation(in button: NSView) -> Bool {
        guard let pressIdentity else { return true }
        return pressIdentity == identity(in: button)
    }

    private func identity(in button: NSView) -> PressIdentity? {
        var view = button.parentView
        while let parent = view {
            if let menu = parent as? AppsMenuView {
                return PressIdentity(owner: ObjectIdentifier(menu), presentation: menu.presentationRevision,
                                     binding: revision)
            }
            view = parent.parentView
        }
        return nil
    }

}

final class AppsMenuButton: NSButton {
    enum Style {
        case standard, pinned, running, glassRow
    }

    private var onActivate: (AppsMenuButton) -> Void
    private var binding = AppsButtonBinding()
    private var press = ButtonPress()
    var catalogBindingRevision: UInt64 { binding.revision }
    var presentContextMenu: ((NSMenu, CGPoint, NSView) -> Bool)?
    var contextMenu: (() -> NSMenu?)?
    var onPointerChanged: ((NSEvent) -> Void)?
    var onDrag: ((CGPoint, NSEvent, Bool) -> Void)?
    var pinArtwork: CGRect?
    var isPinDropTarget = false {
        didSet {
            if oldValue != isPinDropTarget { updateSelection() }
        }
    }
    var pendingContent: ((AppsMenuButton) -> Void)?
    var usesNativeContent = false { didSet { isTransparent = !usesNativeContent } }
    private let selection: AppsMenuBox
    private let style: Style
    var usesGlassHover: Bool { style != .running }
    var selectionCornerRadius: CGFloat { selection.cornerRadius }
    var hoverTransitionDuration: TimeInterval { style == .pinned ? 0.09 : buttonTransition }
    private let buttonTransition: TimeInterval
    private var tracking: NSTrackingArea?
    private var trackingValidSince: TimeInterval = -.infinity
    private var pressed = false

    func advanceBinding() { binding.advance() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    init(title: String, buttonTransition: TimeInterval, style: Style = .standard, action: @escaping (AppsMenuButton) -> Void) {
        onActivate = action
        self.buttonTransition = buttonTransition
        self.style = style
        selection = AppsMenuBox(radius: style == .pinned ? 4 : 5, fill: .clear)
        super.init(frame: .zero)
        self.title = title
        setAccessibilityLabel(title)
        setButtonType(.momentaryPushIn)
        isBordered = false
        isTransparent = true
        focusRingType = .none
        target = self
        self.action = #selector(invoke)
        selection.autoresizingMask = [.width, .height]
        addSubview(selection)
    }

    required init?(coder: NSCoder) { nil }

    func bindCatalogItem(_ item: AppsAlphabeticalLayout.Item, action: @escaping (AppsMenuButton) -> Void) {
        advanceBinding()
        invalidateTracking()
        onActivate = action
        title = item.role.label
        setAccessibilityElement(false)
        setAccessibilityLabel(item.role.label)
        identifier = item.identifier
        frame = item.frame
        contextMenu = nil
        pendingContent = nil
        for child in subviews where child !== selection { child.removeFromSuperview() }
    }

    func renderPendingContent() {
        let render = pendingContent
        pendingContent = nil
        render?(self)
    }

    func retireCatalogBinding() {
        advanceBinding()
        invalidateTracking()
        pendingContent = nil
        contextMenu = nil
        onPointerChanged = nil
    }

    override func layout() {
        super.layout()
        selection.frame = bounds
    }

    override func updateTrackingAreas() {
        invalidateTracking()
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
                                  owner: self)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    private func invalidateTracking() {
        if let tracking { removeTrackingArea(tracking) }
        tracking = nil
        trackingValidSince = ProcessInfo.processInfo.systemUptime
    }

    private func receivePointer(_ event: NSEvent) {
        guard event.timestamp >= trackingValidSince else { return }
        if event.type != .mouseMoved, let area = event.trackingArea, area !== tracking { return }
        onPointerChanged?(event)
    }

    override func mouseEntered(with event: NSEvent) { receivePointer(event) }
    override func mouseExited(with event: NSEvent) { receivePointer(event) }
    override func mouseMoved(with event: NSEvent) { receivePointer(event) }

    func trackNativePress(_ action: () -> Void) {
        binding.begin(in: self)
        defer { binding.end() }
        action()
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        guard onDrag != nil else {
            trackNativePress { super.mouseDown(with: event) }
            return
        }
        binding.begin(in: self)
        press.begin(at: event.locationInWindow)
        highlight(true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = press.origin, press.drag(to: event.locationInWindow) else { return }
        highlight(false)
        onDrag?(start, event, false)
    }

    override func mouseUp(with event: NSEvent) {
        defer { binding.end() }
        guard let start = press.origin else { return }
        let wasDragged = press.isDragging
        press.end()
        highlight(false)
        if wasDragged {
            onDrag?(start, event, true)
        } else if isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) {
            invoke()
        }
    }

    func cancelDragTracking() {
        binding.end()
        press.end()
        highlight(false)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        pressed = flag
        updateSelection()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        isEnabled && super.hitTest(point) != nil ? self : nil
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu?() ?? super.menu(for: event)
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = contextMenu?() else { return false }
        let point = CGPoint(x: bounds.midX, y: bounds.maxY)
        if let presentContextMenu { return presentContextMenu(menu, point, self) }
        return menu.popUp(positioning: nil, at: point, in: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelection()
    }

    private func updateSelection() {
        selection.frame = bounds
        if isPinDropTarget {
            selection.fillColor = .unemphasizedSelectedContentBackgroundColor.withAlphaComponent(0.5)
            selection.borderColor = .separatorColor
            selection.borderWidth = 1
        } else {
            selection.fillColor = pressed && usesGlassHover
                ? .unemphasizedSelectedContentBackgroundColor.withAlphaComponent(0.25) : .clear
            selection.borderWidth = 0
        }
    }

    @objc private func invoke() {
        guard binding.permitsActivation(in: self) else { return }
        onActivate(self)
    }
}

private final class AppsMenuSearchFieldCell: NSSearchFieldCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect {
        searchTextRect(forBounds: rect)
    }

    override func select(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText,
                         delegate: Any?, start selStart: Int, length selLength: Int) {
        let text = searchTextRect(forBounds: controlView.bounds).intersection(rect)
        super.select(withFrame: text, in: controlView, editor: textObj,
                     delegate: delegate, start: selStart, length: selLength)
    }

    override func edit(withFrame rect: NSRect, in controlView: NSView, editor textObj: NSText,
                       delegate: Any?, event: NSEvent?) {
        let text = searchTextRect(forBounds: controlView.bounds).intersection(rect)
        super.edit(withFrame: text, in: controlView, editor: textObj,
                   delegate: delegate, event: event)
    }

    override func searchTextRect(forBounds rect: NSRect) -> NSRect {
        var text = super.searchTextRect(forBounds: rect)
        for button in [searchButtonRect(forBounds: rect), cancelButtonRect(forBounds: rect)] where !button.isEmpty {
            if button.midX < rect.midX {
                let left = min(text.maxX, max(text.minX, button.maxX + 6))
                text.size.width = text.maxX - left
                text.origin.x = left
            } else {
                text.size.width = max(0, min(text.maxX, button.minX - 6) - text.minX)
            }
        }
        return text
    }
}

private final class AppsMenuVerticalClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var bounds = super.constrainBoundsRect(proposedBounds)
        bounds.origin.x = documentView?.frame.minX ?? 0
        return bounds
    }
}

class AppsMenuScrollView: NSScrollView {
    func scrollContent(to position: CGPoint) {
        let clip = contentView
        let constrained = clip.constrainBoundsRect(CGRect(origin: position, size: clip.bounds.size))
        if clip.bounds.origin != constrained.origin { clip.scroll(to: constrained.origin) }
        reflectScrolledClipView(clip)
    }

    private struct Geometry: Equatable {
        let clip: ObjectIdentifier
        let clipBounds: CGRect
        let document: ObjectIdentifier?
        let documentFrame: CGRect?
        let documentBounds: CGRect?
    }

    private var reflectedGeometry: Geometry?
    var onClipChanged: (() -> Void)?
    var onWheel: ((NSEvent) -> Void)?

    init(horizontal: Bool) {
        super.init(frame: .zero)
        if !horizontal { contentView = AppsMenuVerticalClipView() }
        borderType = .noBorder
        drawsBackground = false
        scrollerStyle = .overlay
        autohidesScrollers = true
        automaticallyAdjustsContentInsets = false
        horizontalScrollElasticity = horizontal ? .automatic : .none
        verticalScrollElasticity = horizontal ? .none : .automatic
        scrollerInsets = horizontal ? NSEdgeInsets() : NSEdgeInsets(top: 10, left: 0, bottom: 10, right: 2)
        hasHorizontalScroller = horizontal
        hasVerticalScroller = !horizontal
    }

    required init?(coder: NSCoder) { nil }

    override func scrollWheel(with event: NSEvent) {
        onWheel?(event)
        super.scrollWheel(with: event)
    }

    override func reflectScrolledClipView(_ clip: NSClipView) {
        super.reflectScrolledClipView(clip)
        guard clip === contentView else { return }
        let document = documentView
        let geometry = Geometry(clip: ObjectIdentifier(clip), clipBounds: clip.bounds,
                                document: document.map(ObjectIdentifier.init), documentFrame: document?.frame,
                                documentBounds: document?.bounds)
        guard geometry != reflectedGeometry else { return }
        reflectedGeometry = geometry
        onClipChanged?()
    }
}
