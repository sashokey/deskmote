import CoreGraphics
import Foundation

struct TaskbarWindowPresentation: Equatable {
    let item: StripItem
    let title: String
    let isActive: Bool

    var id: String { item.id }
}

struct TaskbarGroupPresentation: Equatable {
    let id: String
    let name: String
    let windows: [TaskbarWindowPresentation]

    var isActive: Bool { windows.contains(where: \.isActive) }
}

enum TaskbarPresentation {
    static func visibleItems(_ items: [StripItem], filter: StripDisplayFilter, spaces: WindowSpaceSnapshot,
                             includePendingTransfers: Bool = false) -> [String: StripItem] {
        let needsPrimaryEvidence = filter.needsPrimaryDisplayEvidence(layoutCount: spaces.layouts.count)
        return Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).filter { _, item in
            let parked = item.status.isParked
            if !parked {
                let matchesDisplay = spaces.matchesExternalDisplay(item.spaceIdentity, displayUUID: item.displayUUID)
                if matchesDisplay, let overlap = item.displayOverlap,
                   filter.connectedUUIDs.count == filter.physicalDisplayCount,
                   let alternate = spaces.alternateDisplay(for: item.spaceIdentity, owner: item.displayUUID,
                                                           overlap: overlap, attachedDisplays: filter.connectedUUIDs) {
                    return alternate == (filter.scope ?? filter.primaryUUID)
                }
                if includePendingTransfers, item.isOnDesktop, filter.connectedUUIDs.count == filter.physicalDisplayCount,
                   let retainedDisplay = spaces.retainedDisplayDuringTransfer(item.spaceIdentity,
                        observedDisplay: item.displayUUID, attachedDisplays: filter.connectedUUIDs) {
                    return retainedDisplay == (filter.scope ?? filter.primaryUUID)
                }
                guard matchesDisplay else { return false }
            }
            let parkedDisplay = parked ? spaces.uniqueDisplay(for: item.spaceIdentity, among: filter.connectedUUIDs) : nil
            let display = parkedDisplay ?? item.displayUUID
            guard filter.shows(displayUUID: display) else { return false }
            if needsPrimaryEvidence, !spaces.layouts.isEmpty {
                guard let main = spaces.layouts["Main"], let identity = item.spaceIdentity,
                      let memberships = spaces.memberships[identity] else { return false }
                return memberships.contains(main.currentSpaceID)
            }
            return spaces.shows(item.spaceIdentity, on: filter.scope ?? filter.resolvedWindowDisplayUUID(display))
        }
    }

    static func groups(items: [StripItem], order: [String], filter: StripDisplayFilter,
                       activeItemID: String?,
                       spaces: WindowSpaceSnapshot = WindowSpaceSnapshot(),
                       appName: (StripItem) -> String) -> [TaskbarGroupPresentation] {
        let lookup = visibleItems(items, filter: filter, spaces: spaces, includePendingTransfers: true)
        var groupOrder: [String] = []
        var members: [String: [TaskbarWindowPresentation]] = [:]
        var names: [String: String] = [:]
        for id in order {
            guard let item = lookup[id] else { continue }
            let key = item.applicationKey
            let name = WindowDisplayTitle.bounded(appName(item))
            if members[key] == nil { groupOrder.append(key) }
            names[key] = name
            members[key, default: []].append(TaskbarWindowPresentation(
                item: item,
                title: WindowDisplayTitle.resolve(rawTitle: item.title, fallbackName: name),
                isActive: item.id == activeItemID
            ))
        }
        return groupOrder.map {
            TaskbarGroupPresentation(id: $0, name: names[$0] ?? $0, windows: members[$0] ?? [])
        }
    }

    static func overflowWindows(in groups: [TaskbarGroupPresentation], groupIDs: [String]) -> [TaskbarWindowPresentation] {
        guard !groupIDs.isEmpty else { return [] }
        let included = Set(groupIDs)
        return groups.lazy.filter { included.contains($0.id) }.flatMap(\.windows)
    }

    static func actionWindowIDs(_ windows: [TaskbarWindowPresentation]) -> [String] {
        var seen = Set<String>()
        return windows.compactMap { window in
            let id = window.item.actionWindowID
            return seen.insert(id).inserted ? id : nil
        }
    }
}

enum TaskbarContextAction: Equatable {
    case closeWindow(String)
    case closeWindows([String])
    case quitApplication
}

struct TaskbarContextMenuModel {
    let representedWindows: [TaskbarWindowPresentation]
    let actions: [TaskbarContextAction]

    init(button: TaskbarButtonLayout, group: TaskbarGroupPresentation) {
        if button.isCombined && group.windows.elementsEqual(button.windowIDs, by: { $0.id == $1 }) {
            representedWindows = group.windows
        } else {
            representedWindows = group.windows.filter { button.windowIDs.contains($0.id) }
        }
        let ids = TaskbarPresentation.actionWindowIDs(representedWindows)
        let quit: [TaskbarContextAction] = group.windows.isEmpty ? [] : [.quitApplication]
        if let first = ids.first {
            actions = [button.isCombined ? .closeWindows(ids) : .closeWindow(first)] + quit
        } else {
            actions = quit
        }
    }
}
