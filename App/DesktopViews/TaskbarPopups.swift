import AppKit

struct TaskbarMenuEntry {
    let title: String
    let symbol: String
    let action: @MainActor () -> Void
}

@MainActor
private final class TaskbarPopupPanel: NonConstrainingPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
protocol TaskbarPopupPresenting: AnyObject {
    var panel: NSPanel? { get }
    var isPresented: Bool { get }
    var onDismiss: (() -> Void)? { get set }
    func present(content: NSView, frame: CGRect, anchorWindow: NSWindow?)
    func updateFrame(_ frame: CGRect)
    func makeKey()
    func dismiss()
    func dismissImmediately()
}

extension TaskbarPopupPresenting {
    func dismissImmediately() { dismiss() }

    func updateFrame(_ frame: CGRect) {
        guard let panel, panel.frame != frame else { return }
        (panel.contentView as? TaskbarWindowListView)?.panelWillMove(to: frame)
        panel.setFrame(frame, display: true)
    }
}

@MainActor
final class TaskbarPopupController: TaskbarPopupPresenting {
    private(set) var panel: NSPanel?
    var isPresented: Bool { panel != nil }
    private var resignKeyObserver: (any NSObjectProtocol)?
    private let makePanel: (CGRect) -> NSPanel
    var onDismiss: (() -> Void)?

    init(makePanel: ((CGRect) -> NSPanel)? = nil) {
        self.makePanel = makePanel ?? Self.makeStandardPanel
    }

    static func makeStandardPanel(_ frame: CGRect) -> NSPanel {
        TaskbarPopupPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: false)
    }

    func present(content: NSView, frame: CGRect, anchorWindow: NSWindow?) {
        dismissImmediately()
        let panel = makePanel(frame)
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.level = .popUpMenu
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = PanelCollectionBehavior.standard
        panel.appearance = anchorWindow?.effectiveAppearance
        content.frame = CGRect(origin: .zero, size: frame.size)
        panel.hasShadow = true
        panel.contentView = content
        self.panel = panel
        panel.orderFrontRegardless()
        resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: panel, queue: .main
        ) { [weak self, weak panel] _ in
            MainActor.assumeIsolated {
                guard let self, let panel, self.panel === panel else { return }
                self.dismiss()
            }
        }
    }

    func makeKey() { panel?.makeKey() }

    func dismiss() {
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        resignKeyObserver = nil
        let panel = self.panel
        self.panel = nil
        if let panel {
            (panel.contentView as? TaskbarWindowListView)?.cancelPendingActions()
            Self.close(panel)
        }
        onDismiss?()
    }

    private static func close(_ panel: NSPanel) {
        panel.orderOut(nil)
        panel.contentView = nil
        panel.close()
    }

    isolated deinit {
        if let resignKeyObserver { NotificationCenter.default.removeObserver(resignKeyObserver) }
        if let panel { Self.close(panel) }
    }
}

@MainActor
private final class TaskbarMenuAction: NSObject {
    let action: @MainActor () -> Void

    init(action: @escaping @MainActor () -> Void) { self.action = action }

    @objc func invokeMenuItem(_ sender: NSMenuItem) { action() }
}

@MainActor
enum TaskbarNativeMenuFactory {
    static func menu(entries: [TaskbarMenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries { menu.addItem(item(entry)) }
        return menu
    }

    static func statusMenu(launchAtLogin: NSMenuItem, hideStatusBarIcon: NSMenuItem,
                           transparentTaskbar: NSMenuItem? = nil, input: [NSMenuItem] = [],
                           quit: @escaping @MainActor () -> Void) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(launchAtLogin)
        menu.addItem(hideStatusBarIcon)
        if let transparentTaskbar { menu.addItem(transparentTaskbar) }
        if !input.isEmpty {
            menu.addItem(.separator())
            menu.addItem(.sectionHeader(title: String(localized: "Input")))
            input.forEach(menu.addItem)
        }
        menu.addItem(.separator())
        menu.addItem(actionItem(title: String(localized: "Quit"), action: quit))
        return menu
    }

    static func actionItem(title: String, action: @escaping @MainActor () -> Void) -> NSMenuItem {
        item(TaskbarMenuEntry(title: title, symbol: "", action: action))
    }

    private static func item(_ entry: TaskbarMenuEntry) -> NSMenuItem {
        let target = TaskbarMenuAction(action: entry.action)
        let item = NSMenuItem(title: entry.title, action: #selector(TaskbarMenuAction.invokeMenuItem(_:)), keyEquivalent: "")
        item.target = target
        item.representedObject = target
        if !entry.symbol.isEmpty {
            item.image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)
        }
        return item
    }
}

@MainActor
protocol TaskbarContextMenuPresenting: AnyObject {
    var visibilityChanged: ((Bool) -> Void)? { get set }
    func present(entries: [TaskbarMenuEntry], event: NSEvent, view: NSView)
    func dismiss()
}

@MainActor
final class TaskbarNativeContextMenu: TaskbarContextMenuPresenting {
    var visibilityChanged: ((Bool) -> Void)?
    private var menu: NSMenu?

    func present(entries: [TaskbarMenuEntry], event: NSEvent, view: NSView) {
        dismiss()
        let menu = TaskbarNativeMenuFactory.menu(entries: entries)
        self.menu = menu
        visibilityChanged?(true)
        defer {
            self.menu = nil
            visibilityChanged?(false)
        }
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    func dismiss() { menu?.cancelTrackingWithoutAnimation() }
}

@MainActor
private final class TaskbarWindowTable: NSTableView {
    override var acceptsFirstResponder: Bool { false }
}

@MainActor
private final class WindowListPresence {
    var canPerformActions: () -> Bool = { true }
    var onHover: ((Bool) -> Void)?
    var isPointerInside: Bool { isMouseInside || fileDragRow != nil }
    private var isMouseInside = false
    private weak var fileDragRow: TaskbarWindowListRow?
    private var pointer = TaskbarPointerPosition()

    func forgetFileDrag() { fileDragRow = nil }

    private func updatePointerPresence(_ update: () -> Void) {
        guard canPerformActions() else { return }
        let wasInside = isPointerInside
        update()
        if isPointerInside != wasInside { onHover?(isPointerInside) }
    }

    func setDragPresence(for row: TaskbarWindowListRow, inside: Bool) {
        updatePointerPresence {
            if inside {
                let previous = fileDragRow
                fileDragRow = row
                if previous !== row { previous?.cancelFileHover() }
            } else if fileDragRow === row {
                fileDragRow = nil
            }
        }
    }

    func receive(_ event: NSEvent, in view: NSView, tracking: NSTrackingArea?) {
        guard pointer.receive(event, in: view, tracking: tracking) else { return }
        updatePointerPresence {
            isMouseInside = view.attachedWindow == nil ? event.type != .mouseExited : pointer.isInside(view)
        }
    }

    func rebase(in view: NSView, to frame: NSRect) {
        updatePointerPresence { isMouseInside = pointer.rebase(in: view, to: frame) }
    }

    func clearPointer() {
        pointer.clear()
        updatePointerPresence { isMouseInside = false }
    }
}

@MainActor
final class TaskbarWindowListView: NSGlassEffectView, NSTableViewDataSource, NSTableViewDelegate {
    private var windows: [TaskbarWindowPresentation]
    private let delay: TaskbarDelayedAction.Delay
    private let iconProvider: (TaskbarWindowPresentation) -> NSImage?
    private let activateWindow: (TaskbarWindowPresentation) -> Void
    private let closeWindow: (TaskbarWindowPresentation) -> Void
    private let fileHoverWindow: (TaskbarWindowPresentation) -> Void
    private let cellIdentifier = NSUserInterfaceItemIdentifier("window-cell")
    let tableView: NSTableView = TaskbarWindowTable()
    let scrollView = NSScrollView()
    private let presence = WindowListPresence()
    var canPerformActions: () -> Bool {
        get { presence.canPerformActions }
        set { presence.canPerformActions = newValue }
    }
    var onHover: ((Bool) -> Void)? {
        get { presence.onHover }
        set { presence.onHover = newValue }
    }
    var isPointerInside: Bool { presence.isPointerInside }
    private var tracking: NSTrackingArea?

    init(windows: [TaskbarWindowPresentation], availableHeight: CGFloat,
         delay: @escaping TaskbarDelayedAction.Delay = { try? await Task.sleep(for: $0) },
         icon: @escaping (TaskbarWindowPresentation) -> NSImage?,
         activate: @escaping (TaskbarWindowPresentation) -> Void,
         close: @escaping (TaskbarWindowPresentation) -> Void,
         fileHover: @escaping (TaskbarWindowPresentation) -> Void) {
        self.windows = windows
        self.delay = delay
        iconProvider = icon
        activateWindow = activate
        closeWindow = close
        fileHoverWindow = fileHover
        let cellHeight = TaskbarMetrics.windowListRowHeight
        let size = CGSize(width: TaskbarMetrics.windowListWidth,
                          height: min(max(cellHeight, availableHeight), cellHeight * CGFloat(windows.count)))
        super.init(frame: CGRect(origin: .zero, size: size))
        style = .regular
        cornerRadius = 4
        tintColor = nil
        scrollView.frame = bounds
        scrollView.autoresizingMask = [.width, .height]
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        tableView.frame = CGRect(x: 0, y: 0, width: size.width, height: cellHeight * CGFloat(windows.count))
        tableView.autoresizingMask = [.width]
        tableView.headerView = nil
        tableView.style = .plain
        tableView.backgroundColor = .clear
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.intercellSpacing = .zero
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = cellHeight
        tableView.usesAutomaticRowHeights = false
        tableView.selectionHighlightStyle = .regular
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window"))
        column.width = size.width
        column.minWidth = 0
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(activateClickedWindow)
        scrollView.documentView = tableView
        contentView = scrollView
        tableView.reloadData()
        layoutSubtreeIfNeeded()
    }

    required init?(coder: NSCoder) { nil }

    func numberOfRows(in tableView: NSTableView) -> Int { windows.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard windows.indices.contains(row) else { return nil }
        let item = windows[row]
        let image = iconProvider(item)
        let close: () -> Void = { [weak self] in
            guard let self, self.canPerformActions() else { return }
            self.closeWindow(item)
        }
        let fileHover: () -> Void = { [weak self] in
            guard let self, self.canPerformActions() else { return }
            self.fileHoverWindow(item)
        }
        let cell: TaskbarWindowListRow
        if let reusable = tableView.makeView(withIdentifier: cellIdentifier, owner: self) as? TaskbarWindowListRow {
            cell = reusable
            cell.configure(window: item, icon: image, close: close, fileHover: fileHover)
        } else {
            cell = TaskbarWindowListRow(window: item, icon: image, delay: delay,
                                       close: close, fileHover: fileHover)
            cell.identifier = cellIdentifier
        }
        cell.onDragPresence = { [weak self] row, inside in self?.presence.setDragPresence(for: row, inside: inside) }
        cell.onHighlightChanged = { [weak self] selected in
            self?.tableView.rowView(atRow: row, makeIfNecessary: false)?.isSelected = selected
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
        (rowView.view(atColumn: 0) as? TaskbarWindowListRow)?.cancelFileHover()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = NSTableRowView()
        view.backgroundColor = .clear
        view.isEmphasized = false
        return view
    }

    @objc private func activateClickedWindow() {
        let index = tableView.clickedRow
        if canPerformActions(), windows.indices.contains(index) { activateWindow(windows[index]) }
    }

    func cancelPendingActions() {
        presence.forgetFileDrag()
        tableView.enumerateAvailableRowViews { rowView, _ in
            (rowView.view(atColumn: 0) as? TaskbarWindowListRow)?.cancelFileHover()
        }
    }

    func updateTitles(windows: [TaskbarWindowPresentation]) {
        let titles = Dictionary(windows.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        self.windows = self.windows.map { item in
            TaskbarWindowPresentation(item: item.item, title: titles[item.id] ?? item.title, isActive: item.isActive)
        }
        tableView.enumerateAvailableRowViews { rowView, _ in
            guard let cell = rowView.view(atColumn: 0) as? TaskbarWindowListRow,
                  let title = titles[cell.item.id] else { return }
            cell.title = title
        }
    }

    func refreshIcons() {
        tableView.enumerateAvailableRowViews { rowView, index in
            guard self.windows.indices.contains(index),
                  let cell = rowView.view(atColumn: 0) as? TaskbarWindowListRow else { return }
            cell.updateIcon(self.iconProvider(self.windows[index]))
        }
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    private func receivePointer(_ event: NSEvent) {
        presence.receive(event, in: self, tracking: tracking)
    }

    override func mouseEntered(with event: NSEvent) { receivePointer(event) }
    override func mouseExited(with event: NSEvent) { receivePointer(event) }
    override func mouseMoved(with event: NSEvent) { receivePointer(event) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        presence.clearPointer()
    }

    override func viewDidHide() {
        super.viewDidHide()
        presence.clearPointer()
    }

    override var frame: NSRect {
        didSet { if frame != oldValue { presence.clearPointer() } }
    }

    func panelWillMove(to frame: NSRect) {
        presence.rebase(in: self, to: frame)
    }
}

@MainActor
private final class WindowRowFileHover {
    private enum FileDragLocation {
        case screen(CGPoint)
        case detached(CGPoint)

        @MainActor
        func point(in window: NSWindow?) -> CGPoint? {
            switch self {
            case let .screen(point): return window?.convertPoint(fromScreen: point)
            case let .detached(point): return window == nil ? point : nil
            }
        }
    }

    private let delayedActivation: TaskbarDelayedAction
    private var fileDrag: (sequence: Int, location: FileDragLocation)?

    init(delay: @escaping TaskbarDelayedAction.Delay) {
        delayedActivation = TaskbarDelayedAction(delay: delay)
    }

    isolated deinit { delayedActivation.cancel() }

    func update(_ sender: any NSDraggingInfo, in row: TaskbarWindowListRow) -> NSDragOperation {
        guard sender.draggingPasteboard.availableType(from: [.fileURL]) != nil else {
            end(sender, in: row)
            return []
        }
        let sequence = sender.draggingSequenceNumber
        let isNewDrag = fileDrag?.sequence != sequence
        if isNewDrag { delayedActivation.cancel() }
        let location = sender.draggingLocation
        let destination = sender.draggingDestinationWindow ?? row.attachedWindow
        fileDrag = (sequence, destination.map { .screen($0.convertPoint(toScreen: location)) } ?? .detached(location))
        if isNewDrag { row.onDragPresence?(row, true) }
        schedule(in: row)
        return .generic
    }

    func schedule(in row: TaskbarWindowListRow) {
        let target = row.item.id
        delayedActivation.schedule(target: target, after: .milliseconds(600)) { [weak self, weak row] in
            guard let self, let row else { return }
            if let drag = self.fileDrag {
                row.enclosingScrollView?.layoutSubtreeIfNeeded()
                guard !Task.isCancelled else { return }
                guard let location = drag.location.point(in: row.attachedWindow),
                      row.visibleRect.contains(row.convert(location, from: nil)) else {
                    self.cancel(in: row)
                    return
                }
            }
            row.fileHover()
        }
    }

    func cancel(in row: TaskbarWindowListRow) {
        delayedActivation.cancel()
        guard fileDrag != nil else { return }
        fileDrag = nil
        row.onDragPresence?(row, false)
    }

    func end(_ sender: (any NSDraggingInfo)?, in row: TaskbarWindowListRow) {
        if let sender, let fileDrag, sender.draggingSequenceNumber != fileDrag.sequence { return }
        cancel(in: row)
    }
}

@MainActor
final class TaskbarWindowListRow: NSTableCellView {
    private(set) var item: TaskbarWindowPresentation
    var title: String {
        didSet {
            titleLabel.stringValue = WindowDisplayTitle.singleLine(title)
            setAccessibilityLabel(title)
        }
    }
    private(set) var icon: NSImage?
    private(set) var close: () -> Void
    private(set) var fileHover: () -> Void
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    let closeButton = NSButton()
    var onDragPresence: ((TaskbarWindowListRow, Bool) -> Void)?
    var onHighlightChanged: ((Bool) -> Void)?
    private var hovered = false
    private var tracking: NSTrackingArea?
    private let hoverActivation: WindowRowFileHover
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(window: TaskbarWindowPresentation, icon: NSImage?,
         delay: @escaping TaskbarDelayedAction.Delay = { try? await Task.sleep(for: $0) },
         close: @escaping () -> Void, fileHover: @escaping () -> Void) {
        hoverActivation = WindowRowFileHover(delay: delay)
        self.item = window
        self.title = window.title
        self.icon = icon
        self.close = close
        self.fileHover = fileHover
        super.init(frame: CGRect(x: 0, y: 0, width: TaskbarMetrics.windowListWidth, height: TaskbarMetrics.windowListRowHeight))
        iconView.image = icon
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        unsafe imageView = iconView
        addSubview(iconView)
        let label = titleLabel
        label.stringValue = WindowDisplayTitle.singleLine(window.title)
        label.font = NSFont.systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        label.setAccessibilityElement(false)
        unsafe textField = label
        addSubview(label)
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.imagePosition = .imageOnly
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.controlSize = .small
        closeButton.showsBorderOnlyWhileMouseInside = true
        closeButton.tintProminence = .none
        closeButton.isHidden = true
        closeButton.refusesFirstResponder = true
        closeButton.setAccessibilityElement(false)
        closeButton.target = self
        closeButton.action = #selector(closeWindow)
        addSubview(closeButton)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(window.title)
        registerForDraggedTypes([.fileURL])
        needsLayout = true
    }

    required init?(coder: NSCoder) { nil }

    func updateIcon(_ image: NSImage?) {
        icon = image
        iconView.image = image
    }

    func configure(window: TaskbarWindowPresentation, icon: NSImage?,
                   close: @escaping () -> Void, fileHover: @escaping () -> Void) {
        cancelFileHover()
        onHighlightChanged = nil
        hovered = false
        updateHighlight()
        item = window
        title = window.title
        self.icon = icon
        iconView.image = icon
        self.close = close
        self.fileHover = fileHover
    }

    override func layout() {
        super.layout()
        iconView.frame = CGRect(x: 8, y: 12, width: 16, height: 16)
        let titleBounds = CGRect(x: 32, y: 12, width: max(0, bounds.width - 68), height: 20)
        titleLabel.frame = titleLabel.frame(forAlignmentRect: titleBounds)
        closeButton.frame = CGRect(x: bounds.width - 36, y: 4, width: 32, height: 32)
    }

    override func updateTrackingAreas() {
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .mouseEnteredAndExited, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; updateHighlight() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateHighlight() }
    private func updateHighlight() {
        closeButton.isHidden = !hovered
        onHighlightChanged?(hovered)
    }

    @objc private func closeWindow() { close() }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        hoverActivation.update(sender, in: self)
    }

    func scheduleFileHover() { hoverActivation.schedule(in: self) }
    func cancelFileHover() { hoverActivation.cancel(in: self) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { hoverActivation.end(sender, in: self) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { hoverActivation.end(sender, in: self) }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        hoverActivation.end(sender, in: self)
        return false
    }
}
