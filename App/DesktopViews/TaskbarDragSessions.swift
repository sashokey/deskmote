import AppKit
import QuartzCore

@MainActor
final class TaskbarGroupReorder {
    private let strip: TaskbarButtonStrip
    private let commands: TaskbarWindowCommands
    private let lists: TaskbarWindowLists
    private let files: TaskbarFileHover
    private(set) var draggedGroupID: String?
    private var dragMembers: [WindowActionIdentity] = []
    private var dragButtonIDs = Set<String>()
    private var dragGeometry: TaskbarDragGeometry?
    private var dragPointer = CGPoint.zero
    private(set) var animateNextLayout = false
    private var groupDrag = TaskbarGroupDrag()
    private(set) var suppressClick = false

    init(strip: TaskbarButtonStrip, commands: TaskbarWindowCommands, lists: TaskbarWindowLists, files: TaskbarFileHover) {
        self.strip = strip
        self.commands = commands
        self.lists = lists
        self.files = files
    }

    func reconcile(_ groups: [TaskbarGroupPresentation]) {
        groupDrag.reconcile(liveGroups: groups.map(\.id))
        if let draggedGroupID, groups.first(where: { $0.id == draggedGroupID })?.windows.map(\.item.actionIdentity) != dragMembers {
            endGroupDrag(event: nil, cancelled: true)
        }
    }

    func previewOrder() -> [String]? {
        groupDrag.target.map { _ in groupDrag.order(strip.groups.map(\.id)) }
    }

    func invalidated(by result: TaskbarLayoutResult) -> Bool {
        guard let draggedGroupID else { return false }
        return Set(result.buttons.filter { $0.groupID == draggedGroupID }.map(\.id)) != dragButtonIDs
    }

    func consumeAnimation(changed: Bool) -> Bool {
        defer { animateNextLayout = false }
        return animateNextLayout || (changed && draggedGroupID != nil)
    }

    func clearPreview() { groupDrag.cancel() }

    func dragFrames(in result: TaskbarLayoutResult) -> (slot: CGRect, displayed: CGRect)? {
        guard let id = draggedGroupID, let dragGeometry, let bounds = result.dragBounds(for: id) else { return nil }
        return (bounds.slot, dragGeometry.frame(pointer: dragPointer, groupWidth: bounds.slot.width,
                                                occupiedBounds: bounds.occupied))
    }

    func beginGroupDrag(_ id: String, event: NSEvent, start: CGPoint) {
        guard let host = strip.host else { return }
        guard let group = strip.groups.first(where: { $0.id == id }), !group.windows.isEmpty else { return }
        lists.dismissPopups()
        files.cancelFileHover()
        guard let source = strip.layoutResult.dragSource(for: id) else { return }
        draggedGroupID = id
        dragMembers = group.windows.map(\.item.actionIdentity)
        dragButtonIDs = source.ids
        dragPointer = host.convert(event.locationInWindow, from: nil)
        dragGeometry = .make(pointer: host.convert(start, from: nil), groupFrame: source.frame)
        suppressClick = true
        host.needsLayout = true
    }

    func moveGroupDrag(event: NSEvent) {
        guard let host = strip.host else { return }
        guard let id = draggedGroupID else { return }
        host.layoutSubtreeIfNeeded()
        dragPointer = host.convert(event.locationInWindow, from: nil)
        let previousTarget = groupDrag.target
        let frames = dragFrames(in: strip.layoutResult)
        if host.bounds.contains(dragPointer), let frames {
            groupDrag.update(groupID: id, draggedFrame: frames.displayed,
                             buttons: strip.layoutResult.buttons, liveGroups: strip.groups.map(\.id))
        }
        if groupDrag.target != previousTarget {
            host.needsLayout = true
            host.layoutSubtreeIfNeeded()
        } else if let frames {
            for layout in strip.layoutResult.buttons where layout.groupID == id {
                guard let view = strip.buttonViews[layout.id] else { continue }
                view.layer?.removeAllAnimations()
                view.frame = strip.interactionFrame(for: layout.frame).offsetBy(dx: frames.displayed.minX - frames.slot.minX, dy: 0)
            }
        }
    }

    func endGroupDrag(event: NSEvent?, cancelled: Bool) {
        guard let host = strip.host else { return }
        guard let id = draggedGroupID else { return }
        let inside = event.map { host.bounds.contains(host.convert($0.locationInWindow, from: nil)) } ?? false
        let target = !cancelled && inside ? groupDrag.target : nil
        if let target {
            let lookup = Dictionary(strip.groups.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            strip.setGroups(groupDrag.order(strip.groups.map(\.id)).compactMap { lookup[$0] }, remeasure: false)
            commands.actions.reorder(id, target.groupID, target.after)
        }
        draggedGroupID = nil
        dragGeometry = nil
        dragMembers = []
        dragButtonIDs = []
        groupDrag.cancel()
        suppressClick = false
        animateNextLayout = true
        host.needsLayout = true
    }
}

@MainActor
final class TaskbarFileHover {
    private let strip: TaskbarButtonStrip
    private let commands: TaskbarWindowCommands
    private let lists: TaskbarWindowLists
    private let fileHover: TaskbarDelayedAction
    private var fileDragLocation: CGPoint?

    init(strip: TaskbarButtonStrip, commands: TaskbarWindowCommands, lists: TaskbarWindowLists,
         delay: @escaping TaskbarDelayedAction.Delay) {
        self.strip = strip
        self.commands = commands
        self.lists = lists
        fileHover = TaskbarDelayedAction(delay: delay)
    }

    isolated deinit { fileHover.cancel() }

    var hasLocation: Bool { fileDragLocation != nil }

    func retarget(_ buttonID: String) {
        if fileHover.target == buttonID { cancelFileHover() }
    }

    func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard strip.canUseWindowActions(), sender.draggingPasteboard.availableType(from: [.fileURL]) != nil,
              let buttonID = fileHoverButtonID(at: sender.draggingLocation) else {
            lists.clearPointerAnchor()
            finishFileHover()
            return []
        }
        lists.fileEntered(buttonID)
        scheduleFileHover(buttonID: buttonID, at: sender.draggingLocation)
        return .generic
    }

    private func fileHoverButtonID(at location: CGPoint) -> String? {
        guard let point = strip.host?.convert(location, from: nil) else { return nil }
        if strip.overflowButton?.frame.contains(point) == true { return "overflow" }
        return strip.layoutResult.buttons.first(where: { strip.buttonViews[$0.id]?.frame.contains(point) == true })?.id
    }

    func finishFileHover() {
        cancelFileHover()
        lists.fileExited()
    }

    func scheduleFileHover(buttonID: String, at location: CGPoint? = nil) {
        let button = strip.layoutResult.buttons.first(where: { $0.id == buttonID })
        let group = button.flatMap { button in strip.groups.first(where: { $0.id == button.groupID }) }
        guard strip.canUseWindowActions(), lists.leadingSlot?.isPresented() != true, buttonID == "overflow" || group != nil else {
            cancelFileHover()
            return
        }
        fileDragLocation = location
        let expectedWindow = button.flatMap { button in group?.windows.first(where: { button.windowIDs.contains($0.id) }) }
        fileHover.schedule(target: buttonID, after: .milliseconds(600)) { [weak self] in
            guard let self else { return }
            if let location = self.fileDragLocation {
                self.strip.host?.layoutSubtreeIfNeeded()
                guard self.fileHover.target == buttonID, self.fileHoverButtonID(at: location) == buttonID else {
                    self.finishFileHover()
                    return
                }
            }
            if buttonID == "overflow" {
                self.lists.showOverflow()
                return
            }
            guard let button = self.strip.layoutResult.buttons.first(where: { $0.id == buttonID }),
                  let group = self.strip.groups.first(where: { $0.id == button.groupID }) else {
                self.cancelFileHover()
                return
            }
            if button.isCombined { self.lists.showWindowList(group: group, anchor: button.frame) }
            else if let expectedWindow,
                    group.windows.contains(where: { $0.item.representsSameWindow(as: expectedWindow.item) }) {
                self.commands.activateIfLive(expectedWindow, dismiss: true)
            } else { self.cancelFileHover() }
        }
    }

    func cancelFileHover() {
        fileHover.cancel()
        fileDragLocation = nil
    }
}
