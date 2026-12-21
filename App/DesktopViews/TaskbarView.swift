import AppKit
import QuartzCore

@MainActor
struct TaskbarViewActions {
    var toggle: (WindowActionIdentity) -> Void = { _ in }
    var activate: (WindowActionIdentity) -> Void = { _ in }
    var close: (WindowActionIdentity) -> Void = { _ in }
    var withCloseBatch: (() -> Void) -> Void = { $0() }
    var quit: (TaskbarGroupPresentation) -> Void = { _ in }
    var reorder: (String, String, Bool) -> Void = { _, _, _ in }
    var backgroundMenu: (NSEvent, NSView) -> Void = { _, _ in }
    var contextMenuVisibilityChanged: (Bool) -> Void = { _ in }
}

@MainActor
final class TaskbarView: NSView {
    let taskbarContent: TaskbarContentView
    private(set) var isTaskbarTransparent = true
    private let glass = NSGlassEffectView()
    private lazy var opaqueSurface = OpaqueTaskbarSurface(frame: bounds)

    override convenience init(frame: CGRect) {
        self.init(frame: frame, popup: TaskbarPopupController(), contextMenu: TaskbarNativeContextMenu())
    }

    init(frame: CGRect, popup: any TaskbarPopupPresenting, contextMenu: any TaskbarContextMenuPresenting,
         delay: @escaping TaskbarDelayedAction.Delay = { try? await Task.sleep(for: $0) }) {
        taskbarContent = TaskbarContentView(frame: CGRect(origin: .zero, size: frame.size), popup: popup, contextMenu: contextMenu, delay: delay)
        super.init(frame: frame)
        wantsLayer = true
        glass.style = .regular
        glass.cornerRadius = 0
        glass.tintColor = nil
        glass.autoresizingMask = [.width, .height]
        taskbarContent.autoresizingMask = [.width, .height]
        mountGlass()
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    func setTaskbarTransparent(_ value: Bool) {
        guard value != isTaskbarTransparent else { return }
        isTaskbarTransparent = value
        taskbarContent.replaceBackgroundSurface {
            if value {
                opaqueSurface.removeFromSuperview()
                mountGlass()
            } else {
                glass.contentView = nil
                glass.removeFromSuperview()
                opaqueSurface.frame = bounds
                addSubview(opaqueSurface)
                taskbarContent.frame = opaqueSurface.bounds
                opaqueSurface.addSubview(taskbarContent)
            }
        }
    }

    override func layout() {
        super.layout()
        let surface: NSView = isTaskbarTransparent ? glass : opaqueSurface
        if surface.frame != bounds { surface.frame = bounds }
        if taskbarContent.frame != surface.bounds {
            taskbarContent.frame = surface.bounds
            taskbarContent.needsLayout = true
        }
    }

    private func mountGlass() {
        glass.frame = bounds
        addSubview(glass)
        taskbarContent.frame = glass.bounds
        glass.contentView = taskbarContent
    }
}

private final class OpaqueTaskbarSurface: NSView {
    override var isOpaque: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        appearance = NSAppearance(named: .darkAqua)
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 1).cgColor
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
final class TaskbarContentView: NSView {
    private let strip = TaskbarButtonStrip()
    private let commands: TaskbarWindowCommands
    private let lists: TaskbarWindowLists
    private let files: TaskbarFileHover
    private let reorder: TaskbarGroupReorder

    var actions: TaskbarViewActions {
        get { commands.actions }
        set { commands.actions = newValue }
    }
    var iconProvider: (TaskbarWindowPresentation) -> NSImage? {
        get { strip.iconProvider }
        set {
            strip.iconProvider = newValue
            needsLayout = true
        }
    }
    var canUseWindowActions: () -> Bool {
        get { strip.canUseWindowActions }
        set { strip.canUseWindowActions = newValue }
    }
    var admitWindowList: (Bool) -> Bool {
        get { lists.admitWindowList }
        set { lists.admitWindowList = newValue }
    }
    var onBackgroundClick: () -> Void = {}
    var groups: [TaskbarGroupPresentation] { strip.groups }
    var layoutResult: TaskbarLayoutResult { strip.layoutResult }
    var buttonViews: [String: TaskbarButtonView] { strip.buttonViews }
    var overflowButton: TaskbarButtonView? { strip.overflowButton }
    var hasClickedWindowList: Bool { lists.hasClickedWindowList }
    var hasExplicitPopup: Bool { lists.hasExplicitPopup }
    var isLeadingSlotPresented: Bool { leadingSlot?.isPresented() == true }
    private var leadingSlot: TaskbarLeadingSlot? { lists.leadingSlot }
    private var pointerGeometryObservers: [any NSObjectProtocol] = []
    private var replacingBackgroundSurface = false
    private var presentationSuspended = false
    private var deferredPresentationLayout = false

    private var leadingInset: CGFloat { leadingSlot?.leadingInset ?? TaskbarMetrics.leadingInset }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: TaskbarMetrics.height) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: CGRect, popup: any TaskbarPopupPresenting = TaskbarPopupController(),
         contextMenu: any TaskbarContextMenuPresenting = TaskbarNativeContextMenu(),
         delay: @escaping TaskbarDelayedAction.Delay = { try? await Task.sleep(for: $0) }) {
        commands = TaskbarWindowCommands(strip: strip, contextMenu: contextMenu)
        lists = TaskbarWindowLists(strip: strip, commands: commands, popup: popup, delay: delay)
        files = TaskbarFileHover(strip: strip, commands: commands, lists: lists, delay: delay)
        reorder = TaskbarGroupReorder(strip: strip, commands: commands, lists: lists, files: files)
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("DeskMote")
        strip.host = self
        commands.lists = lists
        lists.files = files
        strip.onRetarget = { [weak self] in self?.files.retarget($0) }
        strip.onBind = { [weak self] in self?.bind($0, layout: $1) }
    }

    private func bind(_ view: TaskbarButtonView, layout: TaskbarButtonLayout?) {
        let id = layout?.id ?? "overflow"
        view.onHover = { [weak self] entered in
            guard let self, self.reorder.draggedGroupID == nil else { return }
            self.lists.hover(buttonID: id, entered: entered)
        }
        view.acceptPointerEntry = { [weak self] timestamp in self?.lists.acceptPointerEntry(timestamp) ?? false }
        guard let layout else {
            view.onClick = { [weak self] in self?.lists.showOverflow(openedByClick: true) }
            view.onContextMenu = { [weak self] event in self?.rightMouseDown(with: event) }
            return
        }
        view.onClick = { [weak self] in self?.click(id) }
        view.onContextMenu = { [weak self] event in self?.commands.showContextMenu(buttonID: id, event: event) }
        view.onBeginDrag = { [weak self] event, start in self?.reorder.beginGroupDrag(layout.groupID, event: event, start: start) }
        view.onDragMoved = { [weak self] event in self?.reorder.moveGroupDrag(event: event) }
        view.onEndDrag = { [weak self] event, cancelled in self?.reorder.endGroupDrag(event: event, cancelled: cancelled) }
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        pointerGeometryObservers.forEach(NotificationCenter.default.removeObserver)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !replacingBackgroundSurface else { return }
        updateWindowContext()
    }

    fileprivate func replaceBackgroundSurface(_ replace: () -> Void) {
        let originalWindow = attachedWindow
        replacingBackgroundSurface = true
        replace()
        replacingBackgroundSurface = false
        needsLayout = true
        if attachedWindow === originalWindow {
            leadingSlot?.update(bounds, attachedWindow)
        } else {
            updateWindowContext()
        }
    }

    private func updateWindowContext() {
        let center = NotificationCenter.default
        pointerGeometryObservers.forEach(center.removeObserver)
        pointerGeometryObservers.removeAll()
        if let window = attachedWindow {
            pointerGeometryObservers = [NSWindow.didMoveNotification, NSWindow.didResizeNotification].map { name in
                center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.clearButtonPointers() }
                }
            }
        }
        leadingSlot?.update(bounds, attachedWindow)
    }

    private func clearButtonPointers() {
        buttonViews.values.forEach { $0.clearPointer() }
        overflowButton?.clearPointer()
    }

    func installLeadingSlot(_ factory: TaskbarLeadingSlotFactory?) {
        guard let factory, leadingSlot == nil else { return }
        let slot = factory(TaskbarLeadingSlotHost(
            admitPopup: { [weak self] in self?.lists.admitLeadingPopup() ?? false },
            windowActions: { [weak self] pid in
                guard let self else { return [] }
                return self.groups.flatMap(\.windows).filter { $0.item.resourcePID == pid }.map { window in
                    let target = window.item.actionIdentity
                    return TaskbarSlotWindowAction(title: window.title, isActive: window.isActive) { [weak self] in
                        self?.actions.activate(target)
                    }
                }
            }
        ))
        lists.install(slot)
        addSubview(slot.view)
        slot.update(bounds, attachedWindow)
        needsLayout = true
    }

    func setPresentationSuspended(_ suspended: Bool) {
        guard presentationSuspended != suspended else { return }
        presentationSuspended = suspended
        if !suspended, deferredPresentationLayout || needsLayout || strip.lastLayoutBounds != bounds {
            deferredPresentationLayout = true
            needsLayout = true
        }
    }

    func update(groups: [TaskbarGroupPresentation], refreshIcons: Bool = false) {
        let groupsChanged = self.groups != groups
        guard groupsChanged || strip.lastLayoutBounds != bounds else {
            if deferredPresentationLayout {
                layoutSubtreeIfNeeded()
                if refreshIcons { lists.refreshIcons() }
            } else if refreshIcons {
                strip.refreshImages()
                lists.refreshIcons()
            }
            return
        }
        let canReuseLayout = !refreshIcons && canUpdateActiveButtons(for: groups)
        strip.setGroups(groups, remeasure: groupsChanged && !canReuseLayout)
        if canReuseLayout {
            strip.updateActiveButtons()
            return
        }
        if groupsChanged { commands.retainMenuTargets(in: groups) }
        reorder.reconcile(groups)
        needsLayout = true
        layoutSubtreeIfNeeded()
        if refreshIcons { lists.refreshIcons() }
    }

    private func canUpdateActiveButtons(for groups: [TaskbarGroupPresentation]) -> Bool {
        guard strip.lastLayoutBounds == bounds, strip.lastLayoutLeadingInset == leadingInset,
              !needsLayout, !replacingBackgroundSurface, !reorder.animateNextLayout,
              reorder.draggedGroupID == nil, !files.hasLocation, !lists.hasList else { return false }
        return strip.matchesContent(groups)
    }

    override func layout() {
        super.layout()
        guard !presentationSuspended else {
            deferredPresentationLayout = true
            return
        }
        deferredPresentationLayout = false
        strip.beginLayout(in: bounds)
        if !replacingBackgroundSurface { leadingSlot?.update(bounds, attachedWindow) }
        strip.render(in: self, leadingInset: leadingInset, reorder: reorder, updateList: lists.updateOpenList)
    }

    private func click(_ id: String) {
        guard !reorder.suppressClick,
              let button = layoutResult.buttons.first(where: { $0.id == id }),
              let group = groups.first(where: { $0.id == button.groupID }) else { return }
        if button.isCombined { lists.showWindowList(group: group, anchor: button.frame, openedByClick: true) }
        else if let item = group.windows.first(where: { button.windowIDs.contains($0.id) }) {
            dismissPopups()
            actions.toggle(item.item.actionIdentity)
        }
    }

    func dismissPopups(animate: Bool = true) { lists.dismissPopups(animate: animate) }

    func dismissLeadingSlot() { lists.dismissLeadingSlot() }

    func prepareForHiding() {
        dismissPopups(animate: false)
        files.cancelFileHover()
        buttonViews.values.forEach { $0.cancelPendingPress() }
        overflowButton?.cancelPendingPress()
        reorder.endGroupDrag(event: nil, cancelled: true)
    }

    override func rightMouseDown(with event: NSEvent) {
        onBackgroundClick()
        dismissPopups()
        actions.backgroundMenu(event, self)
    }

    override func mouseDown(with event: NSEvent) {
        onBackgroundClick()
        dismissPopups()
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        files.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        files.finishFileHover()
        reorder.clearPreview()
        needsLayout = true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) { files.finishFileHover() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        files.finishFileHover()
        return false
    }

    func scheduleFileHover(buttonID: String, at location: CGPoint? = nil) {
        files.scheduleFileHover(buttonID: buttonID, at: location)
    }
}
