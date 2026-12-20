import AppKit
import QuartzCore

struct TaskbarPointerEntries {
    private var latestPointerEntry: TimeInterval = -.infinity
    mutating func accept(_ timestamp: TimeInterval) -> Bool {
        guard timestamp >= latestPointerEntry else { return false }
        latestPointerEntry = timestamp
        return true
    }
}

@MainActor
final class TaskbarWindowLists {
    private let strip: TaskbarButtonStrip
    private let commands: TaskbarWindowCommands
    weak var files: TaskbarFileHover?
    private var entries = TaskbarPointerEntries()
    private enum PointerAnchor: Equatable {
        case mouse(String)
        case fileDrag(String)

        var buttonID: String {
            switch self {
            case let .mouse(id), let .fileDrag(id): id
            }
        }
    }

    var admitWindowList: (_ openedByClick: Bool) -> Bool = { _ in true }
    private let popup: any TaskbarPopupPresenting
    private var listGroupID: String?
    private var listSignature: [StripItem] = []
    private weak var windowList: TaskbarWindowListView?
    private var listOpenedByClick = false
    var hasClickedWindowList: Bool { listOpenedByClick && popup.isPresented }
    var hasExplicitPopup: Bool { hasClickedWindowList || leadingSlot?.isPresented() == true }
    private(set) var leadingSlot: TaskbarLeadingSlot?
    private var pointerAnchor: PointerAnchor?
    private var hoverTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?
    private let delay: TaskbarDelayedAction.Delay

    init(strip: TaskbarButtonStrip, commands: TaskbarWindowCommands,
         popup: any TaskbarPopupPresenting, delay: @escaping TaskbarDelayedAction.Delay) {
        self.strip = strip
        self.commands = commands
        self.popup = popup
        self.delay = delay
        popup.onDismiss = { [weak self] in
            self?.cancelDismiss()
            self?.listGroupID = nil
            self?.listSignature = []
            self?.windowList = nil
            self?.listOpenedByClick = false
        }
    }

    isolated deinit {
        hoverTask?.cancel()
        dismissTask?.cancel()
    }

    var hasList: Bool { windowList != nil }

    func refreshIcons() { windowList?.refreshIcons() }

    func admitLeadingPopup() -> Bool {
        guard admitWindowList(true) else { return false }
        pointerAnchor = nil
        hoverTask?.cancel()
        cancelDismiss()
        popup.dismissImmediately()
        commands.contextMenu.dismiss()
        files?.cancelFileHover()
        return true
    }

    func install(_ slot: TaskbarLeadingSlot) { leadingSlot = slot }

    func acceptPointerEntry(_ timestamp: TimeInterval) -> Bool { entries.accept(timestamp) }

    func fileEntered(_ buttonID: String) {
        pointerAnchor = .fileDrag(buttonID)
        updateListDismissal()
    }

    func clearPointerAnchor() { pointerAnchor = nil }

    func fileExited() {
        if case .fileDrag = pointerAnchor { pointerAnchor = nil }
        updateListDismissal()
    }

    func updateOpenList(using groupLookup: [String: TaskbarGroupPresentation],
                                overflowWindows: [TaskbarWindowPresentation]) {
        guard let listGroupID, let windowList else { return }
        let anchor: CGRect?
        let liveWindows: [TaskbarWindowPresentation]?
        if listGroupID == "overflow" {
            anchor = strip.layoutResult.overflowFrame
            liveWindows = overflowWindows
        } else {
            anchor = strip.layoutResult.buttons.first { $0.groupID == listGroupID && $0.isCombined }?.frame
            liveWindows = groupLookup[listGroupID]?.windows
        }
        guard let anchor, let liveWindows, listMatches(liveWindows) else {
            popup.dismiss()
            return
        }
        windowList.updateTitles(windows: liveWindows)
        if let screen = strip.host?.attachedWindow?.screen ?? NSScreen.main {
            popup.updateFrame(listFrame(anchor: anchor, contentSize: windowList.frame.size, screen: screen))
        }
    }

    func hover(buttonID: String, entered: Bool) {
        guard strip.canUseWindowActions(), !hasExplicitPopup else { return }
        let anchor = PointerAnchor.mouse(buttonID)
        if entered { pointerAnchor = anchor }
        else {
            guard pointerAnchor == anchor else { return }
            pointerAnchor = nil
        }
        hoverTask?.cancel()
        updateListDismissal()
        guard entered, let button = strip.buttonViews[buttonID], button.isCombined else { return }
        let delay = delay
        hoverTask = Task { @MainActor [weak self, weak button] in
            await delay(.milliseconds(400))
            guard !Task.isCancelled, let self, self.pointerAnchor == anchor,
                  let button, self.strip.buttonViews[buttonID] === button, button.acceptsDelayedHover,
                  let layout = self.strip.layoutResult.buttons.first(where: { $0.id == buttonID }), layout.isCombined,
                  let group = self.strip.groups.first(where: { $0.id == layout.groupID }) else { return }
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
        commands.contextMenu.dismiss()
    }

    func dismissLeadingSlot() { leadingSlot?.dismiss(true) }

    private func listFrame(anchor: CGRect, contentSize: CGSize, screen: NSScreen) -> CGRect {
        let screenAnchor = strip.host.flatMap { host in
            host.attachedWindow?.convertToScreen(host.convert(anchor, to: nil))
        } ?? anchor
        return TaskbarPopupGeometry.frame(anchor: screenAnchor, contentSize: contentSize, screen: screen.frame)
    }

    private func listMatches(_ windows: [TaskbarWindowPresentation]) -> Bool {
        listSignature.elementsEqual(windows.map(\.item)) { $0.representsSameWindow(as: $1) }
    }

    func showWindowList(group: TaskbarGroupPresentation, anchor: CGRect, openedByClick: Bool = false) {
        guard strip.canUseWindowActions(), openedByClick || !hasExplicitPopup,
              let screen = strip.host?.attachedWindow?.screen ?? NSScreen.main,
              admitWindowList(openedByClick) else { return }
        cancelDismiss()
        if openedByClick {
            leadingSlot?.dismiss(false)
            hoverTask?.cancel()
            files?.cancelFileHover()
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
                                      icon: strip.iconProvider,
                                      activate: { [weak self] item in self?.commands.activateIfLive(item, dismiss: true) },
                                      close: { [weak self] item in self?.commands.closeIfLive(item) },
                                      fileHover: { [weak self] item in self?.commands.activateIfLive(item, dismiss: false) })
        view.canPerformActions = { [weak self, weak view] in
            guard let self, let view else { return false }
            return self.windowList === view && self.popup.isPresented
        }
        let frame = listFrame(anchor: anchor, contentSize: view.frame.size, screen: screen)
        popup.present(content: view, frame: frame, anchorWindow: strip.host?.attachedWindow)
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

    func showOverflow(openedByClick: Bool = false) {
        guard let anchor = strip.layoutResult.overflowFrame else { return }
        let windows = TaskbarPresentation.overflowWindows(in: strip.groups, groupIDs: strip.layoutResult.overflowGroups)
        showWindowList(group: TaskbarGroupPresentation(id: "overflow", name: String(localized: "More windows"), windows: windows),
                    anchor: anchor, openedByClick: openedByClick)
    }

}

@MainActor
private final class TaskbarMenuTargets {
    let groupID: String
    private(set) var windows: [TaskbarWindowPresentation]

    init(groupID: String, windows: [TaskbarWindowPresentation]) {
        self.groupID = groupID
        self.windows = windows
    }

    func retain(in groups: [TaskbarGroupPresentation]) {
        guard !windows.isEmpty else { return }
        guard let group = groups.first(where: { $0.id == groupID }) else {
            windows.removeAll()
            return
        }
        let current = Dictionary(group.windows.map { ($0.id, $0.item) }, uniquingKeysWith: { first, _ in first })
        windows.removeAll { current[$0.id]?.representsSameWindow(as: $0.item) != true }
    }
}

@MainActor
final class TaskbarWindowCommands {
    let contextMenu: any TaskbarContextMenuPresenting
    private let strip: TaskbarButtonStrip
    weak var lists: TaskbarWindowLists?
    var actions = TaskbarViewActions()
    private weak var menuTargets: TaskbarMenuTargets?

    func retainMenuTargets(in groups: [TaskbarGroupPresentation]) {
        menuTargets?.retain(in: groups)
    }

    init(strip: TaskbarButtonStrip, contextMenu: any TaskbarContextMenuPresenting) {
        self.strip = strip
        self.contextMenu = contextMenu
        contextMenu.visibilityChanged = { [weak self] visible in self?.actions.contextMenuVisibilityChanged(visible) }
    }

    func showContextMenu(buttonID: String, event: NSEvent) {
        guard let host = strip.host, strip.canUseWindowActions(), strip.buttonViews[buttonID] != nil,
              let button = strip.layoutResult.buttons.first(where: { $0.id == buttonID }),
              let group = strip.groups.first(where: { $0.id == button.groupID }) else { return }
        lists?.dismissPopups()
        let menu = TaskbarContextMenuModel(button: button, group: group)
        menuTargets?.retain(in: [])
        let targets = TaskbarMenuTargets(groupID: group.id, windows: menu.representedWindows)
        menuTargets = targets
        let entries = menu.actions.map { action in
            switch action {
            case let .closeWindow(id):
                return TaskbarMenuEntry(title: String(localized: "Close window"), symbol: "xmark", action: { [weak self] in self?.closeIfLive(id, expectedWindows: targets.windows) })
            case let .closeWindows(ids):
                return TaskbarMenuEntry(title: String(localized: "Close all windows"), symbol: "xmark", action: { [weak self] in
                    guard let self else { return }
                    self.actions.withCloseBatch {
                        for id in ids { self.closeIfLive(id, expectedWindows: targets.windows) }
                    }
                })
            case .quitApplication:
                return TaskbarMenuEntry(title: String(localized: "Quit"), symbol: "power", action: { [weak self] in
                    guard let self, self.strip.canUseWindowActions(),
                          let current = self.strip.groups.first(where: { $0.id == targets.groupID }) else { return }
                    let survivors = current.windows.filter { live in
                        targets.windows.contains { $0.item.representsSameProcess(as: live.item) }
                    }
                    guard !survivors.isEmpty else { return }
                    self.actions.quit(TaskbarGroupPresentation(id: current.id, name: current.name, windows: survivors))
                })
            }
        }
        contextMenu.present(entries: entries, event: event, view: host)
    }

    func activateIfLive(_ item: TaskbarWindowPresentation, dismiss: Bool) {
        guard strip.canUseWindowActions(),
              strip.groups.flatMap(\.windows).contains(where: { $0.item.representsSameWindow(as: item.item) }) else { return }
        if dismiss { lists?.dismissPopups() }
        actions.activate(item.item.actionIdentity)
    }

    private func closeIfLive(_ id: String, expectedWindows: [TaskbarWindowPresentation]) {
        guard let item = expectedWindows.first(where: { $0.item.actionWindowID == id }) else { return }
        closeIfLive(item)
    }

    func closeIfLive(_ expected: TaskbarWindowPresentation) {
        guard strip.canUseWindowActions(),
              strip.groups.flatMap(\.windows).contains(where: { $0.item.representsSameWindow(as: expected.item) }) else { return }
        actions.close(expected.item.actionIdentity)
    }

}
