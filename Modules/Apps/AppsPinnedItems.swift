import AppKit

@MainActor
final class AppsPinnedItems {
    enum Change {
        case pins(reveal: UUID?)
        case expand
        case folder(draft: String?)
    }

    struct Tile {
        let pin: AppsMenuPin
        let apps: [AppsMenuApplication]
    }

    struct Section {
        let tiles: [Tile]
        let canExpand: Bool
    }

    private let store: AppsMenuStore
    private let catalog: AppsCatalogPresentation
    private let commands: AppsMenuCommands
    private let collapsedCount = 12
    private(set) var folderID: UUID?
    var onChange: ((Change) -> Void)?

    init(store: AppsMenuStore, catalog: AppsCatalogPresentation, commands: AppsMenuCommands) {
        self.store = store
        self.catalog = catalog
        self.commands = commands
    }

    private func tile(_ pin: AppsMenuPin) -> Tile? {
        guard let apps = catalog.snapshot?.applications(in: pin), !apps.isEmpty else { return nil }
        return Tile(pin: pin, apps: apps)
    }

    var section: Section {
        let tiles = store.pins.compactMap { tile($0) }
        return Section(tiles: store.expanded ? tiles : Array(tiles.prefix(collapsedCount)),
                       canExpand: tiles.count > collapsedCount)
    }

    func toggleExpansion() {
        store.expanded.toggle()
        onChange?(.expand)
    }

    var openFolderTile: Tile? {
        guard let folderID, let folder = store.pins.first(where: { $0.id == folderID && $0.name != nil }) else {
            return nil
        }
        return tile(folder)
    }

    func openFolder(_ id: UUID, rename: Bool = false) {
        guard let folder = store.pins.first(where: { $0.id == id && $0.name != nil }) else { return }
        folderID = id
        onChange?(.folder(draft: rename ? displayName(for: folder) : nil))
    }

    func closeFolder() { folderID = nil }

    func renameFolder(to name: String) -> Bool {
        guard let folder = openFolderTile?.pin, name != displayName(for: folder) else { return false }
        store.renameFolder(folder.id, to: name)
        return true
    }

    func displayName(for folder: AppsMenuPin) -> String {
        guard let name = folder.name, !name.isEmpty else { return String(localized: "Folder", table: "Apps") }
        return name
    }

    func appMenu(for app: AppsMenuApplication, topLevelPin: UUID? = nil,
                 isCurrent bindingIsCurrent: @escaping () -> Bool = { true }) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let membership = store.pins.first { $0.applicationIDs.contains(app.id) }
        let isCurrent = { [weak self] in
            guard let self, bindingIsCurrent(),
                  self.store.pins.first(where: { $0.applicationIDs.contains(app.id) }) == membership else { return false }
            if membership != nil { return self.store.matchesPinnedTarget(app) }
            return self.store.catalogSnapshot?.all?.contains { $0.id == app.id && $0.url == app.url } == true
        }
        if membership == nil {
            menu.addItem(commands.item(String(localized: "Pin", table: "Apps")) { [weak self] in
                guard isCurrent() else { return }
                self?.updatePins { $0.pin(app) }
            })
        } else {
            menu.addItem(commands.item(String(localized: "Unpin", table: "Apps")) { [weak self] in
                guard isCurrent() else { return }
                self?.updatePins { $0.unpin(app.id) }
            })
        }
        if let pin = membership, pin.name == nil {
            menu.addItem(commands.item(String(localized: "Create Folder", table: "Apps")) { [weak self] in
                guard isCurrent(), let self, let folder = store.createFolder(from: pin.id) else { return }
                onChange?(.pins(reveal: nil))
                openFolder(folder)
            })
        }
        let destinations = membership.map { pin in store.pins.filter { $0.name != nil && $0.id != pin.id } } ?? []
        if !destinations.isEmpty {
            let name = String(localized: "Move to Folder", table: "Apps")
            let submenu = NSMenu(title: name)
            submenu.autoenablesItems = false
            for folder in destinations {
                submenu.addItem(commands.item(displayName(for: folder)) { [weak self] in
                    guard isCurrent() else { return }
                    self?.updatePins { $0.moveApp(app.id, to: folder.id) }
                })
            }
            let item = NSMenuItem(title: name, action: nil, keyEquivalent: "")
            item.submenu = submenu
            menu.addItem(item)
        }
        if membership?.name != nil {
            menu.addItem(commands.item(String(localized: "Remove from Folder", table: "Apps")) { [weak self] in
                guard isCurrent() else { return }
                self?.updatePins { $0.removeFromFolder(app.id) }
            })
        }
        if let topLevelPin { addReordering(to: menu, for: topLevelPin) }
        return menu
    }

    func folderMenu(_ pin: AppsMenuPin) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(commands.item(String(localized: "Rename Folder", table: "Apps")) { [weak self] in
            guard let self, store.pins.contains(pin) else { return }
            openFolder(pin.id, rename: true)
        })
        menu.addItem(commands.item(String(localized: "Unpin", table: "Apps")) { [weak self] in
            guard let self, store.pins.contains(pin) else { return }
            updatePins { $0.unpinEntry(pin.id) }
        })
        addReordering(to: menu, for: pin.id)
        return menu
    }

    private var visiblePinIDs: [UUID] { section.tiles.map(\.pin.id) }

    private func addReordering(to menu: NSMenu, for id: UUID) {
        let pins = visiblePinIDs
        guard let index = pins.firstIndex(of: id), pins.count > 1 else { return }
        menu.addItem(.separator())
        if index > 0 {
            menu.addItem(commands.item(String(localized: "Move Earlier", table: "Apps")) { [weak self] in
                self?.movePin(id, offset: -1)
            })
        }
        if index < pins.count - 1 {
            menu.addItem(commands.item(String(localized: "Move Later", table: "Apps")) { [weak self] in
                self?.movePin(id, offset: 1)
            })
        }
    }

    private func movePin(_ id: UUID, offset: Int) {
        let pins = visiblePinIDs
        guard commands.isActive, let index = pins.firstIndex(of: id),
              pins.indices.contains(index + offset) else { return }
        updatePins(reveal: id) { $0.movePin(id, to: index + offset, among: pins) }
    }

    private func updatePins(reveal: UUID? = nil, _ update: (AppsMenuStore) -> Void) {
        let previous = store.pins
        update(store)
        if store.pins != previous { onChange?(.pins(reveal: reveal)) }
    }

    enum Drop: Equatable {
        case group(UUID)
        case insert(beside: UUID, after: Bool)

        var groupTarget: UUID? {
            if case .group(let target) = self { return target }
            return nil
        }
    }

    struct Drag {
        let source: UUID
        let order: [UUID]
        let frames: [UUID: CGRect]
        let canGroup: Bool
        var drop: Drop?

        func insertionIndex(in order: [UUID], beside target: UUID, after: Bool) -> Int? {
            order.firstIndex(of: target).map { $0 + (after ? 1 : 0) }
        }
    }

    func beginDrag(_ id: UUID, frames: [UUID: CGRect]) -> Drag? {
        let order = visiblePinIDs
        guard order.count > 1, order.contains(id), let pin = store.pins.first(where: { $0.id == id }) else { return nil }
        return Drag(source: id, order: order, frames: frames, canGroup: pin.name == nil && pin.applicationIDs.count == 1)
    }

    func finishDrag(_ drag: Drag, drop: Drop?) {
        guard commands.isActive, visiblePinIDs == drag.order else { return }
        let id = drag.source
        switch drop {
        case .group(let target):
            updatePins { $0.groupPin(id, into: target) }
        case .insert:
            let order = preview(drag, drop: drop)
            guard order != drag.order, let index = order.firstIndex(of: id) else { return }
            updatePins { $0.movePin(id, to: index, among: drag.order) }
        case nil:
            break
        }
    }

    func drop(at point: CGPoint, in drag: Drag, artworkFor: (UUID) -> CGRect?) -> Drop? {
        guard let target = drag.order.first(where: { drag.frames[$0]?.contains(point) == true }),
              target != drag.source, let slot = drag.frames[target] else { return nil }
        if drag.canGroup, let artwork = artworkFor(target),
           artwork.offsetBy(dx: slot.minX, dy: slot.minY).contains(point) {
            return .group(target)
        }
        return .insert(beside: target, after: point.x >= slot.midX)
    }

    func preview(_ drag: Drag, drop: Drop?) -> [UUID] {
        var reordered = drag.order
        if case .insert(let target, let after) = drop {
            reordered.removeAll { $0 == drag.source }
            if let index = drag.insertionIndex(in: reordered, beside: target, after: after) {
                reordered.insert(drag.source, at: index)
            }
        }
        return reordered
    }
}
