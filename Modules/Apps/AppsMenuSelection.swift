import AppKit

@MainActor
final class AppsMenuSelection {
    private let commands: AppsMenuCommands
    private let dismiss: () -> Void
    weak var folderEditor: AppsMenuFolder?
    private let footer: AppsRunningFooter
    private let runningMenu: AppsRunningMenu
    private let store: AppsMenuStore

    init(commands: AppsMenuCommands, dismiss: @escaping () -> Void, footer: AppsRunningFooter,
         runningMenu: AppsRunningMenu, store: AppsMenuStore) {
        self.commands = commands
        self.dismiss = dismiss
        self.footer = footer
        self.runningMenu = runningMenu
        self.store = store
    }

    weak var host: NSView?

    func launchPinned(_ app: AppsMenuApplication, from button: AppsMenuButton) {
        guard store.matchesPinnedTarget(app) else { return }
        openApplication(app, from: button)
    }

    func launch(_ app: AppsMenuApplication, from button: AppsMenuButton) {
        guard store.catalogSnapshot?.all?.contains(where: { $0.id == app.id && $0.url == app.url }) == true else { return }
        openApplication(app, from: button)
    }

    func openApplication(_ app: AppsMenuApplication, from button: AppsMenuButton) {
        guard canSelect(button) else { return }
        store.launcher.launch(app, intent: .foreground, beforeOpening: dismissSelection)
    }

    func canSelect(_ button: AppsMenuButton) -> Bool {
        guard let host else { return false }
        return commands.isActive && button.isEnabled && !button.isHiddenOrHasHiddenAncestor &&
            button.isDescendant(of: host) && (folderEditor?.folderGlass.map { button.isDescendant(of: $0) } ?? true)
    }

    func dismissSelection() {
        commands.stop()
        runningMenu.invalidate()
        footer.stopMotion(settle: false)
        dismiss()
    }
}

@MainActor
final class AppsFooterButtons: AppsRunningFooterDelegate {
    private let buttonTransition: TimeInterval
    private let commands: AppsMenuCommands
    private let footer: AppsRunningFooter
    private let hover: AppsMenuHover
    private let pinnedItems: AppsPinnedItems
    private let reduceMotion: () -> Bool
    private let runningMenu: AppsRunningMenu
    private let selectionActions: AppsMenuSelection
    private let store: AppsMenuStore

    init(buttonTransition: TimeInterval, commands: AppsMenuCommands, footer: AppsRunningFooter,
         hover: AppsMenuHover, pinnedItems: AppsPinnedItems, reduceMotion: @escaping () -> Bool,
         runningMenu: AppsRunningMenu, selectionActions: AppsMenuSelection, store: AppsMenuStore) {
        self.buttonTransition = buttonTransition
        self.commands = commands
        self.footer = footer
        self.hover = hover
        self.pinnedItems = pinnedItems
        self.reduceMotion = reduceMotion
        self.runningMenu = runningMenu
        self.selectionActions = selectionActions
        self.store = store
    }

    var acceptsMenuActions: Bool { commands.isActive }
    var allowsFooterMotion: Bool { pinnedItems.folderID == nil && !reduceMotion() }
    func footerGeometryChanged() { hover.refreshHover() }
    func footerScrolled(_ event: NSEvent) { hover.refreshHoverForWheel(event) }

    func makeRunningButton(_ key: AppsRunningFooter.Key, title: String) -> AppsMenuButton {
        let button = AppsMenuButton(title: title, buttonTransition: buttonTransition, style: .running) { [weak self] button in
            guard let self, commands.isActive, let content = footer.content(for: key, button: button) else { return }
            if let manager = content.fileManager {
                selectionActions.openApplication(manager, from: button)
            } else if let process = content.process, !process.isTerminated, selectionActions.canSelect(button) {
                selectionActions.dismissSelection()
                store.launcher.reopen(process)
            }
        }
        button.presentContextMenu = runningMenu.presentMenu
        button.contextMenu = { [weak self, weak button] in
            guard let self, let button, let content = footer.content(for: key, button: button),
                  let process = content.process else { return nil }
            let processRevision = content.processRevision
            let revision = button.catalogBindingRevision
            return runningMenu.menu(for: process, allowsQuit: key != .fileManager) { [weak self, weak button] in
                guard let self, let button, button.catalogBindingRevision == revision,
                      let content = self.footer.content(for: key, button: button),
                      content.processRevision == processRevision, let current = content.process else { return false }
                return current.isEqual(process) && !process.isTerminated
            }
        }
        hover.attachHover(to: button)
        return button
    }
}
