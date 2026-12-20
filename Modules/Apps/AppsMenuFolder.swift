import AppKit

@MainActor
final class AppsMenuFolder: NSObject, NSTextFieldDelegate {
    private let browser: AppsCatalogBrowser
    private let buttonTransition: TimeInterval
    private let catalogScroll: AppsMenuScrollView
    private let controls: AppsCatalogContent
    private let footer: AppsRunningFooter
    private let hover: AppsMenuHover
    private let motion: AppsCatalogMotion
    private let picker: AppsCatalogModePicker
    private let pinnedItems: AppsPinnedItems
    private let runningMenu: AppsRunningMenu
    private let searchField: NSSearchField
    private let surface: AppsMenuCanvas

    init(browser: AppsCatalogBrowser, buttonTransition: TimeInterval, catalogScroll: AppsMenuScrollView,
         controls: AppsCatalogContent, footer: AppsRunningFooter, hover: AppsMenuHover, motion: AppsCatalogMotion,
         picker: AppsCatalogModePicker, pinnedItems: AppsPinnedItems, runningMenu: AppsRunningMenu,
         searchField: NSSearchField, surface: AppsMenuCanvas) {
        self.browser = browser
        self.buttonTransition = buttonTransition
        self.catalogScroll = catalogScroll
        self.controls = controls
        self.footer = footer
        self.hover = hover
        self.motion = motion
        self.picker = picker
        self.pinnedItems = pinnedItems
        self.runningMenu = runningMenu
        self.searchField = searchField
        self.surface = surface
        super.init()
    }

    private var folderShield: AppsMenuCanvas?
    private(set) var folderGlass: NSGlassEffectView?
    private var folderScroll: AppsMenuScrollView?
    private var renameField: NSTextField?

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField, field === renameField else { return }
        Task { @MainActor [weak self, weak field] in
            guard let self, let field, field === renameField else { return }
            finishRenaming()
        }
    }

    func clearFolder() {
        guard pinnedItems.folderID != nil else { return }
        pinnedItems.closeFolder()
        renameField = nil
        folderScroll = nil
        folderGlass?.removeFromSuperview()
        folderGlass = nil
        folderShield?.removeFromSuperview()
        folderShield = nil
        setCatalogAccessibilityHidden(false)
    }

    func closeFolder() {
        let closedID = pinnedItems.folderID
        clearFolder()
        picker.restoreMountedCatalogModeControl()
        if let document = catalogScroll.documentView { motion.animateEntry(document) }
        hover.refreshHover()
        if let closedID, let button = controls.pinButtons[closedID] {
            button.scrollToVisible(button.bounds)
        } else {
            searchField.attachedWindow?.makeFirstResponder(searchField)
        }
    }

    func rebuildFolder(draft: String? = nil) {
        guard let entry = pinnedItems.openFolderTile else { closeFolder(); return }
        let folder = entry.pin
        let apps = entry.apps
        let position = folderScroll?.contentView.bounds.origin ?? .zero
        let editing = draft ?? renameField?.stringValue
        renameField = nil
        folderGlass?.removeFromSuperview()
        folderShield?.removeFromSuperview()
        setCatalogAccessibilityHidden(true)
        let shield = AppsMenuCanvas(frame: surface.bounds)
        shield.setAccessibilityElement(false)
        shield.onClick = { [weak self] in
            self?.finishRenaming()
            self?.closeFolder()
        }
        folderShield = shield
        surface.addSubview(shield)
        let size = CGSize(width: min(450, max(0, surface.bounds.width - 32)),
                          height: min(378, max(0, surface.bounds.height - 32)))
        let glass = NSGlassEffectView(frame: CGRect(x: (surface.bounds.width - size.width) / 2,
                                                    y: (surface.bounds.height - size.height) / 2,
                                                    width: size.width, height: size.height))
        glass.style = .regular
        glass.cornerRadius = 16
        let body = AppsMenuCanvas(frame: CGRect(origin: .zero, size: size))
        body.autoresizingMask = [.width, .height]
        body.clipsToBounds = true
        glass.contentView = body
        folderGlass = glass
        surface.addSubview(glass)
        let titleWidth = min(320, max(0, size.width - 24))
        let renameFrame = CGRect(x: (size.width - titleWidth) / 2, y: 33, width: titleWidth, height: 40)
        let title = AppsMenuButton(title: pinnedItems.displayName(for: folder), buttonTransition: buttonTransition) { [weak self] _ in
            self?.pinnedItems.openFolder(folder.id, rename: true)
        }
        title.contextMenu = { [weak self] in self?.pinnedItems.menus.folderMenu(folder) }
        title.toolTip = String(localized: "Rename Folder", table: "Apps")
        title.identifier = NSUserInterfaceItemIdentifier("folder-title")
        title.usesNativeContent = true
        title.font = .systemFont(ofSize: 18, weight: .semibold)
        title.frame = renameFrame
        if editing == nil { controls.register(title, in: body, folder: true) }
        let scroll = AppsMenuScrollView(horizontal: false)
        scroll.onWheel = { [weak self] event in self?.hover.refreshHoverForWheel(event) }
        scroll.onClipChanged = { [weak self] in self?.hover.refreshHover() }
        scroll.frame = CGRect(x: 0, y: 87, width: size.width, height: max(0, size.height - 96))
        body.addSubview(scroll)
        folderScroll = scroll
        let document = AppsMenuCanvas()
        let pitch = min(96, size.width / 4)
        let start = (size.width - 3 * pitch) / 2
        for (index, app) in apps.enumerated() {
            controls.addFolderTile(app, x: start + CGFloat(index % 4) * pitch, top: 17 + CGFloat(index / 4) * AppsCatalogGeometry.tilePitch,
                          pitch: pitch, in: document)
        }
        let height = 17 + CGFloat((apps.count + 3) / 4) * AppsCatalogGeometry.tilePitch
        setAppsDocument(document, height: height, in: scroll, position: position)
        if let editing {
            let backing = AppsMenuBox(radius: 12, fill: .white.withAlphaComponent(0.08),
                                      border: .keyboardFocusIndicatorColor.withAlphaComponent(0.56))
            backing.frame = renameFrame
            body.addSubview(backing)
            let field = NSTextField(string: editing)
            field.setAccessibilityLabel(String(localized: "Rename Folder", table: "Apps"))
            field.font = .systemFont(ofSize: 18, weight: .semibold)
            field.alignment = .center
            field.isBordered = false
            field.isBezeled = false
            field.drawsBackground = false
            field.backgroundColor = .clear
            field.focusRingType = .none
            field.delegate = self
            let line = renameFrame.insetBy(dx: 8, dy: 9)
            field.frame = field.frame(forAlignmentRect: line)
            renameField = field
            body.addSubview(field)
            if draft != nil { field.selectText(nil) } else { surface.attachedWindow?.makeFirstResponder(field) }
        }
    }

    func setCatalogAccessibilityHidden(_ hidden: Bool) {
        searchField.setAccessibilityHidden(hidden)
        catalogScroll.setAccessibilityHidden(hidden)
        footer.setAccessibilityHidden(hidden)
        if hidden {
            runningMenu.invalidate()
            footer.cancelAnimations(settle: true)
        }
    }

    func finishRenaming() {
        guard let field = renameField else { return }
        renameField = nil
        if pinnedItems.renameFolder(to: field.stringValue) { browser.rebuildCatalog() }
        rebuildFolder()
    }
}
