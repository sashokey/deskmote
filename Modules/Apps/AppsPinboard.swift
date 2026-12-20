import AppKit

@MainActor
final class AppsPinboard {
    private let storage: AppsPinStorage
    private(set) var pins: [AppsMenuPin]

    init(defaults: UserDefaults) {
        storage = AppsPinStorage(defaults: defaults)
        pins = storage.load()
    }

    func missingReferences(in catalog: AppsMenuCatalog) -> [PinnedFileReference] {
        guard !catalog.allUnavailable else { return [] }
        return pins.flatMap { pin in
            (pin.urls ?? [:]).compactMap { id, url -> PinnedFileReference? in
                guard catalog.application(id, in: pin) == nil,
                      let data = storage.bookmark(for: id) else { return nil }
                return PinnedFileReference(id: id, url: url, bookmark: data)
            }
        }
    }

    func applyRelocations(_ moves: [PinnedFileReference.Move]) {
        let current = moves.filter { move in
            guard let position = location(of: move.source.id) else { return false }
            return pins[position.pin].urls?[move.source.id] == move.source.url
                && storage.bookmark(for: move.source.id) == move.source.bookmark
        }
        guard !current.isEmpty else { return }
        updatePins { entries in
            for move in current {
                guard let position = location(of: move.source.id) else { continue }
                entries[position.pin].urls?[move.source.id] = move.destination
            }
        }
        for move in current {
            storage.setBookmark(move.bookmark, for: move.source.id)
        }
    }

    func pin(_ application: AppsMenuApplication) {
        guard location(of: application.id) == nil else { return }
        let pin = AppsMenuPin(id: UUID(), name: nil, applicationIDs: [application.id], urls: [application.id: application.url])
        updatePins { $0.append(pin) }
        storage.setBookmark(try? application.url.bookmarkData(), for: application.id)
    }

    func matchesPinnedTarget(_ app: AppsMenuApplication, in catalogSnapshot: AppsMenuCatalog?) -> Bool {
        guard let location = location(of: app.id) else { return false }
        return catalogSnapshot?.application(app.id, in: pins[location.pin])?.url == app.url
    }

    func unpin(_ appID: String) {
        guard let location = location(of: appID) else { return }
        updatePins { Self.removeApp(at: location, from: &$0) }
        storage.setBookmark(nil, for: appID)
    }

    func createFolder(from pinID: UUID) -> UUID? {
        guard let index = pins.firstIndex(where: { $0.id == pinID }), pins[index].name == nil else { return nil }
        updatePins { $0[index].name = "" }
        return pinID
    }

    func groupPin(_ id: UUID, into targetID: UUID) {
        guard id != targetID,
              let source = pins.firstIndex(where: { $0.id == id }),
              let target = pins.firstIndex(where: { $0.id == targetID }),
              pins[source].name == nil, pins[source].applicationIDs.count == 1,
              let applicationID = pins[source].applicationIDs.first else { return }
        updatePins {
            $0[target].name = $0[target].name ?? ""
            $0[target].append(applicationID, url: pins[source].urls?[applicationID])
            $0.remove(at: source)
        }
    }

    func moveApp(_ appID: String, to folderID: UUID) {
        guard let location = location(of: appID),
              let target = pins.firstIndex(where: { $0.id == folderID && $0.name != nil }),
              location.pin != target else { return }
        updatePins {
            $0[target].append(appID, url: pins[location.pin].urls?[appID])
            Self.removeApp(at: location, from: &$0)
        }
    }

    func removeFromFolder(_ appID: String) {
        guard let location = location(of: appID), pins[location.pin].name != nil else { return }
        updatePins {
            if $0[location.pin].applicationIDs.count == 1 {
                $0[location.pin].name = nil
            } else {
                Self.removeApp(at: location, from: &$0)
                let urls = pins[location.pin].urls?[appID].map { [appID: $0] }
                $0.insert(.init(id: UUID(), name: nil, applicationIDs: [appID], urls: urls), at: location.pin + 1)
            }
        }
    }

    @discardableResult
    func renameFolder(_ id: UUID, to name: String) -> Bool {
        guard nonEmptyAppValue(name) != nil,
              let index = pins.firstIndex(where: { $0.id == id && $0.name != nil }) else { return false }
        return updatePins { $0[index].name = name }
    }

    func movePin(_ id: UUID, to index: Int, among visibleIDs: [UUID]) {
        let visible = Set(visibleIDs)
        let slots = pins.indices.filter { visible.contains(pins[$0].id) }
        var entries = slots.map { pins[$0] }
        guard entries.map(\.id) == visibleIDs, let source = visibleIDs.firstIndex(of: id) else { return }
        let destination = min(max(index, 0), entries.count - 1)
        guard source != destination else { return }
        let entry = entries.remove(at: source)
        entries.insert(entry, at: destination)
        updatePins { pins in
            for (slot, item) in zip(slots, entries) { pins[slot] = item }
        }
    }

    func unpinEntry(_ id: UUID) {
        guard let entry = pins.first(where: { $0.id == id }) else { return }
        updatePins { $0.removeAll { $0.id == id } }
        for appID in entry.applicationIDs {
            storage.setBookmark(nil, for: appID)
        }
    }

    private func location(of appID: String) -> (pin: Int, member: Int)? {
        for (index, pin) in pins.enumerated() {
            if let member = pin.applicationIDs.firstIndex(of: appID) {
                return (index, member)
            }
        }
        return nil
    }

    private static func removeApp(at location: (pin: Int, member: Int), from entries: inout [AppsMenuPin]) {
        let id = entries[location.pin].applicationIDs.remove(at: location.member)
        entries[location.pin].urls?[id] = nil
        switch entries[location.pin].applicationIDs.count {
        case 0: entries.remove(at: location.pin)
        case 1: entries[location.pin].name = nil
        default: break
        }
    }

    @discardableResult
    private func updatePins(_ edit: (inout [AppsMenuPin]) -> Void) -> Bool {
        var updated = pins
        edit(&updated)
        guard updated != pins, storage.save(updated) else { return false }
        pins = updated
        return true
    }
}

@MainActor
private struct AppsPinStorage {
    private static let pinsKey = "deskmote.appsMenu.pins"
    let defaults: UserDefaults

    func load() -> [AppsMenuPin] {
        defaults.data(forKey: Self.pinsKey)
            .flatMap { try? JSONDecoder().decode([AppsMenuPin].self, from: $0) } ?? []
    }

    func save(_ entries: [AppsMenuPin]) -> Bool {
        guard let data = try? JSONEncoder().encode(entries) else { return false }
        defaults.set(data, forKey: Self.pinsKey)
        return true
    }

    func bookmark(for id: String) -> Data? {
        defaults.data(forKey: PinnedFileReference.key(for: id))
    }

    func setBookmark(_ data: Data?, for id: String) {
        let key = PinnedFileReference.key(for: id)
        if let data { defaults.set(data, forKey: key) }
        else { defaults.removeObject(forKey: key) }
    }
}
