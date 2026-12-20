import AppKit

@MainActor
final class AppsCatalogContent {
    private let buttonTransition: TimeInterval
    private let hover: AppsMenuHover
    private let icons: AppsMenuIcons
    private let pinnedItems: AppsPinnedItems
    private let selectionActions: AppsMenuSelection
    private let surface: AppsMenuCanvas

    init(buttonTransition: TimeInterval, hover: AppsMenuHover, icons: AppsMenuIcons, pinnedItems: AppsPinnedItems,
         selectionActions: AppsMenuSelection, surface: AppsMenuCanvas) {
        self.buttonTransition = buttonTransition
        self.hover = hover
        self.icons = icons
        self.pinnedItems = pinnedItems
        self.selectionActions = selectionActions
        self.surface = surface
    }

    private(set) var catalogButtons: [AppsMenuButton] = []
    private(set) var pinButtons: [UUID: AppsMenuButton] = [:]

    var geometry: AppsCatalogGeometry { AppsCatalogGeometry(width: surface.bounds.width) }

    func horizontal(_ value: CGFloat) -> CGFloat {
        geometry.horizontal(value)
    }

    func buildContent(using build: (AppsMenuCanvas) -> CGFloat) -> CatalogContent {
        let document = AppsMenuCanvas()
        let currentButtons = catalogButtons
        let currentPins = pinButtons
        defer {
            catalogButtons = currentButtons
            pinButtons = currentPins
        }
        catalogButtons.removeAll()
        pinButtons.removeAll()
        let height = build(document)
        return CatalogContent(document: document, height: height, buttons: catalogButtons, pinButtons: pinButtons)
    }

    func appRowTitleFrame(width: CGFloat) -> CGRect {
        let x = max(33, horizontal(45))
        return CGRect(x: x, y: 11, width: max(0, width - x - 6), height: 18)
    }

    func makeAppRow(_ app: AppsMenuApplication, frame: CGRect,
                            activate: ((AppsMenuButton) -> Void)? = nil) -> AppsMenuButton {
        let button = AppsMenuButton(title: app.name, buttonTransition: buttonTransition, style: .glassRow, action: activate ?? { [weak self] control in
            self?.selectionActions.launch(app, from: control)
        })
        button.identifier = AppsCatalogGeometry.applicationIdentifier(app)
        button.contextMenu = { [weak self] in self?.pinnedItems.menus.appMenu(for: app) }
        button.frame = frame
        configureAppRow(button, for: app)
        return button
    }

    func configureAppRow(_ button: AppsMenuButton, for app: AppsMenuApplication) {
        let revision = button.catalogBindingRevision
        button.pendingContent = { [weak self] button in
            guard let self else { return }
            let icon = AppsMenuListIconView(frame: CGRect(x: horizontal(6), y: 8, width: 24, height: 24),
                                           artworkSize: AppsCatalogGeometry.tileIconSize)
            icon.setAccessibilityElement(false)
            button.addSubview(icon)
            icons.queue.requestIcon(at: app.url) { [weak icon, weak button] artwork in
                guard button?.catalogBindingRevision == revision else { return }
                icon?.artwork = artwork
            }
            let text = makeLabel(app.name, size: 12, weight: .medium)
            text.frame = appRowTitleFrame(width: button.frame.width)
            text.setAccessibilityElement(false)
            button.addSubview(text)
        }
    }

    func addHeading(_ title: String, y: CGFloat, to view: NSView) {
        let label = makeLabel(title, size: 13, weight: .semibold)
        label.frame = CGRect(x: horizontal(62), y: y, width: horizontal(175), height: 22)
        view.addSubview(label)
    }

    func addStatus(_ title: String, at y: CGFloat, to view: NSView) -> CGFloat {
        let label = makeLabel(title, size: 12)
        label.textColor = .secondaryLabelColor
        label.frame = CGRect(x: horizontal(63), y: y, width: horizontal(515), height: 22)
        view.addSubview(label)
        return y + 30
    }

    func addCatalogControl(_ title: String, icon: String, y: CGFloat, id: String,
                                   in view: NSView, backStyle: Bool = false, weight: NSFont.Weight = .regular,
                                   leftPlacement: (x: CGFloat, width: CGFloat)? = nil,
                                   action: @escaping (AppsMenuButton) -> Void) -> AppsMenuButton {
        let button = AppsMenuButton(title: title, buttonTransition: buttonTransition, action: action)
        button.identifier = NSUserInterfaceItemIdentifier(id)
        let fontSize: CGFloat = backStyle ? 13 : 12
        let label = makeLabel(title, size: fontSize, weight: weight)
        let font = NSFont.systemFont(ofSize: fontSize, weight: weight)
        let text = (title as NSString).size(withAttributes: [.font: font])
        let padding: CGFloat = 8
        let spacing: CGFloat = backStyle ? 8 : 6
        let iconSize: CGFloat = backStyle ? 10 : 9
        let overhead = 2 * padding + spacing + iconSize
        let width = leftPlacement?.width ?? max(backStyle ? 64 : 86, min(horizontal(235), ceil(text.width) + overhead))
        let height: CGFloat = backStyle ? 26 : 22
        let captionWidth = max(0, min(ceil(text.width), width - overhead))
        let captionHeight = ceil(text.height)
        let leading = (width - captionWidth - spacing - iconSize) / 2
        let x = leftPlacement?.x ?? horizontal(backStyle ? 565 : 584) - width
        button.frame = CGRect(x: x, y: y - height / 2, width: width, height: height)
        let captionX = backStyle ? leading + iconSize + spacing : leading
        let caption = CGRect(x: captionX, y: (height - captionHeight) / 2, width: captionWidth, height: captionHeight)
        label.frame = label.frame(forAlignmentRect: caption)
        label.setAccessibilityElement(false)
        button.addSubview(label)
        let iconX = backStyle ? leading : caption.maxX + spacing
        let image = icons.addIcon(menuSymbol(icon, size: iconSize),
                            at: CGRect(x: iconX, y: (height - iconSize) / 2, width: iconSize, height: iconSize),
                            to: button)
        if backStyle { image.contentTintColor = label.textColor }
        register(button, in: view)
        return button
    }

    @discardableResult
    func addFolderTile(_ app: AppsMenuApplication, x: CGFloat, top: CGFloat, pitch: CGFloat,
                               in view: NSView) -> AppsMenuButton {
        let button = addTile(name: app.name, apps: [app], isFolder: false, x: x, top: top,
                             pitch: pitch, in: view, folder: true) { [weak self] control in
            self?.selectionActions.launchPinned(app, from: control)
        }
        button.identifier = NSUserInterfaceItemIdentifier("folder-app-" + app.id)
        button.contextMenu = { [weak self] in self?.pinnedItems.menus.appMenu(for: app) }
        return button
    }

    func addTile(name: String, apps: [AppsMenuApplication], isFolder: Bool, x: CGFloat, top: CGFloat,
                         pitch: CGFloat, in view: NSView, folder: Bool = false, pinned: Bool = false,
                         action: @escaping (AppsMenuButton) -> Void) -> AppsMenuButton {
        let width = max(1, pitch - (pinned ? 0 : 2))
        let topPadding: CGFloat = pinned ? 5 : 0
        let button = AppsMenuButton(title: name, buttonTransition: buttonTransition, style: pinned ? .pinned : .glassRow, action: action)
        button.frame = CGRect(x: x - width / 2, y: top - 7 - topPadding, width: width, height: 79 + topPadding)
        configureTile(button, name: name, apps: apps, isFolder: isFolder, folder: folder, pinned: pinned)
        register(button, in: view, folder: folder)
        return button
    }

    func configureTile(_ button: AppsMenuButton, name: String, apps: [AppsMenuApplication],
                               isFolder: Bool = false, folder: Bool = false, pinned: Bool = false) {
        let width = button.frame.width
        let topPadding: CGFloat = pinned ? 5 : 0
        let artworkSize = isFolder ? 32 : min(AppsCatalogGeometry.tileIconSize, width)
        let artwork = CGRect(x: (width - artworkSize) / 2, y: (isFolder ? 7 : 4) + topPadding,
                             width: artworkSize, height: artworkSize)
        if pinned { button.pinArtwork = artwork }
        let renderArtwork: (AppsMenuButton) -> Void = { [weak self] button in
            guard let self else { return }
            if isFolder {
                let preview = AppsMenuBox(radius: 8, fill: .white.withAlphaComponent(0.14))
                preview.frame = artwork
                button.addSubview(preview)
                for (index, app) in apps.prefix(4).enumerated() {
                    let x = preview.frame.minX + 3 + CGFloat(index % 2) * 13
                    let y = preview.frame.minY + 3 + CGFloat(index / 2) * 13
                    icons.addFileIcon(app.url, at: CGRect(x: x, y: y, width: 13, height: 13), to: button)
                }
            } else if let app = apps.first {
                icons.addFileIcon(app.url, at: artwork, to: button)
            }
        }
        if folder { renderArtwork(button) } else { button.pendingContent = renderArtwork }
        let label = makeLabel(name, size: folder ? 11 : 11.5, alignment: .center)
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.allowsExpansionToolTips = true
        label.frame = CGRect(x: 1, y: 46.5 + topPadding, width: max(0, width - 2), height: 29)
        label.setAccessibilityElement(false)
        button.addSubview(label)
    }

    func register(_ button: AppsMenuButton, in view: NSView, folder: Bool = false) {
        view.addSubview(button)
        hover.attachHover(to: button)
        if !folder { catalogButtons.append(button) }
    }

    func makeLabel(_ title: String, size: CGFloat, weight: NSFont.Weight = .regular,
                   alignment: NSTextAlignment = .left) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = .labelColor
        label.alignment = alignment
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        return label
    }

    func menuSymbol(_ name: String, size: CGFloat) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
    }
    func show(_ content: CatalogContent, with all: CatalogContent) {
        catalogButtons = content.buttons + all.buttons
        pinButtons = content.pinButtons
    }

    func showIndex(_ content: CatalogContent) { catalogButtons = content.buttons }
    func showSearch() { catalogButtons.removeAll(keepingCapacity: true) }
    func bindPin(_ button: AppsMenuButton, id: UUID) { pinButtons[id] = button }
}

@MainActor
final class AppsCatalogSections {
    private let buttonTransition: TimeInterval
    private let catalog: AppsCatalogPresentation
    private let controls: AppsCatalogContent
    private let icons: AppsMenuIcons
    private let navigation: AppsCatalogNavigation
    private let pinnedItems: AppsPinnedItems
    private let reorder: AppsPinDrag
    private let selectionActions: AppsMenuSelection
    private let preferences: AppsMenuPreferences
    private let surface: AppsMenuCanvas

    init(buttonTransition: TimeInterval, catalog: AppsCatalogPresentation, controls: AppsCatalogContent,
         icons: AppsMenuIcons, navigation: AppsCatalogNavigation, pinnedItems: AppsPinnedItems,
         reorder: AppsPinDrag, selectionActions: AppsMenuSelection, preferences: AppsMenuPreferences, surface: AppsMenuCanvas) {
        self.buttonTransition = buttonTransition
        self.catalog = catalog
        self.controls = controls
        self.icons = icons
        self.navigation = navigation
        self.pinnedItems = pinnedItems
        self.reorder = reorder
        self.selectionActions = selectionActions
        self.preferences = preferences
        self.surface = surface
    }

    func buildPinned(in document: AppsMenuCanvas) -> CGFloat {
        controls.addHeading(String(localized: "Pinned", table: "Apps"), y: 31, to: document)
        let section = pinnedItems.section
        if section.canExpand {
            let expanded = preferences.expanded
            let title = expanded ? String(localized: "Show less", table: "Apps") : String(localized: "Show all", table: "Apps")
            let button = controls.addCatalogControl(title, icon: expanded ? "chevron.up" : "chevron.down", y: 39,
                                            id: "expand", in: document) { [weak self] _ in
                self?.pinnedItems.toggleExpansion()
            }
            button.toolTip = title
        }
        for (index, entry) in section.tiles.enumerated() {
            let pin = entry.pin
            let apps = entry.apps
            let x = controls.horizontal(81 + CGFloat(index % 6) * 96)
            let y = 76 + CGFloat(index / 6) * AppsCatalogGeometry.tilePitch
            let button = controls.addTile(name: pin.name == nil ? apps[0].name : pinnedItems.displayName(for: pin),
                                 apps: apps, isFolder: pin.name != nil, x: x, top: y,
                                 pitch: controls.horizontal(96), in: document, pinned: true) { [weak self] control in
                guard let self, controls.pinButtons[pin.id] === control else { return }
                if pin.name == nil { selectionActions.launchPinned(apps[0], from: control) } else { pinnedItems.openFolder(pin.id) }
            }
            button.identifier = NSUserInterfaceItemIdentifier("pin-\(pin.id)")
            controls.bindPin(button, id: pin.id)
            button.onDrag = { [weak self] start, event, finished in
                self?.reorder.dragPin(pin.id, from: start, event: event, finished: finished)
            }
            button.contextMenu = { [weak self] in
                if pin.name == nil { self?.pinnedItems.menus.appMenu(for: apps[0], topLevelPin: pin.id) }
                else { self?.pinnedItems.menus.folderMenu(pin) }
            }
        }
        return 103 + CGFloat((section.tiles.count + 5) / 6) * AppsCatalogGeometry.tilePitch
    }

    func buildAll(in document: AppsMenuCanvas, mode: AppsMenuCatalogMode,
                  layoutHeight: ([AppsMenuApplication], CGFloat) -> CGFloat) -> CGFloat {
        controls.addHeading(String(localized: "All", table: "Apps"), y: 2, to: document)
        let notice = catalog.notice
        if let notice {
            let height = controls.addStatus(notice, at: 42, to: document)
            if catalog.snapshot?.all?.isEmpty != false { return height }
        }
        guard let applications = catalog.snapshot?.all else {
            return controls.addStatus(String(localized: "Loading apps…", table: "Apps"), at: 42, to: document)
        }
        guard !applications.isEmpty else {
            return controls.addStatus(String(localized: "No apps available", table: "Apps"), at: 42, to: document)
        }
        let noticeOffset: CGFloat = notice == nil ? 0 : 34
        switch mode {
        case .list, .grid:
            return layoutHeight(applications, 44.5 + noticeOffset)
        case .category:
            return buildCategories(applications, top: 34 + noticeOffset, in: document)
        }
    }

    func buildAlphabetIndex(in document: AppsMenuCanvas) -> CGFloat {
        controls.addHeading(String(localized: "All", table: "Apps"), y: 24, to: document)
        _ = controls.addCatalogControl(String(localized: "Back", table: "Apps"), icon: "chevron.left", y: 35, id: "alphabet-back",
                               in: document, backStyle: true) { [weak self] _ in self?.navigation.closeAlphabet() }
        let available = Set((catalog.snapshot?.all ?? []).map(AppsCatalogGeometry.alphabetKey))
        let latin = ["#"] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)
        let letters = latin + available.subtracting(latin).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let columns = 6
        let pitch = min(50, surface.bounds.width / CGFloat(columns + 1))
        let left = (surface.bounds.width - CGFloat(columns) * pitch) / 2
        for (index, letter) in letters.enumerated() {
            let button = AppsMenuButton(title: letter, buttonTransition: buttonTransition) { [weak self] _ in self?.navigation.closeAlphabet(jumpTo: letter) }
            button.identifier = NSUserInterfaceItemIdentifier("jump-\(letter)")
            button.usesNativeContent = true
            button.font = .systemFont(ofSize: 17)
            button.isEnabled = available.contains(letter)
            button.frame = CGRect(x: left + CGFloat(index % columns) * pitch, y: 70 + CGFloat(index / columns) * pitch,
                                  width: pitch, height: pitch)
            controls.register(button, in: document)
        }
        return 84 + CGFloat((letters.count + columns - 1) / columns) * pitch
    }

    private func buildRows(_ apps: [AppsMenuApplication], top: CGFloat, in document: AppsMenuCanvas) -> CGFloat {
        for (index, app) in apps.enumerated() {
            controls.register(controls.makeAppRow(app, frame: controls.geometry.appRowFrame(index: index, top: top)), in: document)
        }
        return top + CGFloat(apps.count) * AppsCatalogGeometry.rowPitch
    }

    private func buildCategories(_ apps: [AppsMenuApplication], top: CGFloat, in document: AppsMenuCanvas) -> CGFloat {
        let groups = Dictionary(grouping: apps) { AppsMenuCategory(key: $0.category) }
        if let category = navigation.category, let group = groups[category] {
            let back = controls.addCatalogControl(category.title, icon: "chevron.left", y: top + 13, id: "category-back",
                                         in: document, backStyle: true, weight: .semibold,
                                         leftPlacement: (controls.horizontal(63), min(190, controls.horizontal(260)))) { [weak self] _ in
                self?.navigation.showCategory(nil)
            }
            back.setAccessibilityLabel(String(localized: "Back", table: "Apps"))
            return buildRows(group, top: top + 43, in: document)
        }
        let categories = AppsMenuCategory.allCases.filter { groups[$0] != nil }
        for (index, group) in categories.enumerated() {
            guard let groupApps = groups[group] else { continue }
            let left = controls.horizontal(66 + CGFloat(index % 3) * 178)
            let y = top + CGFloat(index / 3) * 204
            let size = controls.horizontal(154)
            let categoryButton = AppsMenuButton(title: group.title, buttonTransition: buttonTransition) { [weak self] _ in self?.navigation.showCategory(group) }
            categoryButton.identifier = NSUserInterfaceItemIdentifier("category-\(group)")
            categoryButton.frame = CGRect(x: left, y: y, width: size, height: 192)
            let tile = AppsMenuBox(radius: 9, fill: .white.withAlphaComponent(0.075))
            tile.frame = CGRect(x: 0, y: 0, width: size, height: 154)
            categoryButton.addSubview(tile)
            let name = controls.makeLabel(group.title, size: 12, alignment: .center)
            name.frame = CGRect(x: 0, y: 165, width: size, height: 25)
            name.setAccessibilityElement(false)
            categoryButton.addSubview(name)
            controls.register(categoryButton, in: document)
            for (appIndex, app) in groupApps.prefix(4).enumerated() {
                let button = AppsMenuButton(title: app.name, buttonTransition: buttonTransition) { [weak self] control in self?.selectionActions.launch(app, from: control) }
                button.identifier = AppsCatalogGeometry.applicationIdentifier(app)
                button.contextMenu = { [weak self] in self?.pinnedItems.menus.appMenu(for: app) }
                button.toolTip = app.name
                let iconSize = max(0, min(40, size / 2 - 10))
                let x = left + size * (appIndex % 2 == 0 ? 0.28 : 0.72)
                button.frame = CGRect(x: x - iconSize / 2 - 4, y: y + 21 + CGFloat(appIndex / 2) * 68,
                                      width: iconSize + 8, height: 48)
                button.pendingContent = { [weak self] button in
                    guard let self else { return }
                    icons.addFileIcon(app.url, at: CGRect(x: 4, y: (48 - iconSize) / 2,
                                                   width: iconSize, height: iconSize), to: button)
                }
                controls.register(button, in: document)
            }
        }
        return top + CGFloat((categories.count + 2) / 3) * 204
    }

}

enum AppsMenuCategory: CaseIterable {
    case utilities, productivity, creativity, reference, developerTools, education, entertainment, games, socialNetworking, other

    init(key: String) {
        switch key {
        case "utilities", "healthcare-fitness", "medical", "weather": self = .utilities
        case "productivity", "business", "finance": self = .productivity
        case "graphics-design", "photography", "music", "video": self = .creativity
        case "reference", "books", "news", "travel", "navigation": self = .reference
        case "developer-tools": self = .developerTools
        case "education": self = .education
        case "entertainment", "lifestyle", "sports": self = .entertainment
        case "games": self = .games
        case _ where key.hasSuffix("-games"): self = .games
        case "social-networking": self = .socialNetworking
        default: self = .other
        }
    }

    var title: String {
        switch self {
        case .utilities: String(localized: "Utilities", table: "Apps")
        case .productivity: String(localized: "Productivity", table: "Apps")
        case .creativity: String(localized: "Creativity", table: "Apps")
        case .reference: String(localized: "Reference", table: "Apps")
        case .developerTools: String(localized: "Developer Tools", table: "Apps")
        case .education: String(localized: "Education", table: "Apps")
        case .entertainment: String(localized: "Entertainment", table: "Apps")
        case .games: String(localized: "Games", table: "Apps")
        case .socialNetworking: String(localized: "Social Networking", table: "Apps")
        case .other: String(localized: "Other", table: "Apps")
        }
    }
}
