import AppKit
import QuartzCore

@MainActor
private struct TaskbarButtonMeasurements {
    private var measuredLayoutGroups: [String: TaskbarLayoutGroup]?

    mutating func invalidate() { measuredLayoutGroups = nil }

    mutating func inputs(for groups: [TaskbarGroupPresentation]) -> [TaskbarLayoutGroup] {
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
        return groups.compactMap { measuredLayoutGroups?[$0.id] }
    }
}

@MainActor
final class TaskbarButtonStrip {
    weak var host: NSView?
    var onBind: ((TaskbarButtonView, TaskbarButtonLayout?) -> Void)?
    var onRetarget: ((String) -> Void)?
    var canUseWindowActions: () -> Bool = { true }
    var iconProvider: (TaskbarWindowPresentation) -> NSImage? = { _ in nil }
    private(set) var groups: [TaskbarGroupPresentation] = []
    private(set) var layoutResult = TaskbarLayoutResult(buttons: [], overflowGroups: [], overflowFrame: nil, combinedGroups: [])
    private(set) var buttonViews: [String: TaskbarButtonView] = [:]
    private(set) var overflowButton: TaskbarButtonView?
    private var measurements = TaskbarButtonMeasurements()
    private(set) var lastLayoutBounds: CGRect?
    private(set) var lastLayoutLeadingInset: CGFloat?

    func setGroups(_ groups: [TaskbarGroupPresentation], remeasure: Bool) {
        self.groups = groups
        if remeasure { measurements.invalidate() }
    }

    func matchesContent(_ groups: [TaskbarGroupPresentation]) -> Bool {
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

    func updateActiveButtons() {
        let lookup = groupsByID
        for button in layoutResult.buttons {
            guard let group = lookup[button.groupID], let view = buttonViews[button.id] else { continue }
            let active = button.isCombined ? group.isActive
                : group.windows.first(where: { $0.id == button.windowIDs.first })?.isActive == true
            if view.isActiveWindow != active { view.isActiveWindow = active }
        }
    }

    func refreshImages() {
        let lookup = groupsByID
        for button in layoutResult.buttons {
            guard let group = lookup[button.groupID],
                  let item = group.windows.first(where: { button.windowIDs.contains($0.id) }) else { continue }
            buttonViews[button.id]?.image = iconProvider(item)
        }
    }

    func beginLayout(in bounds: CGRect) { lastLayoutBounds = bounds }

    func render(in host: NSView, leadingInset: CGFloat, reorder: TaskbarGroupReorder,
                updateList: ([String: TaskbarGroupPresentation], [TaskbarWindowPresentation]) -> Void) {
        let bounds = host.bounds
        let groupLookup = groupsByID
        let inputs = measurements.inputs(for: groups)
        let previewOrder = reorder.previewOrder()
        lastLayoutLeadingInset = leadingInset
        var result = TaskbarLayout.resolve(groups: inputs, width: bounds.width, previewOrder: previewOrder,
                                           leadingInset: leadingInset)
        if reorder.invalidated(by: result) {
            reorder.endGroupDrag(event: nil, cancelled: true)
            result = TaskbarLayout.resolve(groups: inputs, width: bounds.width, leadingInset: leadingInset)
        }
        let changed = result != layoutResult
        layoutResult = result
        let animateLayout = reorder.consumeAnimation(changed: changed)
        let draggedGroupID = reorder.draggedGroupID
        let dragFrames = reorder.dragFrames(in: result)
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
                host.addSubview(view)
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
            onBind?(view, layout)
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
        let overflowWindows = TaskbarPresentation.overflowWindows(in: groups, groupIDs: result.overflowGroups)
        if let overflowFrame = result.overflowFrame {
            let frame = interactionFrame(for: overflowFrame)
            let view = overflowButton ?? TaskbarButtonView(frame: frame)
            if overflowButton == nil {
                view.canInteract = { [weak self] in self?.canUseWindowActions() ?? false }
                host.addSubview(view)
                overflowButton = view
            }
            let targets = Set(overflowWindows.lazy.map(\.item.actionIdentity))
            updateActionTargets(.list(targets), for: view, buttonID: "overflow")
            view.frame = frame
            if !view.isOverflow { view.isOverflow = true }
            view.title = String(localized: "More windows")
            onBind?(view, nil)
        } else { overflowButton?.removeFromSuperview(); overflowButton = nil }
        updateList(groupLookup, overflowWindows)
    }

    private func updateActionTargets(_ targets: TaskbarButtonView.ActionTargets, for view: TaskbarButtonView,
                                     buttonID: String) {
        if view.updateActionTargets(targets) { onRetarget?(buttonID) }
    }

    func interactionFrame(for visualFrame: CGRect) -> CGRect {
        CGRect(x: visualFrame.minX, y: visualFrame.minY, width: visualFrame.width,
               height: max(0, (host?.bounds.maxY ?? 0) - visualFrame.minY))
    }
}
