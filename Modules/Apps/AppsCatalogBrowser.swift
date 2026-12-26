import AppKit

struct PinnedLayout: Equatable {
    let pins: [AppsMenuPin]
    let expanded: Bool
}

struct CatalogContent {
    let document: AppsMenuCanvas
    let height: CGFloat
    let buttons: [AppsMenuButton]
    let pinButtons: [UUID: AppsMenuButton]
}

enum CatalogTransition {
    case none, pinned, expand, content, mode
}

@MainActor
final class AppsCatalogNavigation {
    weak var browser: AppsCatalogBrowser?
    private let browsingDocument: AppsMenuCanvas
    private let catalog: AppsCatalogPresentation
    private let catalogScroll: AppsMenuScrollView
    weak var picker: AppsCatalogModePicker?
    private let searchField: NSSearchField
    private let preferences: AppsMenuPreferences
    weak var viewport: AppsCatalogViewport?

    init(browsingDocument: AppsMenuCanvas, catalog: AppsCatalogPresentation, catalogScroll: AppsMenuScrollView,
         searchField: NSSearchField, preferences: AppsMenuPreferences) {
        self.browsingDocument = browsingDocument
        self.catalog = catalog
        self.catalogScroll = catalogScroll
        self.searchField = searchField
        self.preferences = preferences
    }

    private var browsingPosition = CGPoint.zero
    private(set) var alphabetAnchor: String?
    private var alphabetPosition = CGPoint.zero
    private(set) var category: AppsMenuCategory?
    private var categoryPosition = CGPoint.zero

    func searchFieldChanged(_ editorText: String? = nil) {
        let newQuery = (editorText ?? searchField.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        guard newQuery != catalog.search.query else { return }
        let changesScreen = catalog.search.query.isEmpty != newQuery.isEmpty
        if catalog.search.query.isEmpty {
            browsingPosition = alphabetAnchor == nil ? catalogScroll.contentView.bounds.origin : alphabetPosition
            alphabetAnchor = nil
        }
        catalog.search.setQuery(newQuery)
        browser?.rebuildCatalog(position: newQuery.isEmpty ? browsingPosition : .zero,
                       transition: changesScreen ? .content : .none)
    }

    func openAlphabet(at letter: String) {
        alphabetAnchor = letter
        alphabetPosition = catalogScroll.contentView.bounds.origin
        browser?.rebuildCatalog(position: .zero, reveal: "jump-\(letter)", transition: .content)
    }

    func closeAlphabet(jumpTo letter: String? = nil) {
        let anchor = alphabetAnchor
        alphabetAnchor = nil
        browser?.rebuildCatalog(position: alphabetPosition, reveal: (letter ?? anchor).map { "section-\($0)" },
                       transition: .content)
        guard let letter, let frame = viewport?.alphabeticalFrameInBrowsingDocument("section-\(letter)") else { return }
        catalogScroll.scrollContent(to: CGPoint(x: 0, y: max(0, frame.minY - 14)))
    }

    func showCategory(_ selection: AppsMenuCategory?) {
        let oldCategory = category
        if oldCategory == nil { categoryPosition = catalogScroll.contentView.bounds.origin }
        category = selection
        if selection != nil {
            let mode = picker?.catalogModeControl
            let y = (mode?.convert(.zero, to: browsingDocument).y ?? 0) - 20
            browser?.rebuildCatalog(position: CGPoint(x: 0, y: max(0, y)), reveal: "category-back", transition: .content)
        } else {
            browser?.rebuildCatalog(position: categoryPosition, reveal: oldCategory.map { "category-\($0)" }, transition: .content)
        }
    }

    func applyCatalogMode(_ mode: AppsMenuCatalogMode) {
        guard preferences.catalogMode != mode || category != nil else { return }
        preferences.catalogMode = mode
        category = nil
        browser?.rebuildCatalog(reveal: "mode", transition: .mode)
    }

    func reset() {
        catalog.search.setQuery("")
        alphabetAnchor = nil
        category = nil
        browsingPosition = .zero
        alphabetPosition = .zero
        categoryPosition = .zero
    }
}

@MainActor
final class AppsCatalogModePicker {
    private let browsingDocument: AppsMenuCanvas
    private let catalog: AppsCatalogPresentation
    private let catalogScroll: AppsMenuScrollView
    private let commands: AppsMenuCommands
    private let controls: AppsCatalogContent
    private let navigation: AppsCatalogNavigation
    private let pinnedItems: AppsPinnedItems
    private let preferences: AppsMenuPreferences

    init(browsingDocument: AppsMenuCanvas, catalog: AppsCatalogPresentation, catalogScroll: AppsMenuScrollView,
         commands: AppsMenuCommands, controls: AppsCatalogContent, navigation: AppsCatalogNavigation,
         pinnedItems: AppsPinnedItems, preferences: AppsMenuPreferences) {
        self.browsingDocument = browsingDocument
        self.catalog = catalog
        self.catalogScroll = catalogScroll
        self.commands = commands
        self.controls = controls
        self.navigation = navigation
        self.pinnedItems = pinnedItems
        self.preferences = preferences
    }

    weak var host: NSView?

    private(set) weak var mountedCatalogHeader: AppsMenuCanvas?
    private(set) var catalogModeControl: NSPopUpButton?

    func attach(to header: AppsMenuCanvas) {
        mountedCatalogHeader = header
        restoreMountedCatalogModeControl()
    }

    func detach() {
        invalidateCatalogModeControl()
        mountedCatalogHeader = nil
    }

    private func mountCatalogModeControl(in header: AppsMenuCanvas, selected mode: AppsMenuCatalogMode) {
        let button = NSPopUpButton(frame: .zero, pullsDown: false)
        button.controlSize = .small
        button.identifier = NSUserInterfaceItemIdentifier("mode")
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.popUpButton)
        button.setAccessibilityLabel(String(localized: "View:", table: "Apps"))
        let menu = NSMenu()
        for option in AppsMenuCatalogMode.allCases {
            let item = NSMenuItem(title: option.title, action: #selector(AppsMenuView.selectCatalogMode(_:)), keyEquivalent: "")
            item.target = host
            item.representedObject = option.rawValue
            menu.addItem(item)
        }
        button.menu = menu
        button.select(menu.items.first { $0.representedObject as? String == mode.rawValue })
        button.setAccessibilityValue(button.titleOfSelectedItem)

        let right = controls.horizontal(584)
        let available = right - controls.horizontal(237)
        let buttonSize = button.fittingSize
        let buttonWidth = min(ceil(buttonSize.width), available)
        button.frame = CGRect(x: right - buttonWidth, y: 0,
                              width: buttonWidth, height: buttonSize.height)
        catalogModeControl = button
        header.addSubview(button)
    }

    func restoreMountedCatalogModeControl() {
        guard catalogModeControl == nil, commands.isActive, host?.isHiddenOrHasHiddenAncestor == false,
              catalog.search.query.isEmpty, navigation.alphabetAnchor == nil, pinnedItems.folderID == nil,
              let header = mountedCatalogHeader, header.isDescendant(of: browsingDocument),
              catalogScroll.documentView === browsingDocument else { return }
        mountCatalogModeControl(in: header, selected: preferences.catalogMode)
    }

    func invalidateCatalogModeControl() {
        guard let button = catalogModeControl else { return }
        catalogModeControl = nil
        button.menu?.cancelTracking()
        button.removeFromSuperview()
    }
}

@MainActor
final class AppsCatalogPreparation {
    private let catalog: AppsCatalogPresentation
    private let commands: AppsMenuCommands
    private let controls: AppsCatalogContent
    private let navigation: AppsCatalogNavigation
    private let sections: AppsCatalogSections
    private var allLayouts: [AppsMenuCatalogMode: AppsAlphabeticalLayout] = [:]
    private var viewModePreparation: Task<Void, Never>?

    private var catalogWidth: CGFloat?
    private(set) var pinnedLayout: PinnedLayout?
    private var pinnedContent: CatalogContent?
    private var allContents: [AppsMenuCatalogMode: CatalogContent] = [:]

    init(catalog: AppsCatalogPresentation, commands: AppsMenuCommands, controls: AppsCatalogContent,
         navigation: AppsCatalogNavigation, sections: AppsCatalogSections) {
        self.catalog = catalog
        self.commands = commands
        self.controls = controls
        self.navigation = navigation
        self.sections = sections
    }

    #if DESKMOTE_TEST
    var preparedModes: Set<AppsMenuCatalogMode> { Set(allContents.keys).union(allLayouts.keys) }
    #endif

    func layout(for mode: AppsMenuCatalogMode) -> AppsAlphabeticalLayout? { allLayouts[mode] }

    func replace(with snapshot: AppsMenuCatalog) {
        cancelPreparation()
        catalog.replace(with: snapshot)
        clear()
    }

    func updateWidth(_ width: CGFloat) -> Bool {
        guard catalogWidth != width else { return false }
        cancelPreparation()
        catalogWidth = width
        clear()
        return true
    }

    private func clear() {
        pinnedContent = nil
        allContents.removeAll()
        allLayouts.removeAll()
    }

    func alphabetIndex() -> CatalogContent {
        controls.buildContent(using: sections.buildAlphabetIndex)
    }

    func content(for mode: AppsMenuCatalogMode, pins layout: PinnedLayout) -> (CatalogContent, CatalogContent) {
        if pinnedLayout != layout {
            pinnedLayout = layout
            pinnedContent = nil
        }
        let cacheable = navigation.category == nil && catalog.snapshot?.all != nil
        let cachedAll = cacheable ? allContents[mode] : nil
        let pinned = pinnedContent ?? controls.buildContent(using: sections.buildPinned)
        pinnedContent = pinned
        let header = cachedAll ?? buildMode(mode)
        if cacheable { allContents[mode] = header }
        return (pinned, header)
    }

    private func buildMode(_ mode: AppsMenuCatalogMode) -> CatalogContent {
        controls.buildContent { document in
            sections.buildAll(in: document, mode: mode) { applications, top in
                let layout = allLayouts[mode] ?? controls.geometry.alphabeticalLayout(
                    applications, grid: mode == .grid, top: top)
                allLayouts[mode] = layout
                return layout.height
            }
        }
    }

    func prepareViewModes() {
        guard commands.isActive, catalog.snapshot?.all != nil, navigation.category == nil, viewModePreparation == nil,
              allContents.count < AppsMenuCatalogMode.allCases.count else { return }
        viewModePreparation = Task(priority: .utility) { [weak self] in
            for mode in AppsMenuCatalogMode.allCases {
                await Task.yield()
                guard let self, !Task.isCancelled else { return }
                if navigation.category == nil, allContents[mode] == nil {
                    allContents[mode] = buildMode(mode)
                }
            }
            self?.viewModePreparation = nil
        }
    }

    func cancelPreparation() {
        viewModePreparation?.cancel()
        viewModePreparation = nil
    }

    isolated deinit { viewModePreparation?.cancel() }
}

@MainActor
final class AppsCatalogBrowser {
    private let browsingDocument: AppsMenuCanvas
    private let catalog: AppsCatalogPresentation
    private let catalogScroll: AppsMenuScrollView
    private let controls: AppsCatalogContent
    private let footer: AppsRunningFooter
    private let motion: AppsCatalogMotion
    private let navigation: AppsCatalogNavigation
    private let picker: AppsCatalogModePicker
    private let pinnedItems: AppsPinnedItems
    private let reorder: AppsPinDrag
    private let preparation: AppsCatalogPreparation
    private let preferences: AppsMenuPreferences
    private let surface: AppsMenuCanvas
    private let viewport: AppsCatalogViewport

    init(browsingDocument: AppsMenuCanvas, catalog: AppsCatalogPresentation, catalogScroll: AppsMenuScrollView,
         controls: AppsCatalogContent, footer: AppsRunningFooter,
         motion: AppsCatalogMotion, navigation: AppsCatalogNavigation, picker: AppsCatalogModePicker,
         pinnedItems: AppsPinnedItems, reorder: AppsPinDrag, preparation: AppsCatalogPreparation, preferences: AppsMenuPreferences,
         surface: AppsMenuCanvas, viewport: AppsCatalogViewport) {
        self.browsingDocument = browsingDocument
        self.catalog = catalog
        self.catalogScroll = catalogScroll
        self.controls = controls
        self.footer = footer
        self.motion = motion
        self.navigation = navigation
        self.picker = picker
        self.pinnedItems = pinnedItems
        self.reorder = reorder
        self.preparation = preparation
        self.preferences = preferences
        self.surface = surface
        self.viewport = viewport
    }

    private weak var displayedPinned: AppsMenuCanvas?

    private(set) var displayedMode: AppsMenuCatalogMode?

    func applyCatalog(_ snapshot: AppsMenuCatalog) {
        picker.invalidateCatalogModeControl()
        preparation.replace(with: snapshot)
        viewport.allViewport.clear()
    }

    func rebuildCatalog(position: CGPoint? = nil, reveal identifier: String? = nil,
                                transition: CatalogTransition = .none) {
        picker.detach()
        let batchClip = viewport.beginUpdate()
        let previousPins = transition == .pinned || transition == .expand ? controls.pinButtons : [:]
        var transitionedPins: [UUID: AppsMenuButton]?
        defer {
            if batchClip { viewport.endUpdate() }
            if let transitionedPins {
                motion.animatePinnedTiles(previous: previousPins, current: transitionedPins, animateRemoval: transition == .pinned)
            }
        }
        reorder.resetPinDrag()
        let scrollPosition = position ?? catalogScroll.contentView.bounds.origin
        let height = catalog.search.query.isEmpty ? footer.frame.minY : surface.bounds.height
        let hidesFooter = !catalog.search.query.isEmpty
        if footer.isHidden != hidesFooter {
            footer.isHidden = hidesFooter
            if hidesFooter { footer.cancelAnimations(settle: true) }
        }
        let scrollFrame = CGRect(x: 0, y: AppsMenuView.searchBottom, width: surface.bounds.width,
                                 height: max(0, height - AppsMenuView.searchBottom))
        if catalogScroll.frame != scrollFrame { catalogScroll.frame = scrollFrame }
        let width = surface.bounds.width
        if preparation.updateWidth(width) { viewport.allViewport.clear() }
        if catalog.search.query.isEmpty { viewport.search.clear() }
        if catalog.search.query.isEmpty, navigation.alphabetAnchor != nil {
            let content = preparation.alphabetIndex()
            controls.showIndex(content)
            setAppsDocument(content.document, height: content.height + 12, in: catalogScroll, position: scrollPosition)
            if transition == .content { motion.animateEntry(content.document) }
        } else if catalog.search.query.isEmpty {
            let mode = preferences.catalogMode
            displayedMode = mode
            let (pinned, header) = preparation.content(for: mode, pins: pinnedItems.layout)
            let all: CatalogContent
            if preparation.layout(for: mode) != nil {
                viewport.allViewport.showHeader(header.document)
                all = CatalogContent(document: viewport.allViewport.document, height: header.height,
                                     buttons: header.buttons, pinButtons: [:])
            } else {
                all = header
            }
            if displayedPinned !== pinned.document {
                displayedPinned?.removeFromSuperview()
                browsingDocument.addSubview(pinned.document)
                displayedPinned = pinned.document
            }
            viewport.mount(all.document)
            let pinnedFrame = CGRect(x: 0, y: 0, width: width, height: pinned.height)
            let allFrame = CGRect(x: 0, y: pinned.height, width: width, height: all.height)
            if pinned.document.frame != pinnedFrame { pinned.document.frame = pinnedFrame }
            if all.document.frame != allFrame { all.document.frame = allFrame }
            if all.document === viewport.allViewport.document {
                let headerFrame = CGRect(x: 0, y: 0, width: width, height: 84)
                if header.document.frame != headerFrame { header.document.frame = headerFrame }
            }
            controls.show(pinned, with: all)
            setAppsDocument(browsingDocument, height: pinned.height + all.height + 12, in: catalogScroll, position: scrollPosition)
            picker.attach(to: header.document)
            if transition == .pinned || transition == .expand {
                transitionedPins = pinned.pinButtons
            } else if transition == .content {
                motion.animateEntry(all.document)
            }
        } else {
            viewport.search.update(position: scrollPosition)
            if transition == .content { motion.animateEntry(viewport.search.document) }
        }
        if let identifier, pinnedItems.folderID == nil {
            if let frame = viewport.alphabeticalFrameInBrowsingDocument(identifier) {
                browsingDocument.scrollToVisible(frame)
            } else if let control = catalogControl(withIdentifier: identifier) {
                control.scrollToVisible(control.bounds)
            }
        }
        preparation.prepareViewModes()
    }

    private func catalogControl(withIdentifier identifier: String) -> NSView? {
        if identifier == "mode" { return picker.catalogModeControl }
        return controls.catalogButtons.first { $0.identifier?.rawValue == identifier }
    }

}

private extension AppsMenuCatalogMode {
    var title: String {
        switch self {
        case .list: String(localized: "List", table: "Apps")
        case .grid: String(localized: "Grid", table: "Apps")
        case .category: String(localized: "Category", table: "Apps")
        }
    }
}
