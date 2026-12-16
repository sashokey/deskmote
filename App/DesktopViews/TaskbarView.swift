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
    private enum PointerAnchor: Equatable {
        case mouse(String)
        case fileDrag(String)

        var buttonID: String {
            switch self {
            case let .mouse(id), let .fileDrag(id): id
            }
        }
    }

    var actions = TaskbarViewActions()
    var iconProvider: (TaskbarWindowPresentation) -> NSImage? = { _ in nil } {
        didSet { needsLayout = true }
    }
    var canUseWindowActions: () -> Bool = { true }
    var admitWindowList: (_ openedByClick: Bool) -> Bool = { _ in true }
    var onBackgroundClick: () -> Void = {}
    private(set) var groups: [TaskbarGroupPresentation] = []
    private(set) var layoutResult = TaskbarLayoutResult(buttons: [], overflowGroups: [], overflowFrame: nil, combinedGroups: [])
    private(set) var buttonViews: [String: TaskbarButtonView] = [:]
    private(set) var overflowButton: TaskbarButtonView?
    private let popup: any TaskbarPopupPresenting
    private let contextMenu: any TaskbarContextMenuPresenting
    private var listGroupID: String?
    private var listSignature: [StripItem] = []
    private weak var windowList: TaskbarWindowListView?
    private var listOpenedByClick = false
    var hasClickedWindowList: Bool { listOpenedByClick && popup.isPresented }
    var hasExplicitPopup: Bool { hasClickedWindowList || leadingSlot?.isPresented() == true }
    private var leadingSlot: TaskbarLeadingSlot?
    private var pointerAnchor: PointerAnchor?
    private var latestPointerEntry: TimeInterval = -.infinity
    private var pointerGeometryObservers: [any NSObjectProtocol] = []
    private var replacingBackgroundSurface = false
    private var hoverTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private let delay: TaskbarDelayedAction.Delay
    private let fileHover: TaskbarDelayedAction
    private var fileDragLocation: CGPoint?
    private var draggedGroupID: String?
    private var dragMembers: [String] = []
    private var dragButtonIDs = Set<String>()
    private var dragGeometry: TaskbarDragGeometry?
    private var dragPointer = CGPoint.zero
    private var animateNextLayout = false
    private var groupDrag = TaskbarGroupDrag()
    private var suppressClick = false
    private var measuredLayoutGroups: [String: TaskbarLayoutGroup]?
    private var lastLayoutBounds: CGRect?
    private var lastLayoutLeadingInset: CGFloat?
    private var presentationSuspended = false
    private var deferredPresentationLayout = false

    private var leadingInset: CGFloat { leadingSlot?.leadingInset ?? TaskbarMetrics.leadingInset }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: TaskbarMetrics.height) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: CGRect, popup: any TaskbarPopupPresenting = TaskbarPopupController(),
         contextMenu: any TaskbarContextMenuPresenting = TaskbarNativeContextMenu(),
         delay: @escaping TaskbarDelayedAction.Delay = { try? await Task.sleep(for: $0) }) {
        self.popup = popup
        self.contextMenu = contextMenu
        self.delay = delay
        fileHover = TaskbarDelayedAction(delay: delay)
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
        setAccessibilityRole(.toolbar)
        setAccessibilityLabel("DeskMote")
        contextMenu.visibilityChanged = { [weak self] visible in self?.actions.contextMenuVisibilityChanged(visible) }
        popup.onDismiss = { [weak self] in
            self?.cancelDismiss()
            self?.listGroupID = nil
            self?.listSignature = []
            self?.windowList = nil
            self?.listOpenedByClick = false
        }
    }

    required init?(coder: NSCoder) { nil }

    isolated deinit {
        pointerGeometryObservers.forEach(NotificationCenter.default.removeObserver)
        hoverTask?.cancel()
        dismissTask?.cancel()
        fileHover.cancel()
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
            admitPopup: { [weak self] in
                guard let self, self.admitWindowList(true) else { return false }
                self.pointerAnchor = nil
                self.hoverTask?.cancel()
                self.cancelDismiss()
                self.popup.dismissImmediately()
                self.contextMenu.dismiss()
                self.cancelFileHover()
                return true
            },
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
        leadingSlot = slot
        addSubview(slot.view)
        slot.update(bounds, attachedWindow)
        needsLayout = true
    }

    func setPresentationSuspended(_ suspended: Bool) {
        guard presentationSuspended != suspended else { return }
        presentationSuspended = suspended
        if !suspended, deferredPresentationLayout || needsLayout || lastLayoutBounds != bounds {
            deferredPresentationLayout = true
            needsLayout = true
        }
    }

    func update(groups: [TaskbarGroupPresentation], refreshIcons: Bool = false) {
        let groupsChanged = self.groups != groups
        guard groupsChanged || lastLayoutBounds != bounds else {
            if deferredPresentationLayout {
                layoutSubtreeIfNeeded()
                if refreshIcons { windowList?.refreshIcons() }
            } else if refreshIcons { refreshImages() }
            return
        }
        let canReuseLayout = !refreshIcons && canUpdateActiveButtons(for: groups)
        self.groups = groups
        if canReuseLayout {
            updateActiveButtons()
            return
        }
        if groupsChanged { measuredLayoutGroups = nil }
        groupDrag.reconcile(liveGroups: groups.map(\.id))
        if let draggedGroupID, groups.first(where: { $0.id == draggedGroupID })?.windows.map(\.id) != dragMembers {
            endGroupDrag(event: nil, cancelled: true)
        }
        needsLayout = true
        layoutSubtreeIfNeeded()
        if refreshIcons { windowList?.refreshIcons() }
    }

    private func canUpdateActiveButtons(for groups: [TaskbarGroupPresentation]) -> Bool {
        guard lastLayoutBounds == bounds, lastLayoutLeadingInset == leadingInset,
              !needsLayout, !replacingBackgroundSurface, !animateNextLayout,
              draggedGroupID == nil, fileDragLocation == nil, windowList == nil else { return false }
        return self.groups.elementsEqual(groups) { previous, current in
            previous.id == current.id && previous.name == current.name
                && previous.windows.elementsEqual(current.windows) { old, new in
                    old.title == new.title && old.item.representsSameWindow(as: new.item)
                        && old.item.bundleIdentifier == new.item.bundleIdentifier
                }
        }
    }

    private var groupsByID: [String: TaskbarGroupPresentation] {
        Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func updateActiveButtons() {
        let lookup = groupsByID
        for button in layoutResult.buttons {
            guard let group = lookup[button.groupID], let view = buttonViews[button.id] else { continue }
            let active = button.isCombined ? group.isActive
                : group.windows.first(where: { $0.id == button.windowIDs.first })?.isActive == true
            if view.isActiveWindow != active { view.isActiveWindow = active }
        }
    }

    private func refreshImages() {
        let lookup = groupsByID
        for button in layoutResult.buttons {
            guard let group = lookup[button.groupID],
                  let item = group.windows.first(where: { button.windowIDs.contains($0.id) }) else { continue }
            buttonViews[button.id]?.image = iconProvider(item)
        }
        windowList?.refreshIcons()
    }

    override func layout() {
        super.layout()
        guard !presentationSuspended else {
            deferredPresentationLayout = true
            return
        }
        deferredPresentationLayout = false
        lastLayoutBounds = bounds
        if !replacingBackgroundSurface { leadingSlot?.update(bounds, attachedWindow) }
        let groupLookup = groupsByID
        if measuredLayoutGroups == nil {
            let font = NSFont.systemFont(ofSize: TaskbarMetrics.fontSize)
            measuredLayoutGroups = Dictionary(groups.map { group in
                let groupWidth = group.windows.count > 1
                    ? TaskbarMetrics.buttonWidth(textWidth: (WindowDisplayTitle.singleLine(group.name) as NSString).size(withAttributes: [.font: font]).width)
                    : TaskbarMetrics.minimumCompressedButtonWidth
                return (group.id, TaskbarLayoutGroup(id: group.id, desiredWidth: groupWidth,
                    windows: group.windows.map {
                        TaskbarLayoutWindow(id: $0.id, desiredWidth: TaskbarMetrics.buttonWidth(textWidth: (WindowDisplayTitle.singleLine($0.title) as NSString).size(withAttributes: [.font: font]).width))
                    }))
            }, uniquingKeysWith: { first, _ in first })
        }
        let inputs = groups.compactMap { measuredLayoutGroups?[$0.id] }
        let previewOrder = groupDrag.target.map { _ in groupDrag.order(groups.map(\.id)) }
        let leadingInset = self.leadingInset
        lastLayoutLeadingInset = leadingInset
        var result = TaskbarLayout.resolve(groups: inputs, width: bounds.width, previewOrder: previewOrder,
                                           leadingInset: leadingInset)
        if let draggedGroupID,
           Set(result.buttons.filter { $0.groupID == draggedGroupID }.map(\.id)) != dragButtonIDs {
            endGroupDrag(event: nil, cancelled: true)
            result = TaskbarLayout.resolve(groups: inputs, width: bounds.width, leadingInset: leadingInset)
        }
        let changed = result != layoutResult
        layoutResult = result
        let animateLayout = animateNextLayout || (changed && draggedGroupID != nil)
        animateNextLayout = false
        let dragFrames = dragFrames(in: result)
        let liveIDs = Set(result.buttons.map(\.id))
        for id in Array(buttonViews.keys) where !liveIDs.contains(id) { buttonViews.removeValue(forKey: id)?.removeFromSuperview() }
        for layout in result.buttons {
            guard let group = groupLookup[layout.groupID],
                  let item = group.windows.first(where: { layout.windowIDs.contains($0.id) }) else { continue }
            let frame = interactionFrame(for: layout.frame)
            let view: TaskbarButtonView
            if let existing = buttonViews[layout.id] { view = existing }
            else {
                view = TaskbarButtonView(frame: frame)
                view.canInteract = { [weak self] in self?.canUseWindowActions() ?? false }
                buttonViews[layout.id] = view
                addSubview(view)
            }
            let targets: TaskbarButtonView.ActionTargets = layout.isCombined
                ? .list(Set(group.windows.map(\.item.actionIdentity)))
                : .window(item.item.actionIdentity)
            updateActionTargets(targets, for: view, buttonID: layout.id)
            let title = layout.isCombined ? group.name : item.title
            if !view.title.utf8.elementsEqual(title.utf8) { view.title = title }
            view.image = iconProvider(item)
            view.isCombined = layout.isCombined
            view.isActiveWindow = layout.isCombined ? group.isActive : item.isActive
            view.onClick = { [weak self] in self?.click(layout.id) }
            view.onContextMenu = { [weak self] event in self?.showContextMenu(buttonID: layout.id, event: event) }
            view.onHover = { [weak self] entered in self?.hover(buttonID: layout.id, entered: entered) }
            view.acceptPointerEntry = { [weak self] timestamp in self?.acceptPointerEntry(timestamp) ?? false }
            view.onBeginDrag = { [weak self] event, start in self?.beginGroupDrag(layout.groupID, event: event, start: start) }
            view.onDragMoved = { [weak self] event in self?.moveGroupDrag(event: event) }
            view.onEndDrag = { [weak self] event, cancelled in self?.endGroupDrag(event: event, cancelled: cancelled) }
            view.alphaValue = 1
            view.layer?.zPosition = draggedGroupID == layout.groupID ? 1 : 0
            if draggedGroupID == layout.groupID, let dragFrames {
                view.layer?.removeAllAnimations()
                view.frame = frame.offsetBy(dx: dragFrames.displayed.minX - dragFrames.slot.minX, dy: 0)
            } else if animateLayout && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = TaskbarMotion.reorderTransition
                    context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    view.animator().setFrameSize(frame.size)
                    view.animator().setFrameOrigin(frame.origin)
                }
            } else { view.frame = frame }
        }
        if let overflowFrame = result.overflowFrame {
            let frame = interactionFrame(for: overflowFrame)
            let view = overflowButton ?? TaskbarButtonView(frame: frame)
            if overflowButton == nil {
                view.canInteract = { [weak self] in self?.canUseWindowActions() ?? false }
                addSubview(view)
                overflowButton = view
            }
            let overflowIDs = Set(result.overflowGroups)
            let targets = groups.filter { overflowIDs.contains($0.id) }.flatMap(\.windows).map(\.item.actionIdentity)
            updateActionTargets(.list(Set(targets)), for: view, buttonID: "overflow")
            view.frame = frame
            if !view.isOverflow { view.isOverflow = true }
            view.title = String(localized: "More windows")
            view.onClick = { [weak self] in self?.showOverflow(openedByClick: true) }
            view.onContextMenu = { [weak self] event in self?.rightMouseDown(with: event) }
            view.onHover = { [weak self] entered in self?.hover(buttonID: "overflow", entered: entered) }
            view.acceptPointerEntry = { [weak self] timestamp in self?.acceptPointerEntry(timestamp) ?? false }
        } else { overflowButton?.removeFromSuperview(); overflowButton = nil }
        updateOpenList(using: groupLookup)
    }

    private func updateOpenList(using groupLookup: [String: TaskbarGroupPresentation]) {
        guard let listGroupID, let windowList else { return }
        let anchor: CGRect?
        let liveWindows: [TaskbarWindowPresentation]?
        if listGroupID == "overflow" {
            anchor = layoutResult.overflowFrame
            liveWindows = groups.filter { layoutResult.overflowGroups.contains($0.id) }.flatMap(\.windows)
        } else {
            anchor = layoutResult.buttons.first { $0.groupID == listGroupID && $0.isCombined }?.frame
            liveWindows = groupLookup[listGroupID]?.windows
        }
        guard let anchor, let liveWindows, listMatches(liveWindows) else {
            popup.dismiss()
            return
        }
        windowList.updateTitles(windows: liveWindows)
        if let screen = attachedWindow?.screen ?? NSScreen.main {
            popup.updateFrame(listFrame(anchor: anchor, contentSize: windowList.frame.size, screen: screen))
        }
    }

    private func updateActionTargets(_ targets: TaskbarButtonView.ActionTargets, for view: TaskbarButtonView,
                                     buttonID: String) {
        if view.updateActionTargets(targets), fileHover.target == buttonID { cancelFileHover() }
    }

    private func interactionFrame(for visualFrame: CGRect) -> CGRect {
        CGRect(x: visualFrame.minX, y: visualFrame.minY, width: visualFrame.width,
               height: max(0, bounds.maxY - visualFrame.minY))
    }

    private func click(_ id: String) {
        guard !suppressClick,
              let button = layoutResult.buttons.first(where: { $0.id == id }),
              let group = groups.first(where: { $0.id == button.groupID }) else { return }
        if button.isCombined { showWindowList(group: group, anchor: button.frame, openedByClick: true) }
        else if let item = group.windows.first(where: { button.windowIDs.contains($0.id) }) {
            dismissPopups()
            actions.toggle(item.item.actionIdentity)
        }
    }

    private func acceptPointerEntry(_ timestamp: TimeInterval) -> Bool {
        guard timestamp >= latestPointerEntry else { return false }
        latestPointerEntry = timestamp
        return true
    }

    private func hover(buttonID: String, entered: Bool) {
        guard canUseWindowActions(), draggedGroupID == nil, !hasExplicitPopup else { return }
        let anchor = PointerAnchor.mouse(buttonID)
        if entered { pointerAnchor = anchor }
        else {
            guard pointerAnchor == anchor else { return }
            pointerAnchor = nil
        }
        hoverTask?.cancel()
        updateListDismissal()
        guard entered, let button = buttonViews[buttonID], button.isCombined else { return }
        let delay = delay
        hoverTask = Task { @MainActor [weak self, weak button] in
            await delay(.milliseconds(400))
            guard !Task.isCancelled, let self, self.pointerAnchor == anchor,
                  let button, self.buttonViews[buttonID] === button, button.acceptsDelayedHover,
                  let layout = self.layoutResult.buttons.first(where: { $0.id == buttonID }), layout.isCombined,
                  let group = self.groups.first(where: { $0.id == layout.groupID }) else { return }
            self.showWindowList(group: group, anchor: layout.frame)
        }
    }

    private func keepsListOpen(_ list: TaskbarWindowListView) -> Bool {
        if listOpenedByClick || list.isPointerInside { return true }
        guard let listGroupID else { return false }
        let anchorID = listGroupID == "overflow" ? "overflow" : "group:" + listGroupID
        return pointerAnchor?.buttonID == anchorID
    }

    private func updateListDismissal() {
        guard let list = windowList else { return }
        if keepsListOpen(list) {
            cancelDismiss()
            return
        }
        guard dismissTask == nil else { return }
        let delay = delay
        dismissTask = Task { @MainActor [weak self, weak list] in
            await delay(.milliseconds(250))
            guard !Task.isCancelled, let self, let list, self.windowList === list else { return }
            self.dismissTask = nil
            if !self.keepsListOpen(list) { self.popup.dismiss() }
        }
    }

    private func cancelDismiss() {
        dismissTask?.cancel()
        dismissTask = nil
    }

    func dismissPopups(animate: Bool = true) {
        pointerAnchor = nil
        hoverTask?.cancel()
        cancelDismiss()
        leadingSlot?.dismiss(animate)
        if animate { popup.dismiss() } else { popup.dismissImmediately() }
        contextMenu.dismiss()
    }

    func dismissLeadingSlot() { leadingSlot?.dismiss(true) }

    func prepareForHiding() {
        dismissPopups(animate: false)
        cancelFileHover()
        buttonViews.values.forEach { $0.cancelPendingPress() }
        overflowButton?.cancelPendingPress()
        endGroupDrag(event: nil, cancelled: true)
    }

    private func listFrame(anchor: CGRect, contentSize: CGSize, screen: NSScreen) -> CGRect {
        let screenAnchor = attachedWindow.map { $0.convertToScreen(convert(anchor, to: nil)) } ?? anchor
        return TaskbarPopupGeometry.frame(anchor: screenAnchor, contentSize: contentSize, screen: screen.frame)
    }

    private func listMatches(_ windows: [TaskbarWindowPresentation]) -> Bool {
        listSignature.elementsEqual(windows.map(\.item)) { $0.representsSameWindow(as: $1) }
    }

    private func showWindowList(group: TaskbarGroupPresentation, anchor: CGRect, openedByClick: Bool = false) {
        guard canUseWindowActions(), openedByClick || !hasExplicitPopup,
              let screen = attachedWindow?.screen ?? NSScreen.main,
              admitWindowList(openedByClick) else { return }
        cancelDismiss()
        if openedByClick {
            leadingSlot?.dismiss(false)
            hoverTask?.cancel()
            cancelFileHover()
        }
        if listGroupID == group.id && listMatches(group.windows) && popup.isPresented {
            if openedByClick {
                listOpenedByClick = true
                popup.makeKey()
            }
            return
        }
        let view = TaskbarWindowListView(windows: group.windows,
                                      availableHeight: screen.visibleFrame.height - TaskbarMetrics.height - 24,
                                      delay: delay,
                                      icon: iconProvider,
                                      activate: { [weak self] item in self?.activateIfLive(item, dismiss: true) },
                                      close: { [weak self] item in self?.closeIfLive(item) },
                                      fileHover: { [weak self] item in self?.activateIfLive(item, dismiss: false) })
        view.canPerformActions = { [weak self, weak view] in
            guard let self, let view else { return false }
            return self.windowList === view && self.popup.isPresented
        }
        let frame = listFrame(anchor: anchor, contentSize: view.frame.size, screen: screen)
        popup.present(content: view, frame: frame, anchorWindow: attachedWindow)
        listOpenedByClick = openedByClick
        if openedByClick { popup.makeKey() }
        windowList = view
        listGroupID = group.id
        listSignature = group.windows.map(\.item)
        view.onHover = { [weak self, weak view] _ in
            guard let self, let view, self.windowList === view else { return }
            self.updateListDismissal()
        }
    }

    private func showOverflow(openedByClick: Bool = false) {
        guard let anchor = layoutResult.overflowFrame else { return }
        let ids = Set(layoutResult.overflowGroups)
        let windows = groups.filter { ids.contains($0.id) }.flatMap(\.windows)
        showWindowList(group: TaskbarGroupPresentation(id: "overflow", name: String(localized: "More windows"), windows: windows),
                    anchor: anchor, openedByClick: openedByClick)
    }

    private func showContextMenu(buttonID: String, event: NSEvent) {
        guard canUseWindowActions(), buttonViews[buttonID] != nil,
              let button = layoutResult.buttons.first(where: { $0.id == buttonID }),
              let group = groups.first(where: { $0.id == button.groupID }) else { return }
        dismissPopups()
        let entries = TaskbarContextMenuModel.actions(button: button, group: group).map { action in
            switch action {
            case let .closeWindow(id):
                return TaskbarMenuEntry(title: String(localized: "Close window"), symbol: "xmark", action: { [weak self] in self?.closeIfLive(id, expectedWindows: group.windows) })
            case let .closeWindows(ids):
                return TaskbarMenuEntry(title: String(localized: "Close all windows"), symbol: "xmark", action: { [weak self] in
                    guard let self else { return }
                    self.actions.withCloseBatch {
                        for id in ids { self.closeIfLive(id, expectedWindows: group.windows) }
                    }
                })
            case .quitApplication:
                let representedWindows = group.windows.filter { button.windowIDs.contains($0.id) }
                return TaskbarMenuEntry(title: String(localized: "Quit"), symbol: "power", action: { [weak self] in
                    guard let self, self.canUseWindowActions(),
                          let current = self.groups.first(where: { $0.id == group.id }) else { return }
                    let survivors = current.windows.filter { live in
                        representedWindows.contains { $0.item.representsSameProcess(as: live.item) }
                    }
                    guard !survivors.isEmpty else { return }
                    self.actions.quit(TaskbarGroupPresentation(id: current.id, name: current.name, windows: survivors))
                })
            }
        }
        contextMenu.present(entries: entries, event: event, view: self)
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

    private func dragFrames(in result: TaskbarLayoutResult) -> (slot: CGRect, displayed: CGRect)? {
        guard let id = draggedGroupID, let dragGeometry else { return nil }
        let slot = result.buttons.filter { $0.groupID == id }.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        guard !slot.isNull else { return nil }
        let occupied = result.buttons.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        return (slot, dragGeometry.frame(pointer: dragPointer, groupWidth: slot.width, occupiedBounds: occupied))
    }

    private func beginGroupDrag(_ id: String, event: NSEvent, start: CGPoint) {
        guard let group = groups.first(where: { $0.id == id }), !group.windows.isEmpty else { return }
        dismissPopups()
        cancelFileHover()
        let rectangles = layoutResult.buttons.filter { $0.groupID == id }.map(\.frame)
        guard let first = rectangles.first else { return }
        let frame = rectangles.dropFirst().reduce(first) { $0.union($1) }
        draggedGroupID = id
        dragMembers = group.windows.map(\.id)
        dragButtonIDs = Set(layoutResult.buttons.filter { $0.groupID == id }.map(\.id))
        dragPointer = convert(event.locationInWindow, from: nil)
        dragGeometry = .make(pointer: convert(start, from: nil), groupFrame: frame)
        suppressClick = true
        needsLayout = true
    }

    private func moveGroupDrag(event: NSEvent) {
        guard let id = draggedGroupID else { return }
        layoutSubtreeIfNeeded()
        dragPointer = convert(event.locationInWindow, from: nil)
        let previousTarget = groupDrag.target
        if bounds.contains(dragPointer), let frames = dragFrames(in: layoutResult) {
            groupDrag.update(groupID: id, draggedFrame: frames.displayed,
                             buttons: layoutResult.buttons, liveGroups: groups.map(\.id))
        }
        if groupDrag.target != previousTarget {
            needsLayout = true
            layoutSubtreeIfNeeded()
        } else if let frames = dragFrames(in: layoutResult) {
            for layout in layoutResult.buttons where layout.groupID == id {
                guard let view = buttonViews[layout.id] else { continue }
                view.layer?.removeAllAnimations()
                view.frame = interactionFrame(for: layout.frame).offsetBy(dx: frames.displayed.minX - frames.slot.minX, dy: 0)
            }
        }
    }

    private func endGroupDrag(event: NSEvent?, cancelled: Bool) {
        guard let id = draggedGroupID else { return }
        let inside = event.map { bounds.contains(convert($0.locationInWindow, from: nil)) } ?? false
        let target = !cancelled && inside ? groupDrag.target : nil
        if let target {
            let lookup = Dictionary(groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            groups = groupDrag.order(groups.map(\.id)).compactMap { lookup[$0] }
            actions.reorder(id, target.groupID, target.after)
        }
        draggedGroupID = nil
        dragGeometry = nil
        dragMembers = []
        dragButtonIDs = []
        groupDrag.cancel()
        suppressClick = false
        animateNextLayout = true
        needsLayout = true
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard canUseWindowActions(), sender.draggingPasteboard.availableType(from: [.fileURL]) != nil,
              let buttonID = fileHoverButtonID(at: sender.draggingLocation) else {
            pointerAnchor = nil
            finishFileHover()
            return []
        }
        pointerAnchor = .fileDrag(buttonID)
        updateListDismissal()
        scheduleFileHover(buttonID: buttonID, at: sender.draggingLocation)
        return .generic
    }

    private func fileHoverButtonID(at location: CGPoint) -> String? {
        let point = convert(location, from: nil)
        if overflowButton?.frame.contains(point) == true { return "overflow" }
        return layoutResult.buttons.first(where: { buttonViews[$0.id]?.frame.contains(point) == true })?.id
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        finishFileHover()
        groupDrag.cancel()
        needsLayout = true
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) { finishFileHover() }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        finishFileHover()
        return false
    }

    private func finishFileHover() {
        cancelFileHover()
        if case .fileDrag = pointerAnchor { pointerAnchor = nil }
        updateListDismissal()
    }

    func scheduleFileHover(buttonID: String, at location: CGPoint? = nil) {
        let button = layoutResult.buttons.first(where: { $0.id == buttonID })
        let group = button.flatMap { button in groups.first(where: { $0.id == button.groupID }) }
        guard canUseWindowActions(), leadingSlot?.isPresented() != true, buttonID == "overflow" || group != nil else {
            cancelFileHover()
            return
        }
        fileDragLocation = location
        let expectedWindow = button.flatMap { button in group?.windows.first(where: { button.windowIDs.contains($0.id) }) }
        fileHover.schedule(target: buttonID, after: .milliseconds(600)) { [weak self] in
            guard let self else { return }
            if let location = self.fileDragLocation {
                self.layoutSubtreeIfNeeded()
                guard self.fileHover.target == buttonID, self.fileHoverButtonID(at: location) == buttonID else {
                    self.finishFileHover()
                    return
                }
            }
            if buttonID == "overflow" {
                self.showOverflow()
                return
            }
            guard let button = self.layoutResult.buttons.first(where: { $0.id == buttonID }),
                  let group = self.groups.first(where: { $0.id == button.groupID }) else {
                self.cancelFileHover()
                return
            }
            if button.isCombined { self.showWindowList(group: group, anchor: button.frame) }
            else if let expectedWindow,
                    group.windows.contains(where: { $0.item.representsSameWindow(as: expectedWindow.item) }) {
                self.activateIfLive(expectedWindow, dismiss: true)
            } else { self.cancelFileHover() }
        }
    }

    private func activateIfLive(_ item: TaskbarWindowPresentation, dismiss: Bool) {
        guard canUseWindowActions(),
              groups.flatMap(\.windows).contains(where: { $0.item.representsSameWindow(as: item.item) }) else { return }
        if dismiss { dismissPopups() }
        actions.activate(item.item.actionIdentity)
    }

    private func closeIfLive(_ id: String, expectedWindows: [TaskbarWindowPresentation]) {
        guard let item = expectedWindows.first(where: { $0.item.actionWindowID == id }) else { return }
        closeIfLive(item)
    }

    private func closeIfLive(_ expected: TaskbarWindowPresentation) {
        guard canUseWindowActions(),
              groups.flatMap(\.windows).contains(where: { $0.item.representsSameWindow(as: expected.item) }) else { return }
        actions.close(expected.item.actionIdentity)
    }

    private func cancelFileHover() {
        fileHover.cancel()
        fileDragLocation = nil
    }
}
