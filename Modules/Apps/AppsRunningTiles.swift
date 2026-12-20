import AppKit

@MainActor
final class AppsRunningTiles {
    typealias Key = AppsRunningFooter.Key
    typealias Content = AppsRunningFooter.Content
    private let icons: AppsMenuIcons
    private var runningTiles: [Key: Tile] = [:]
    private var runningFooterOrder: [Key] = []
    private struct Tile {
        let button: AppsMenuButton
        let content: Content
        let icon: NSImageView
        let indicator: AppsMenuBox?
    }

    struct Change {
        let target: AppsRunningFooterGeometry
        let inserted: Set<Key>
        let hasNewMembers: Bool
        let orderChanged: Bool
    }

    init(icons: AppsMenuIcons) { self.icons = icons }

    var hasManager: Bool { runningTiles[.fileManager] != nil }
    var frames: [Key: CGRect] { runningTiles.mapValues { $0.button.frame } }

    func button(for key: Key) -> AppsMenuButton? { runningTiles[key]?.button }

    func removeInsertionAnimations() {
        for tile in runningTiles.values { tile.button.layer?.removeAnimation(forKey: "apps-running-appear") }
    }

    func orderedButtons(entering: Set<Key>) -> [AppsMenuButton] {
        let scrolling = runningFooterOrder.filter { $0 != .fileManager }
        let staged = scrolling.filter { entering.contains($0) } + scrolling.filter { !entering.contains($0) }
        return staged.compactMap { runningTiles[$0]?.button }
    }

    func content(for key: Key, button: AppsMenuButton) -> Content? {
        guard let tile = runningTiles[key], tile.button === button else { return nil }
        return tile.content
    }

    func reconcile(_ runningApps: [AppsRunningApplications.RunningEntry], manager: AppsMenuApplication?,
                   in host: NSView, delegate: any AppsRunningFooterDelegate, current: AppsRunningFooterGeometry,
                   animate: Bool, transitions: AppsRunningTransitions) -> Change {
        let layout = AppsRunningFooterLayout(bounds: host.bounds)
        let pitch = layout.pitch
        let oldOrder = runningFooterOrder
        let managerProcess = manager.flatMap { manager in
            runningApps.first { $0.bundleIdentifier == manager.id }?.application
        }
        let applications = runningApps.filter { manager == nil || $0.bundleIdentifier != manager?.id }
        let nextOrder = (manager == nil ? [] : [Key.fileManager])
            + applications.map { .application($0.id) }
        let nextKeys = Set(nextOrder)
        let memberChanged = Set(oldOrder) != nextKeys
        if !animate { transitions.clear() }
        let inserted = animate ? nextKeys.subtracting(oldOrder) : []
        for key in inserted { transitions.cancelExit(for: key) }
        for key in oldOrder where !nextKeys.contains(key) {
            guard let tile = runningTiles.removeValue(forKey: key) else { continue }
            if animate, key != .fileManager { transitions.animateRunningExit(key, button: tile.button) }
            tile.button.removeFromSuperview()
        }

        let target = layout.geometry(for: nextOrder, preferredClipOriginX: current.clipOriginX)
        let iconSize = AppsCatalogGeometry.tileIconSize
        let dotSize: CGFloat = 3
        let dotGap: CGFloat = 2
        let iconTop = (host.bounds.height - iconSize - dotGap - dotSize - 3) / 2 - target.scrollFrame.minY
        let iconFrame = CGRect(x: (pitch - iconSize) / 2, y: iconTop, width: iconSize, height: iconSize)
        let dotFrame = CGRect(x: (pitch - dotSize) / 2, y: iconFrame.maxY + dotGap, width: dotSize, height: dotSize)
        if let manager {
            let content = Content(name: manager.name, url: manager.url,
                                  process: managerProcess, fileManager: manager)
            let button = updateRunningTile(.fileManager, content: content, iconFrame: iconFrame,
                                           dotFrame: dotFrame, delegate: delegate)
            if button.parentView == nil { host.addSubview(button) }
        }
        for app in applications {
            let content = Content(name: app.name, url: app.url, process: app.application)
            _ = updateRunningTile(.application(app.id), content: content, iconFrame: iconFrame,
                                           dotFrame: dotFrame, delegate: delegate)
        }
        runningFooterOrder = nextOrder
        return Change(target: target, inserted: inserted, hasNewMembers: memberChanged, orderChanged: nextOrder != oldOrder)
    }

    private func updateRunningTile(
        _ key: Key, content: Content, iconFrame: CGRect, dotFrame: CGRect, delegate: any AppsRunningFooterDelegate
    ) -> AppsMenuButton {
        let previous = runningTiles[key]
        var content = content
        let button = previous?.button ?? delegate.makeRunningButton(key, title: content.name)
        if let previous {
            content.processRevision = previous.content.processRevision
            if previous.content.process !== content.process { content.processRevision &+= 1 }
            let targetChanged = key == .fileManager
                ? previous.content.fileManager?.url != content.fileManager?.url
                : previous.content.process !== content.process || previous.content.url != content.url
            if targetChanged { button.advanceBinding() }
        }
        if button.title != content.name {
            button.title = content.name
            button.setAccessibilityLabel(content.name)
        }
        let identifier = NSUserInterfaceItemIdentifier(key == .fileManager ? "running-system-file-manager" :
            "running-\(content.process?.processIdentifier ?? 0)")
        if button.identifier != identifier { button.identifier = identifier }
        let icon: NSImageView
        if let previous, previous.content.url == content.url,
           content.url != nil || previous.content.process === content.process {
            icon = previous.icon
            if icon.frame != iconFrame { icon.frame = iconFrame }
        } else {
            previous?.icon.removeFromSuperview()
            if let url = content.url {
                icon = icons.addFileIcon(url, at: iconFrame, to: button)
            } else {
                icon = icons.addIcon(content.process?.icon ?? NSImage(named: NSImage.applicationIconName), at: iconFrame, to: button)
            }
        }
        let indicator: AppsMenuBox?
        if content.process != nil {
            let dot = previous?.indicator ?? AppsMenuBox(radius: dotFrame.width / 2, fill: .labelColor.withAlphaComponent(0.76))
            if dot.frame != dotFrame { dot.frame = dotFrame }
            if dot.parentView == nil { button.addSubview(dot) }
            indicator = dot
        } else {
            previous?.indicator?.removeFromSuperview()
            indicator = nil
        }
        runningTiles[key] = Tile(button: button, content: content, icon: icon, indicator: indicator)
        return button
    }
}
