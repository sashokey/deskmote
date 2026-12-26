import AppKit

@MainActor
final class AppsAllViewport {
    typealias Item = AppsAlphabeticalLayout.Item

    private struct Binding {
        let item: Item
        let button: AppsMenuButton
    }

    private final class ContextMenuBinding {
        let role: Item.Role

        init(role: Item.Role) {
            self.role = role
        }
    }

    let document = AppsAllDocument()
    private var mounted: [NSUserInterfaceItemIdentifier: Binding] = [:]
    private var ordered: [Binding] = []
    private var parked: [Item.Kind: [Binding]] = [:]
    private var contextMenuBindings: [NSUserInterfaceItemIdentifier: ContextMenuBinding] = [:]
    private var accessibilityItems: [NSUserInterfaceItemIdentifier: AppsAlphabeticalAccessibilityItem] = [:]
    private weak var header: AppsMenuCanvas?

    func showHeader(_ current: AppsMenuCanvas) {
        guard header !== current else { return }
        header?.removeFromSuperview()
        document.addSubview(current, positioned: .below, relativeTo: nil)
        header = current
    }

    func button(for identifier: NSUserInterfaceItemIdentifier) -> AppsMenuButton? {
        mounted[identifier]?.button
    }

    func retainContextMenuBinding(for item: Item) -> () -> Bool {
        let identifier = item.identifier
        let binding = contextMenuBindings[identifier] ?? ContextMenuBinding(role: item.role)
        contextMenuBindings[identifier] = binding
        return { [weak self] in self?.contextMenuBindings[identifier] === binding }
    }

    func clearAccessibilityItems() {
        accessibilityItems.removeAll(keepingCapacity: true)
    }

    func accessibilityChildren(
        for layout: AppsAlphabeticalLayout, requiresCurrentBinding: Bool = false,
        perform: @escaping (Item, AppsAlphabeticalAccessibilityItem.Action) -> Bool
    ) -> [any NSAccessibilityProtocol] {
        var children: [any NSAccessibilityProtocol] = header?.subviews ?? []
        var current: [NSUserInterfaceItemIdentifier: AppsAlphabeticalAccessibilityItem] = [:]
        for item in layout.items {
            let element: AppsAlphabeticalAccessibilityItem
            if let previous = accessibilityItems[item.identifier], previous.target == item.role.target {
                element = previous
                element.setAccessibilityFrameInParentSpace(item.frame)
            } else {
                element = AppsAlphabeticalAccessibilityItem(item: item, parent: document) { [weak self] element, action in
                    guard !requiresCurrentBinding || self?.accessibilityItems[item.identifier] === element else {
                        return false
                    }
                    return perform(item, action)
                }
            }
            current[item.identifier] = element
            children.append(element)
        }
        accessibilityItems = current
        return children
    }

    func apply(_ layout: AppsAlphabeticalLayout, visibleRect: CGRect, reuseMatchingTargets: Bool = false,
               resize: ((AppsMenuButton) -> Void)? = nil,
               bind: (Item, AppsMenuButton?) -> AppsMenuButton) -> [AppsMenuButton] {
        let visible = layout.items(intersecting: visibleRect)
        let wanted = Dictionary(visible.map { ($0.identifier, $0.role.kind) },
                                uniquingKeysWith: { first, _ in first })
        for binding in ordered where wanted[binding.item.identifier] != binding.item.role.kind {
            mounted[binding.item.identifier] = nil
            binding.button.removeFromSuperview()
            parked[binding.item.role.kind, default: []].append(binding)
        }
        var next: [Binding] = []
        next.reserveCapacity(visible.count)
        for item in visible {
            let old = mounted[item.identifier] ?? takeParked(for: item, matchingTarget: reuseMatchingTargets)
            let button: AppsMenuButton
            if let old, old.item.role == item.role, old.item.frame.size == item.frame.size || resize != nil {
                button = old.button
                if button.frame != item.frame { button.frame = item.frame }
                if old.item.frame.size != item.frame.size { resize?(button) }
            } else {
                button = bind(item, old?.button)
            }
            if button.parentView == nil { document.addSubview(button) }
            let binding = Binding(item: item, button: button)
            mounted[item.identifier] = binding
            next.append(binding)
        }
        ordered = next
        for kind in parked.keys {
            if let count = parked[kind]?.count, count > 72 { parked[kind]?.removeFirst(count - 72) }
        }
        return next.map(\.button)
    }

    func discardChangedBindings(in layout: AppsAlphabeticalLayout) {
        func hasChanged(_ binding: Binding) -> Bool {
            layout.item(for: binding.item.identifier)?.role != binding.item.role
        }
        for binding in ordered where hasChanged(binding) {
            mounted[binding.item.identifier] = nil
            binding.button.retireCatalogBinding()
            binding.button.removeFromSuperview()
        }
        ordered.removeAll(where: hasChanged)
        for kind in parked.keys {
            parked[kind]?.removeAll(where: hasChanged)
        }
        contextMenuBindings = contextMenuBindings.filter { identifier, binding in
            layout.item(for: identifier)?.role == binding.role
        }
        accessibilityItems = accessibilityItems.filter { identifier, element in
            layout.item(for: identifier)?.role.target == element.target
        }
    }

    func clear() {
        for binding in ordered { binding.button.removeFromSuperview() }
        ordered.removeAll(keepingCapacity: true)
        mounted.removeAll(keepingCapacity: true)
        parked.removeAll(keepingCapacity: true)
        contextMenuBindings.removeAll(keepingCapacity: true)
        header?.removeFromSuperview()
        header = nil
    }

    private func takeParked(for item: Item, matchingTarget: Bool) -> Binding? {
        let kind = item.role.kind
        guard let bindings = parked[kind], !bindings.isEmpty else { return nil }
        let matched = bindings.firstIndex {
            $0.item.identifier == item.identifier && (!matchingTarget || $0.item.role == item.role)
        }
        if matchingTarget, matched == nil { return nil }
        let index = matched ?? 0
        return parked[kind]?.remove(at: index)
    }
}

@MainActor
private struct AppsCatalogAccessibility {
    let catalogScroll: AppsMenuScrollView

    func reveal(_ frame: CGRect) {
        let clip = catalogScroll.documentVisibleRect
        var position = clip.origin
        if frame.minY < clip.minY {
            position.y = frame.minY
        } else if frame.maxY > clip.maxY {
            position.y = frame.maxY - clip.height
        }
        catalogScroll.scrollContent(to: position)
    }

    func perform(_ action: AppsAlphabeticalAccessibilityItem.Action,
                                                   on button: AppsMenuButton) -> Bool {
        switch action {
        case .focus:
            return true
        case .press:
            guard let action = button.action else { return false }
            return NSApp.sendAction(action, to: button.target, from: button)
        case .contextMenu:
            guard button.attachedWindow?.isVisible == true else { return false }
            return button.accessibilityPerformShowMenu()
        }
    }
}

@MainActor
final class AppsSearchResults {
    private let catalog: AppsCatalogPresentation
    private let catalogScroll: AppsMenuScrollView
    private let commands: AppsMenuCommands
    private let controls: AppsCatalogContent
    private let hover: AppsMenuHover
    private let pinnedItems: AppsPinnedItems
    private let selectionActions: AppsMenuSelection
    private let buttonTransition: TimeInterval
    private let accessibility: AppsCatalogAccessibility
    private let searchViewport = AppsAllViewport()
    private var searchStatusViews: [NSView] = []
    var document: AppsAllDocument { searchViewport.document }

    init(catalog: AppsCatalogPresentation, catalogScroll: AppsMenuScrollView, commands: AppsMenuCommands,
         controls: AppsCatalogContent, hover: AppsMenuHover, pinnedItems: AppsPinnedItems,
         selectionActions: AppsMenuSelection, buttonTransition: TimeInterval) {
        self.catalog = catalog
        self.catalogScroll = catalogScroll
        self.commands = commands
        self.controls = controls
        self.hover = hover
        self.pinnedItems = pinnedItems
        self.selectionActions = selectionActions
        self.buttonTransition = buttonTransition
        accessibility = AppsCatalogAccessibility(catalogScroll: catalogScroll)
    }

    func visibleButtons(in visible: CGRect) -> [AppsMenuButton] {
        activeSearchLayout.map { layout in
            searchViewport.apply(layout, visibleRect: visible, reuseMatchingTargets: true, resize: resizeSearchRow) {
                bindSearchItem($0, reusing: $1)
            }
        } ?? []
    }

    func update(position: CGPoint) {
        let previous = catalog.search.currentPage
        let page = catalog.search.page(in: controls.geometry)
        if previous?.notice != page.notice || previous?.status != page.status || previous?.width != page.width {
            searchStatusViews.forEach { $0.removeFromSuperview() }
            let offset: CGFloat = page.notice == nil ? 0 : 40
            searchStatusViews = [
                page.notice.map { searchStatus($0, at: 12) },
                page.status.map { searchStatus($0, at: 12 + offset) }
            ].compactMap { $0 }
        }
        if previous?.rows != page.rows { searchViewport.discardChangedBindings(in: page.layout) }
        controls.showSearch()
        setAppsDocument(document, height: page.layout.height, in: catalogScroll, position: position)
    }

    private func searchStatus(_ title: String, at y: CGFloat) -> NSView {
        let label = controls.makeLabel(title, size: 12)
        label.textColor = .secondaryLabelColor
        label.frame = CGRect(x: controls.horizontal(63), y: y, width: controls.horizontal(515), height: 22)
        document.addSubview(label)
        return label
    }

    private var activeSearchLayout: AppsAlphabeticalLayout? {
        guard !catalog.search.query.isEmpty, catalogScroll.documentView === document else { return nil }
        return catalog.search.currentPage?.layout
    }

    func openFirstResult(from field: NSSearchField) {
        guard let item = activeSearchLayout?.items.first, case .listApp(let app) = item.role,
              !document.isHiddenOrHasHiddenAncestor else { return }
        if let button = searchViewport.button(for: item.identifier) {
            _ = accessibility.perform(.press, on: button)
        } else {
            selectionActions.launch(app, from: field)
        }
    }

    private func bindSearchItem(_ item: AppsAlphabeticalLayout.Item, reusing old: AppsMenuButton?) -> AppsMenuButton {
        guard case .listApp(let app) = item.role else { preconditionFailure("Search items must represent apps") }
        let button = old ?? AppsMenuButton(title: app.name, buttonTransition: buttonTransition, style: .glassRow) { _ in }
        hover.prepareForReuse(button)
        button.bindCatalogItem(item) { [weak self] control in
            guard let self, self.isCurrentSearchItem(item, control: control) else { return }
            self.selectionActions.launch(app, from: control)
        }
        let revision = button.catalogBindingRevision
        button.contextMenu = { [weak self, weak button] in
            guard let self, let button, button.catalogBindingRevision == revision,
                  self.isCurrentSearchItem(item, control: button) else { return nil }
            let isCurrentBinding = self.searchViewport.retainContextMenuBinding(for: item)
            return self.pinnedItems.menus.appMenu(for: app) { [weak self] in
                guard let self, self.commands.isActive, self.activeSearchLayout != nil else { return false }
                return isCurrentBinding()
            }
        }
        controls.configureAppRow(button, for: app)
        hover.attachHover(to: button)
        return button
    }

    private func isCurrentSearchItem(_ item: AppsAlphabeticalLayout.Item, control: AppsMenuButton) -> Bool {
        commands.isActive && activeSearchLayout?.item(for: item.identifier)?.role == item.role &&
            searchViewport.button(for: item.identifier) === control && control.parentView === document
    }

    private func resizeSearchRow(_ button: AppsMenuButton) {
        for child in button.subviews {
            if child is NSTextField { child.frame = controls.appRowTitleFrame(width: button.frame.width) }
            if child is AppsMenuListIconView { child.frame.origin.x = controls.horizontal(6) }
        }
    }

    func accessibilityChildren() -> [any NSAccessibilityProtocol]? {
        guard let layout = activeSearchLayout else { return nil }
        let status: [any NSAccessibilityProtocol] = searchStatusViews
        return status + searchViewport.accessibilityChildren(for: layout, requiresCurrentBinding: true) { [weak self] item, action in
            guard let self, self.commands.isActive, self.pinnedItems.folderID == nil,
                  let current = self.activeSearchLayout?.item(for: item.identifier), current.role == item.role else { return false }
            self.accessibility.reveal(current.frame)
            guard let button = self.searchViewport.button(for: item.identifier) else { return false }
            return self.accessibility.perform(action, on: button)
        }
    }

    func clear() {
        guard catalog.search.currentPage != nil else { return }
        searchViewport.clear()
        searchViewport.clearAccessibilityItems()
        catalog.search.clearSearch()
        searchStatusViews.forEach { $0.removeFromSuperview() }
        searchStatusViews.removeAll()
    }
}

@MainActor
final class AppsCatalogViewport {
    let search: AppsSearchResults
    private let accessibility: AppsCatalogAccessibility
    private let browsingDocument: AppsMenuCanvas
    private let buttonTransition: TimeInterval
    private let catalog: AppsCatalogPresentation
    private let catalogScroll: AppsMenuScrollView
    private let commands: AppsMenuCommands
    private let controls: AppsCatalogContent
    private let hover: AppsMenuHover
    private let navigation: AppsCatalogNavigation
    private let pinnedItems: AppsPinnedItems
    private let preparation: AppsCatalogPreparation
    private let selectionActions: AppsMenuSelection
    private let preferences: AppsMenuPreferences

    init(browsingDocument: AppsMenuCanvas, buttonTransition: TimeInterval, catalog: AppsCatalogPresentation,
         catalogScroll: AppsMenuScrollView, commands: AppsMenuCommands, controls: AppsCatalogContent,
         hover: AppsMenuHover, navigation: AppsCatalogNavigation, pinnedItems: AppsPinnedItems,
         preparation: AppsCatalogPreparation, selectionActions: AppsMenuSelection, preferences: AppsMenuPreferences) {
        self.browsingDocument = browsingDocument
        self.buttonTransition = buttonTransition
        self.catalog = catalog
        self.catalogScroll = catalogScroll
        self.commands = commands
        self.controls = controls
        self.hover = hover
        self.navigation = navigation
        self.pinnedItems = pinnedItems
        self.preparation = preparation
        self.selectionActions = selectionActions
        self.preferences = preferences
        accessibility = AppsCatalogAccessibility(catalogScroll: catalogScroll)
        search = AppsSearchResults(catalog: catalog, catalogScroll: catalogScroll, commands: commands,
                                   controls: controls, hover: hover, pinnedItems: pinnedItems,
                                   selectionActions: selectionActions, buttonTransition: buttonTransition)
    }

    #if DESKMOTE_TEST
    private(set) var catalogClipReconciliationCount = 0
    #endif

    let allViewport = AppsAllViewport()
    private var defersCatalogClipUpdates = false
    private(set) weak var displayedAll: AppsMenuCanvas?

    func connect() {
        allViewport.document.setAccessibilityElement(true)
        allViewport.document.setAccessibilityRole(.group)
        allViewport.document.catalogAccessibilityChildren = { [weak self] in
            self?.alphabeticalAccessibilityChildren()
        }
        search.document.setAccessibilityElement(true)
        search.document.setAccessibilityRole(.group)
        search.document.catalogAccessibilityChildren = { [weak self] in
            self?.search.accessibilityChildren()
        }
        catalogScroll.onClipChanged = { [weak self] in self?.reconcileCatalogClip() }
        catalogScroll.onWheel = { [weak self] event in self?.hover.refreshHoverForWheel(event) }
    }

    func mount(_ document: AppsMenuCanvas) {
        guard displayedAll !== document else { return }
        displayedAll?.removeFromSuperview()
        browsingDocument.addSubview(document)
        displayedAll = document
    }

    func alphabeticalFrameInBrowsingDocument(_ identifier: String) -> CGRect? {
        guard catalog.search.query.isEmpty, navigation.alphabetAnchor == nil, navigation.category == nil, let displayedAll,
              let layout = preparation.layout(for: preferences.catalogMode),
              let frame = layout.frame(for: NSUserInterfaceItemIdentifier(identifier)) else { return nil }
        return displayedAll.convert(frame, to: browsingDocument)
    }

    private var activeAlphabeticalLayout: AppsAlphabeticalLayout? {
        guard catalogScroll.documentView === browsingDocument, displayedAll === allViewport.document else { return nil }
        return preparation.layout(for: preferences.catalogMode)
    }

    private func bindAlphabeticalItem(_ item: AppsAlphabeticalLayout.Item, reusing old: AppsMenuButton?) -> AppsMenuButton {
        let button = old ?? AppsMenuButton(title: item.role.label, buttonTransition: buttonTransition, style: .glassRow) { _ in }
        hover.prepareForReuse(button)
        button.bindCatalogItem(item) { [weak self] button in
            guard let self, commands.isActive, activeAlphabeticalLayout != nil,
                  button.parentView === allViewport.document, button.identifier == item.identifier else { return }
            switch item.role {
            case .section(let letter): navigation.openAlphabet(at: letter)
            case .listApp(let app), .gridApp(let app): selectionActions.launch(app, from: button)
            }
        }
        let revision = button.catalogBindingRevision
        let isCurrent = { [weak self, weak button] in
            guard let self, let button else { return false }
            return commands.isActive && activeAlphabeticalLayout != nil &&
                button.catalogBindingRevision == revision && button.parentView === allViewport.document
        }
        switch item.role {
        case .section(let letter):
            let heading = controls.makeLabel(letter, size: 13)
            heading.frame = CGRect(x: controls.horizontal(12), y: 10, width: 42, height: 19)
            heading.setAccessibilityElement(false)
            button.addSubview(heading)
        case .listApp(let app):
            controls.configureAppRow(button, for: app)
            button.contextMenu = { [weak self] in
                guard isCurrent() else { return nil }
                return self?.pinnedItems.menus.appMenu(for: app, isCurrent: isCurrent)
            }
        case .gridApp(let app):
            controls.configureTile(button, name: app.name, apps: [app])
            button.contextMenu = { [weak self] in
                guard isCurrent() else { return nil }
                return self?.pinnedItems.menus.appMenu(for: app, isCurrent: isCurrent)
            }
        }
        if old == nil { hover.attachHover(to: button) }
        return button
    }

    func alphabeticalAccessibilityChildren() -> [any NSAccessibilityProtocol]? {
        guard let layout = activeAlphabeticalLayout else { return nil }
        let revision = commands.revision
        return allViewport.accessibilityChildren(for: layout) { [weak self] item, action in
            guard let self, commands.revision == revision else { return false }
            return performAlphabeticalAccessibilityAction(item, action: action)
        }
    }

    private func performAlphabeticalAccessibilityAction(
        _ item: AppsAlphabeticalLayout.Item, action: AppsAlphabeticalAccessibilityItem.Action
    ) -> Bool {
        guard commands.isActive, pinnedItems.folderID == nil,
              activeAlphabeticalLayout?.item(for: item.identifier)?.role.target == item.role.target,
              let frame = alphabeticalFrameInBrowsingDocument(item.identifier.rawValue) else { return false }
        accessibility.reveal(frame)
        guard let button = allViewport.button(for: item.identifier) else { return false }
        return accessibility.perform(action, on: button)
    }

    func reconcileCatalogClip() {
        guard !defersCatalogClipUpdates else { return }
        #if DESKMOTE_TEST
        catalogClipReconciliationCount += 1
        #endif
        renderVisibleCatalogButtons()
        hover.refreshHover()
    }

    func renderVisibleCatalogButtons() {
        guard let document = catalogScroll.documentView else { return }
        let visible = catalogScroll.documentVisibleRect.insetBy(dx: 0, dy: -84)
        let alphabetical = activeAlphabeticalLayout.map { layout in
            allViewport.apply(layout, visibleRect: allViewport.document.convert(visible, from: document),
                              bind: { bindAlphabeticalItem($0, reusing: $1) })
        } ?? []
        let matches = search.visibleButtons(in: visible)
        for button in controls.catalogButtons + alphabetical + matches where button.pendingContent != nil {
            guard let parent = button.parentView, parent === document || parent.isDescendant(of: document),
                  parent.convert(button.frame, to: document).intersects(visible) else { continue }
            button.renderPendingContent()
        }
    }

    func beginUpdate() -> Bool {
        guard !defersCatalogClipUpdates else { return false }
        defersCatalogClipUpdates = true
        return true
    }

    func endUpdate() {
        defersCatalogClipUpdates = false
        reconcileCatalogClip()
    }
}

@MainActor
func setAppsDocument(_ document: NSView, height: CGFloat, in scroller: AppsMenuScrollView, position: CGPoint) {
    let frame = CGRect(x: 0, y: 0, width: scroller.frame.width, height: max(height, scroller.frame.height))
    let scrollable = height > scroller.frame.height
    if document.frame != frame { document.frame = frame }
    if scroller.hasVerticalScroller != scrollable { scroller.hasVerticalScroller = scrollable }
    if scroller.documentView !== document { scroller.documentView = document }
    scroller.scrollContent(to: position)
}
