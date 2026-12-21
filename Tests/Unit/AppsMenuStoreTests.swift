import AppKit
import XCTest
@testable import DeskMoteApps

@MainActor
final class AppsMenuStoreTests: XCTestCase {
    func testPinboardRejectsRelocationForSupersededBookmarkAtSamePath() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pinboard = AppsPinboard(defaults: defaults)
        let app = application("editor")
        pinboard.pin(app)
        let key = PinnedFileReference.key(for: app.id)
        let original = PinnedFileReference(id: app.id, url: app.url, bookmark: Data([1]))
        let move = PinnedFileReference.Move(source: original, destination: application("moved").url, bookmark: Data([2]))
        defaults.set(Data([3]), forKey: key)
        pinboard.applyRelocations([move])
        XCTAssertEqual(pinboard.pins.first?.urls?[app.id], app.url)
        XCTAssertEqual(defaults.data(forKey: key), Data([3]))
        defaults.set(original.bookmark, forKey: key)
        pinboard.applyRelocations([move])
        XCTAssertEqual(pinboard.pins.first?.urls?[app.id], move.destination)
        XCTAssertEqual(defaults.data(forKey: key), move.bookmark)
    }

    func testFolderRenameReportsOnlyCommittedChanges() throws {
        let store = makeAppsFixtureStore(applicationDirectories: [])
        let editor = application("editor")
        store.pinboard.pin(editor)
        let id = try XCTUnwrap(store.pinboard.pins.first?.id)
        XCTAssertEqual(store.pinboard.createFolder(from: id), id)
        let catalog = AppsCatalogPresentation()
        catalog.replace(with: .init(installed: [editor], all: [editor], allUnavailable: false))
        let commands = AppsMenuCommands(factory: TaskbarNativeMenuFactory.actionItem)
        let items = AppsPinnedItems(store: store, catalog: catalog, commands: commands)
        items.openFolder(id)

        XCTAssertTrue(items.renameFolder(to: "  Work  "))
        XCTAssertFalse(items.renameFolder(to: "  Work  "))
        XCTAssertFalse(items.renameFolder(to: " \n\t "))
        XCTAssertEqual(store.pinboard.pins.first?.name, "  Work  ")
    }

    func testNewHigherPriorityCopyCannotReplaceAnExistingPin() async throws {
        let root = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = ["User", "Local"].map { root.appendingPathComponent($0) }
        let original = roots[1].appendingPathComponent("Original.app", isDirectory: true)
        let extra = roots[0].appendingPathComponent("Extra.app", isDirectory: true)
        try createApplication(at: original, identifier: "test.copy")
        var now = ContinuousClock.now
        let suite = UUID().uuidString
        let storeDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { storeDefaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: storeDefaults, applicationDirectories: roots, catalogNow: { now })
        let first = await store.loadCatalog()
        store.pinboard.pin(try XCTUnwrap(first.all?.first))
        try createApplication(at: extra, identifier: "test.copy")
        now += .seconds(6)
        let refreshed = await store.loadCatalog()
        XCTAssertEqual(refreshed.installed.map(\.url), [extra.resolvingSymlinksInPath()])
        XCTAssertEqual(refreshed.applications(in: store.pinboard.pins[0]).map(\.url), [original.resolvingSymlinksInPath()])
        let cached = makeAppsFixtureStore(defaults: storeDefaults, applicationDirectories: roots)
        XCTAssertEqual(cached.catalogSnapshot?.applications(in: cached.pinboard.pins[0]).first?.url, original.resolvingSymlinksInPath())
    }

    func testConfirmedPinRelocationSurvivesReuseOfTheOldPath() async throws {
        let root = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = ["User", "Local"].map { root.appendingPathComponent($0) }
        let original = roots[0].appendingPathComponent("Old.app", isDirectory: true)
        let moved = roots[1].appendingPathComponent("Moved.app", isDirectory: true)
        try createApplication(at: original, identifier: "test.move")
        try FileManager.default.createDirectory(at: roots[1], withIntermediateDirectories: true)
        var now = ContinuousClock.now
        let store = makeAppsFixtureStore(applicationDirectories: roots, catalogNow: { now })
        let first = await store.loadCatalog()
        store.pinboard.pin(try XCTUnwrap(first.all?.first))
        try FileManager.default.moveItem(at: original, to: moved)
        now += .seconds(6)
        let second = await store.loadCatalog()
        XCTAssertEqual(second.applications(in: store.pinboard.pins[0]).first?.url, moved.resolvingSymlinksInPath())
        try createApplication(at: original, identifier: "test.move")
        now += .seconds(6)
        let third = await store.loadCatalog()
        XCTAssertEqual(third.applications(in: store.pinboard.pins[0]).first?.url, moved.resolvingSymlinksInPath())
    }

    func testCurrentCatalogMenuCanRemoveAnUnresolvedPin() async throws {
        let root = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = ["User", "Local"].map { root.appendingPathComponent($0) }
        let hidden = roots[0].appendingPathComponent("Hidden.app", isDirectory: true)
        let visible = roots[1].appendingPathComponent("Visible.app", isDirectory: true)
        for url in [hidden, visible] { try createApplication(at: url, identifier: "test.copy") }
        let store = makeAppsFixtureStore(applicationDirectories: roots, readIndex: { _ in
            [.init(url: visible, displayName: "Visible", hiddenBySystem: false)]
        })
        store.pinboard.pin(application("test.copy"))
        let snapshot = await store.loadCatalog()
        let selected = try XCTUnwrap(snapshot.all?.first)
        XCTAssertTrue(snapshot.applications(in: store.pinboard.pins[0]).isEmpty)
        let catalog = AppsCatalogPresentation()
        catalog.replace(with: snapshot)
        let commands = AppsMenuCommands(factory: TaskbarNativeMenuFactory.actionItem)
        let pins = AppsPinnedItems(store: store, catalog: catalog, commands: commands)
        let menu = pins.menus.appMenu(for: selected)
        let unpin = try XCTUnwrap(menu.item(withTitle: "Unpin"))
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(unpin.action), to: unpin.target, from: unpin))
        XCTAssertTrue(store.pinboard.pins.isEmpty)
    }

    func testPinPreservesTheSelectedCopyAcrossFoldersAndRestart() async throws {
        let root = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let roots = ["User", "Local"].map { root.appendingPathComponent($0) }
        let hidden = roots[0].appendingPathComponent("Hidden.app", isDirectory: true)
        let visible = roots[1].appendingPathComponent("Visible.app", isDirectory: true)
        for url in [hidden, visible] { try createApplication(at: url, identifier: "test.copy") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func makeStore() -> AppsMenuStore {
            makeAppsFixtureStore(defaults: defaults, applicationDirectories: roots, readIndex: { _ in
                [.init(url: hidden, displayName: "Hidden", hiddenBySystem: true),
                 .init(url: visible, displayName: "Visible", hiddenBySystem: false)]
            })
        }
        let store = makeStore()
        let catalog = await store.loadCatalog()
        let selected = try XCTUnwrap(catalog.all?.first)
        XCTAssertEqual(selected.url, visible.resolvingSymlinksInPath())
        store.pinboard.pin(application("notes"))
        store.pinboard.pin(selected)
        let folder = store.pinboard.pins[0].id
        store.pinboard.groupPin(store.pinboard.pins[1].id, into: folder)
        let restored = makeStore()
        let snapshot = await restored.loadCatalog()
        let group = try XCTUnwrap(restored.pinboard.pins.first)
        XCTAssertEqual(snapshot.applications(in: group).map(\.url), [visible.resolvingSymlinksInPath()])
        restored.pinboard.removeFromFolder(selected.id)
        let single = try XCTUnwrap(restored.pinboard.pins.last)
        XCTAssertEqual(snapshot.applications(in: single).map(\.url), [visible.resolvingSymlinksInPath()])
        _ = restored.pinboard.createFolder(from: folder)
        restored.pinboard.moveApp(selected.id, to: folder)
        XCTAssertEqual(snapshot.applications(in: restored.pinboard.pins[0]).map(\.url), [visible.resolvingSymlinksInPath()])
        restored.pinboard.unpin(selected.id)
        restored.pinboard.pin(try XCTUnwrap(snapshot.installed.first))
        XCTAssertEqual(snapshot.applications(in: try XCTUnwrap(restored.pinboard.pins.last)).first?.url, hidden.resolvingSymlinksInPath())
    }

    func testIconQueueKeepsFIFOAndCombinesDuplicateRequestsDuringRefill() async throws {
        @MainActor
        final class Gate {
            private var released = false
            private(set) var waiting: [CheckedContinuation<Void, Never>] = []

            func wait() async {
                if !released { await withCheckedContinuation { waiting.append($0) } }
            }

            func release() {
                released = true
                waiting.forEach { $0.resume() }
            }
        }
        let gate = Gate()
        defer { gate.release() }
        let held = ["A", "B", "C"].map { application($0).url }
        let queued = ["D", "E", "F", "G"].map { application($0).url }
        let image = NSImage(size: .init(width: 64, height: 64))
        var reads: [URL] = []
        var completions: [URL] = []
        let store = makeAppsFixtureStore(readIcon: { url in
            if held.contains(url) { await gate.wait() }
            else { reads.append(url) }
            return image
        })
        for url in held { store.icons.requestIcon(at: url) { _ in } }
        store.icons.requestIcon(at: queued[0]) { _ in
            completions.append(queued[0])
            store.icons.requestIcon(at: queued[3]) { _ in completions.append(queued[3]) }
        }
        for url in [queued[1], queued[2], queued[1]] {
            store.icons.requestIcon(at: url) { _ in completions.append(url) }
        }
        let deadline = ContinuousClock.now + .seconds(2)
        while (gate.waiting.count < held.count || completions.count < 5), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(gate.waiting.count, held.count)
        XCTAssertEqual(reads, queued)
        XCTAssertEqual(completions, [queued[0], queued[1], queued[1], queued[2], queued[3]])
    }

    func testAppOpenIntentSetsWorkspaceActivation() {
        XCTAssertFalse(AppsLauncher.openConfiguration(for: .background).activates)
        XCTAssertTrue(AppsLauncher.openConfiguration(for: .foreground).activates)
    }

    func testPinnedOrderFolderNameAndCatalogPreferencesSurviveRestart() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults)
        XCTAssertTrue(store.pinboard.pins.isEmpty)
        XCTAssertEqual(store.preferences.catalogMode, .list)
        XCTAssertFalse(store.preferences.expanded)

        store.pinboard.pin(application("notes"))
        store.pinboard.pin(application("terminal"))
        store.pinboard.pin(application("safari"))
        let safari = try XCTUnwrap(store.pinboard.pins.last)
        store.pinboard.movePin(safari.id, to: 0, among: store.pinboard.pins.map(\.id))
        let notes = store.pinboard.pins[1]
        let folder = try XCTUnwrap(store.pinboard.createFolder(from: notes.id))
        store.pinboard.moveApp("terminal", to: folder)
        store.pinboard.renameFolder(folder, to: "  Work tools  ")
        store.pinboard.renameFolder(folder, to: " \n\t ")
        store.pinboard.pin(application("notes"))
        store.preferences.expanded = true
        store.preferences.catalogMode = .grid

        let restored = makeAppsFixtureStore(defaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        XCTAssertEqual(restored.pinboard.pins.map(\.applicationIDs), [["safari"], ["notes", "terminal"]])
        XCTAssertEqual(restored.pinboard.pins.last?.id, folder)
        XCTAssertEqual(restored.pinboard.pins.last?.name, "  Work tools  ")
        XCTAssertEqual(restored.preferences.catalogMode, .grid)
        XCTAssertTrue(restored.preferences.expanded)
    }

    func testStaleReorderCannotOverwriteSavedPositionsAfterMovingAFolder() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults)
        for id in ["mail", "editor", "terminal", "notes"] { store.pinboard.pin(application(id)) }
        let folder = try XCTUnwrap(store.pinboard.createFolder(from: store.pinboard.pins[1].id))
        store.pinboard.moveApp("terminal", to: folder)
        let oldOrder = store.pinboard.pins.map(\.id)
        store.pinboard.movePin(folder, to: 0, among: oldOrder)
        store.pinboard.movePin(oldOrder[2], to: 0, among: oldOrder)

        let restarted = makeAppsFixtureStore(defaults: defaults)
        XCTAssertEqual(restarted.pinboard.pins.map(\.applicationIDs), [["editor", "terminal"], ["mail"], ["notes"]])
        XCTAssertEqual(restarted.pinboard.pins.first?.id, folder)
        XCTAssertEqual(restarted.pinboard.pins, store.pinboard.pins)
    }

    func testRemovingAppsFromFolderPreservesPinsAndDissolvesTheFolder() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults)
        for id in ["notes", "terminal", "safari", "mail"] { store.pinboard.pin(application(id)) }

        let folder = try XCTUnwrap(store.pinboard.createFolder(from: store.pinboard.pins[0].id))
        XCTAssertEqual(store.pinboard.pins[0].name, "")
        XCTAssertEqual(store.pinboard.pins[0].applicationIDs, ["notes"])
        store.pinboard.moveApp("terminal", to: folder)
        store.pinboard.moveApp("safari", to: folder)
        store.pinboard.moveApp("notes", to: folder)
        store.pinboard.removeFromFolder("terminal")
        XCTAssertEqual(store.pinboard.pins.map(\.applicationIDs), [["notes", "safari"], ["terminal"], ["mail"]])
        XCTAssertEqual(store.pinboard.pins[0].id, folder)
        XCTAssertEqual(store.pinboard.pins[0].name, "")

        store.pinboard.removeFromFolder("safari")
        XCTAssertEqual(store.pinboard.pins.map(\.applicationIDs), [["notes"], ["safari"], ["terminal"], ["mail"]])
        XCTAssertTrue(store.pinboard.pins.allSatisfy { $0.name == nil })
        XCTAssertEqual(store.pinboard.pins[0].id, folder)
    }

    func testUnpinAndMoveBetweenFoldersOnlyAffectTheRequestedApplications() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults)
        for id in ["notes", "terminal", "safari", "mail"] { store.pinboard.pin(application(id)) }
        let first = try XCTUnwrap(store.pinboard.createFolder(from: store.pinboard.pins[0].id))
        let second = try XCTUnwrap(store.pinboard.createFolder(from: store.pinboard.pins[2].id))
        store.pinboard.moveApp("terminal", to: first)
        store.pinboard.moveApp("mail", to: second)
        store.pinboard.moveApp("terminal", to: second)
        XCTAssertEqual(store.pinboard.pins.map(\.applicationIDs), [["notes"], ["safari", "mail", "terminal"]])
        XCTAssertNil(store.pinboard.pins[0].name)

        store.pinboard.unpin("mail")
        store.pinboard.movePin(second, to: .min, among: store.pinboard.pins.map(\.id))
        XCTAssertEqual(store.pinboard.pins.map(\.applicationIDs), [["safari", "terminal"], ["notes"]])
        store.pinboard.unpinEntry(second)
        XCTAssertEqual(store.pinboard.pins.map(\.applicationIDs), [["notes"]])
        XCTAssertNil(store.pinboard.createFolder(from: second))
    }

    func testInstalledCatalogReadsBundleMetadataAndDeduplicatesCanonicalApplications() async throws {
        let location = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: location) }
        let userApplications = location.appendingPathComponent("User")
        let localApplications = location.appendingPathComponent("Local")
        let preferred = userApplications.appendingPathComponent("Utilities/Preferred.app")
        let fallback = localApplications.appendingPathComponent("Fallback.app")
        try createApplication(at: preferred, identifier: "test.tools", name: "Development Tool",
                              category: "public.app-category.developer-tools")
        try createApplication(at: fallback)
        try createApplication(at: localApplications.appendingPathComponent("Copy.app"), identifier: "test.tools")
        try createApplication(at: preferred.appendingPathComponent("Contents/Helpers/Embedded.app"),
                              identifier: "test.helper")
        try FileManager.default.createSymbolicLink(at: localApplications.appendingPathComponent("Alias.app"),
                                                   withDestinationURL: preferred)

        let store = makeAppsFixtureStore(applicationDirectories: [userApplications, localApplications])
        let catalog = await store.loadCatalog().installed
        XCTAssertEqual(catalog.map(\.name), ["Development Tool", "Fallback"])
        XCTAssertEqual(catalog.map(\.id), ["test.tools", fallback.resolvingSymlinksInPath().path])
        XCTAssertEqual(catalog.map(\.url.path), [preferred, fallback].map { $0.resolvingSymlinksInPath().path })
        XCTAssertEqual(catalog.map(\.category), ["developer-tools", "other"])
    }

    func testConfiguredFinderAppearsExactlyOnce() async {
        let finder = AppsMenuApplication(id: "com.apple.finder", name: "Finder",
                                        url: URL(fileURLWithPath: "/Fixture/Finder.app"),
                                        category: "utilities")
        let catalog = await makeAppsFixtureStore(systemFileManager: finder).loadCatalog().installed
        XCTAssertEqual(catalog.filter { $0.id == finder.id }.map(\.url), [finder.url])
    }

    func testAllUsesIndexedApplicationsAndTheirDisplayNames() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let passwords = directory.appendingPathComponent("Passwords.app")
        let browser = directory.appendingPathComponent("Game/Utils/Browser.app")
        let errorReporter = directory.appendingPathComponent("Game/Utils/Error.app")
        let game = directory.appendingPathComponent("Game/Game.app")
        let embedded = game.appendingPathComponent("Contents/Applications/Helper.app")
        let hidden = directory.appendingPathComponent("Hidden.app")
        let launcher = directory.appendingPathComponent("Apps.app")
        let own = directory.appendingPathComponent("DeskMote.app")
        try createApplication(at: passwords, identifier: "test.passwords", package: "XPC!")
        try createApplication(at: browser, identifier: "test.browser",
                              background: true, agent: true)
        try createApplication(at: errorReporter, identifier: "test.error", background: true)
        try createApplication(at: game, identifier: "test.game", name: "Internal Game")
        try createApplication(at: embedded, identifier: "test.helper")
        try createApplication(at: hidden, identifier: "test.hidden")
        try createApplication(at: launcher, identifier: "com.apple.apps.launcher")
        try createApplication(at: own, identifier: ApplicationIdentity.properWMIdentifier)

        let entries = [passwords, browser, errorReporter, game, embedded, hidden, launcher, own].map {
            AppsMenuIndexedApplication(url: $0, displayName: $0 == game ? "Game Display Name.app" : $0.lastPathComponent,
                                       hiddenBySystem: $0 == hidden)
        }
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory], readIndex: { _ in entries })
        let catalog = await store.loadCatalog()
        let all = try XCTUnwrap(catalog.all)
        XCTAssertEqual(all.map(\.id), ["test.browser", "test.game", "test.passwords"])
        XCTAssertEqual(all.map(\.name), ["Browser", "Game Display Name", "Passwords"])
        XCTAssertFalse(catalog.allUnavailable)
        XCTAssertEqual(catalog.installed.first { $0.id == "test.game" }?.name, "Internal Game")
        XCTAssertTrue(catalog.installed.contains { $0.id == "test.hidden" })
    }

    func testAllReportsIndexFailureAndKeepsOnlyTheLastIndexedSnapshot() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let indexed = directory.appendingPathComponent("Indexed.app")
        try createApplication(at: indexed, identifier: "test.indexed")
        try createApplication(at: directory.appendingPathComponent("Folder Only.app"), identifier: "test.folder")

        let original = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory])
        _ = await original.loadCatalog()
        let failing = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory], readIndex: { _ in nil })
        XCTAssertNil(failing.catalogSnapshot?.all)
        let firstFailure = await failing.loadCatalog()
        XCTAssertNil(firstFailure.all)
        XCTAssertTrue(firstFailure.allUnavailable)
        XCTAssertEqual(Set(firstFailure.installed.map(\.id)), ["test.indexed", "test.folder"])

        let successful = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory], readIndex: { _ in
            [.init(url: indexed, displayName: "Indexed.app", hiddenBySystem: false)]
        })
        let successfulCatalog = await successful.loadCatalog()
        let recovered = try XCTUnwrap(successfulCatalog.all)
        XCTAssertEqual(recovered.map(\.id), ["test.indexed"])
        let restarted = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory], readIndex: { _ in nil })
        XCTAssertEqual(restarted.catalogSnapshot?.all, recovered)
        let laterFailure = await restarted.loadCatalog()
        XCTAssertEqual(laterFailure.all, recovered)
        XCTAssertTrue(laterFailure.allUnavailable)
    }

    func testCollidingDisplayNamesUseDistinctBundleNamesInBothSavedAndFreshCatalogs() async throws {
        struct LegacyCatalog: Encodable {
            let directories: [URL]
            let applications: [AppsMenuApplication]
        }

        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .resolvingSymlinksInPath()
        defer { try? FileManager.default.removeItem(at: directory) }
        let installed = [
            (id: "io.github.sashokey.deskmote", name: "DeskMote", file: "DeskMote"),
            (id: "com.apple.siri.launcher", name: "Siri", file: "Siri"),
            (id: "com.apple.campo", name: "Siri", file: "Siri AI"),
            (id: "test.localized", name: "Localized Name", file: "Internal Name"),
        ]
        let oldApplications = try installed.map { item in
            let url = directory.appendingPathComponent(item.file + ".app")
            try createApplication(at: url, identifier: item.id, name: item.name)
            return AppsMenuApplication(id: item.id, name: item.name, url: url, category: "other")
        }
        let oldCache = LegacyCatalog(directories: [directory], applications: oldApplications)
        defaults.set(try JSONEncoder().encode(oldCache), forKey: "deskmote.appsMenu.catalog.v1")

        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory])
        let expected = [
            "io.github.sashokey.deskmote": "DeskMote",
            "com.apple.siri.launcher": "Siri",
            "com.apple.campo": "Siri AI",
            "test.localized": "Localized Name",
        ]
        let cached = try XCTUnwrap(store.catalogSnapshot?.installed)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: cached.map { ($0.id, $0.name) }), expected)

        let refreshed = await store.loadCatalog().installed
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0.name) }), expected)
        XCTAssertEqual(Set(refreshed.map(\.url.path)), Set(oldApplications.map(\.url.path)))
    }

    func testNewStoreHasSavedCatalogBeforeRefreshingInstalledApps() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = directory.appendingPathComponent("First.app")
        try createApplication(at: first, identifier: "test.first")
        let original = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory])
        let firstScan = await original.loadCatalog().installed
        XCTAssertEqual(firstScan.map(\.id), ["test.first"])

        try FileManager.default.removeItem(at: first)
        try createApplication(at: directory.appendingPathComponent("Second.app"), identifier: "test.second")
        let restarted = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory])
        XCTAssertEqual(restarted.catalogSnapshot?.installed, firstScan)
        let refreshed = await restarted.loadCatalog().installed
        XCTAssertEqual(refreshed.map(\.id), ["test.second"])
        XCTAssertEqual(makeAppsFixtureStore(defaults: defaults, applicationDirectories: [directory]).catalogSnapshot?.installed, refreshed)
    }

    func testRunningCatalogIncludesWindowlessRegularAppsOnceAndExcludesTerminatedAndAccessoryApps() async {
        let path = URL(fileURLWithPath: "/Applications/Windowless.app")
        let otherSpace = URL(fileURLWithPath: "/Applications/OtherSpace.app")
        let applications: [AppsRunningApplications.RunningApplicationState] = [
            .init(pid: 1, bundleIdentifier: "closed", url: nil, policy: .regular, isTerminated: true, isActive: false),
            .init(pid: 2, bundleIdentifier: "menu", url: nil, policy: .accessory, isTerminated: false, isActive: false),
            .init(pid: 3, bundleIdentifier: "daemon", url: nil, policy: .prohibited, isTerminated: false, isActive: false),
            .init(pid: 4, bundleIdentifier: "other-space", url: otherSpace, policy: .regular, isTerminated: false, isActive: false),
            .init(pid: 5, bundleIdentifier: nil, url: path, policy: .regular, isTerminated: false, isActive: false),
            .init(pid: 6, bundleIdentifier: "other-space", url: otherSpace, policy: .regular, isTerminated: false, isActive: true),
            .init(pid: 7, bundleIdentifier: nil, url: path, policy: .regular, isTerminated: false, isActive: false),
            .init(pid: 8, bundleIdentifier: nil, url: nil, policy: .regular, isTerminated: false, isActive: false),
            .init(pid: -1, bundleIdentifier: nil, url: nil, policy: .regular, isTerminated: false, isActive: false)
        ]
        let running = AppsRunningApplications.runningApplications(in: applications, state: { $0 })
        XCTAssertEqual(running.map(\.pid), [6, 5, 8])
    }

    private func application(_ id: String) -> AppsMenuApplication {
        AppsMenuApplication(id: id, name: id, url: URL(fileURLWithPath: "/Applications/\(id).app"),
                            category: "other")
    }

    private func createApplication(at url: URL, identifier: String? = nil, name: String? = nil,
                                   category: String? = nil, package: String = "APPL",
                                   background: Bool? = nil, agent: Bool? = nil) throws {
        let contents = url.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let metadata: NSMutableDictionary = ["CFBundlePackageType": package]
        metadata["CFBundleIdentifier"] = identifier
        metadata["CFBundleDisplayName"] = name
        metadata["LSApplicationCategoryType"] = category
        metadata["LSBackgroundOnly"] = background
        metadata["LSUIElement"] = agent
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
    }
}


extension XCTestCase {
    @MainActor
    func makeAppsFixtureStore(
        defaults: UserDefaults? = nil,
        applicationDirectories: [URL] = [],
        runningApplicationSnapshot: @escaping () -> [NSRunningApplication] = { [] },
        readDockBadges: (@MainActor () async -> [String: String])? = nil,
        readIcon: (@MainActor (URL) async -> NSImage)? = nil,
        readIndex: AppsMenuStore.ReadIndex? = nil,
        systemFileManager: AppsMenuApplication? = nil,
        catalogNow: @escaping () -> ContinuousClock.Instant = { .now },
        openApplication: (@MainActor (URL, AppsLauncher.OpenIntent) -> Void)? = nil
    ) -> AppsMenuStore {
        let fixtureDefaults: UserDefaults
        if let defaults {
            fixtureDefaults = defaults
        } else {
            let suite = "DeskMote.Tests.Apps.\(UUID())"
            fixtureDefaults = makeFixtureDefaults(suiteName: suite)
            addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        }
        return AppsMenuStore(isDeskMote: ApplicationIdentity.isDeskMote, defaults: fixtureDefaults, applicationDirectories: applicationDirectories,
                             runningApplicationSnapshot: runningApplicationSnapshot, readDockBadges: readDockBadges,
                             readIcon: readIcon ?? { _ in
                                 NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
                                     NSColor.systemGreen.setFill()
                                     rect.fill()
                                     return true
                                 }
                             },
                             readIndex: readIndex, systemFileManager: systemFileManager,
                             catalogNow: catalogNow, openApplication: openApplication ?? { _, _ in })
    }
}

extension AppsMenuStoreTests {
    private func makeCatalogDirectory() throws -> URL {
        let directory = TestFileSystem.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

extension AppsMenuStoreTests {
    func testDisappearanceCannotRedirectAPinToAnExistingCopy() async throws {
        let root = try makeCatalogDirectory()
        let original = root.appendingPathComponent("A.app", isDirectory: true)
        let second = root.appendingPathComponent("B.app", isDirectory: true)
        try createApplication(at: original, identifier: "test.alt")
        try createApplication(at: second, identifier: "test.alt")
        var now = ContinuousClock.now
        let store = makeAppsFixtureStore(applicationDirectories: [root], catalogNow: { now })
        let initial = await store.loadCatalog()
        let selected = try XCTUnwrap(initial.all?.first)
        store.pinboard.pin(selected)
        XCTAssertEqual(initial.additionalCopies.count, 1)
        let absent = root.appendingPathComponent("offline")
        try FileManager.default.moveItem(at: selected.url, to: absent)
        now += .seconds(6)
        let changed = await store.loadCatalog()
        let during = changed.applications(in: store.pinboard.pins[0]).first?.url
        try FileManager.default.moveItem(at: absent, to: selected.url)
        now += .seconds(6)
        let restored = await store.loadCatalog()
        let final = restored.applications(in: store.pinboard.pins[0]).first?.url
        XCTAssertNil(during)
        XCTAssertEqual(final, selected.url)
    }

    func testConfirmedMoveWithAnotherCopySurvivesFolderEditsAndRestarts() async throws {
        let root = try makeCatalogDirectory()
        let roots = ["Primary", "Alternative"].map { root.appendingPathComponent($0) }
        let a = roots[0].appendingPathComponent("Initial.app", isDirectory: true)
        let b = roots[1].appendingPathComponent("Alternative.app", isDirectory: true)
        let moved = roots[0].appendingPathComponent("New.app", isDirectory: true)
        for url in [a, b] { try createApplication(at: url, identifier: "test.relocation") }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: roots)
        let initial = await store.loadCatalog()
        let selected = try XCTUnwrap(initial.installed.first)
        XCTAssertEqual(selected.url, a.resolvingSymlinksInPath())
        store.pinboard.pin(application("folder-anchor"))
        store.pinboard.pin(selected)
        let folder = store.pinboard.pins[0].id
        store.pinboard.groupPin(store.pinboard.pins[1].id, into: folder)
        try FileManager.default.moveItem(at: a, to: moved)
        let refreshed = makeAppsFixtureStore(defaults: defaults, applicationDirectories: roots)
        let snapshot = await refreshed.loadCatalog()
        XCTAssertEqual(snapshot.applications(in: refreshed.pinboard.pins[0]).first?.url, moved.resolvingSymlinksInPath())
        XCTAssertEqual(refreshed.pinboard.pins[0].id, folder)
        refreshed.pinboard.removeFromFolder(selected.id)
        try createApplication(at: a, identifier: selected.id)
        let restarted = makeAppsFixtureStore(defaults: defaults, applicationDirectories: roots)
        let final = await restarted.loadCatalog()
        XCTAssertEqual(final.applications(in: try XCTUnwrap(restarted.pinboard.pins.last)).first?.url, moved.resolvingSymlinksInPath())
    }

    func testLegacyURLCannotAdoptAnUnverifiedReplacement() async throws {
        let root = try makeCatalogDirectory()
        let a = root.appendingPathComponent("Missing.app", isDirectory: true)
        let b = root.appendingPathComponent("Another.app", isDirectory: true)
        try createApplication(at: b, identifier: "test.legacy")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let pin = AppsMenuPin(id: UUID(), name: nil, applicationIDs: ["test.legacy"], urls: ["test.legacy": a])
        defaults.set(try JSONEncoder().encode([pin]), forKey: "deskmote.appsMenu.pins")
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [root])
        let snapshot = await store.loadCatalog()
        XCTAssertEqual(store.pinboard.pins.first?.urls?["test.legacy"], a)
        XCTAssertTrue(snapshot.applications(in: store.pinboard.pins[0]).isEmpty)
    }
}

extension AppsMenuStoreTests {
    func testFolderEditsKeepFileReferencesSeparateFromThePinOrder() async throws {
        let root = try makeCatalogDirectory()
        for name in ["Editor", "Notes"] {
            try createApplication(at: root.appendingPathComponent(name + ".app"), identifier: "test." + name)
        }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [root])
        let catalog = await store.loadCatalog()
        catalog.installed.forEach { store.pinboard.pin($0) }
        let editor = try XCTUnwrap(catalog.installed.first)
        let referenceKey = "deskmote.appsMenu.bookmark." + editor.id
        let bookmark = try XCTUnwrap(defaults.data(forKey: referenceKey))
        var stale = false
        let resolved = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                               relativeTo: nil, bookmarkDataIsStale: &stale)
        let resolvedID = try resolved.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let expectedID = try editor.url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        XCTAssertTrue(try XCTUnwrap(resolvedID).isEqual(XCTUnwrap(expectedID)))
        let folder = store.pinboard.pins[1].id
        store.pinboard.groupPin(store.pinboard.pins[0].id, into: folder)
        store.pinboard.renameFolder(folder, to: "Work")
        XCTAssertEqual(defaults.data(forKey: referenceKey), bookmark)
        let order = try XCTUnwrap(defaults.data(forKey: "deskmote.appsMenu.pins"))
        XCTAssertNil(order.range(of: bookmark.base64EncodedData()))
        store.pinboard.unpinEntry(folder)
        XCTAssertNil(defaults.data(forKey: referenceKey))
    }
}

extension AppsMenuStoreTests {
    func testFailedIndexRetainsAlternateCopyAcrossRestart() async throws {
        let root = try makeCatalogDirectory()
        let first = root.appendingPathComponent("Z.app", isDirectory: true)
        let preferred = root.appendingPathComponent("A.app", isDirectory: true)
        try createApplication(at: first, identifier: "test.copy")
        try createApplication(at: preferred, identifier: "test.copy")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [.init(url: first, displayName: "Z", hiddenBySystem: false)]
        })
        let initial = await original.loadCatalog()
        original.pinboard.pin(try XCTUnwrap(initial.all?.first))
        let both = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [preferred, first].map { .init(url: $0, displayName: $0.lastPathComponent, hiddenBySystem: false) }
        })
        let healthy = await both.loadCatalog()
        let failing = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in nil })
        let cached = try XCTUnwrap(failing.catalogSnapshot)
        let failed = await failing.loadCatalog()
        let pin = try XCTUnwrap(failing.pinboard.pins.first)
        let paths = [healthy, cached, failed].map { $0.applications(in: pin).map { $0.url.lastPathComponent } }
        XCTAssertEqual(paths, [["Z.app"], ["Z.app"], ["Z.app"]])
        let after = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in nil })
        XCTAssertEqual(after.catalogSnapshot?.applications(in: pin).first?.url, first.resolvingSymlinksInPath())
    }

    func testCachedLaunchRequiresTheOriginalBundleIdentifier() async throws {
        let root = try makeCatalogDirectory()
        let a = root.appendingPathComponent("Pinned.app", isDirectory: true)
        try createApplication(at: a, identifier: "test.good")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [.init(url: a, displayName: "Pinned", hiddenBySystem: false)]
        })
        let initial = await store.loadCatalog()
        let app = try XCTUnwrap(initial.all?.first)
        store.pinboard.pin(app)
        var opened: [URL] = []
        let failing = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in nil },
            openApplication: { url, _ in opened.append(url) })
        let failed = await failing.loadCatalog()
        XCTAssertTrue(failed.allUnavailable)
        failing.launcher.launch(app, intent: .foreground)
        XCTAssertEqual(opened, [app.url])
        try FileManager.default.moveItem(at: a, to: root.appendingPathComponent("Offline"))
        failing.launcher.launch(app, intent: .foreground)
        try createApplication(at: a, identifier: "test.replacement")
        failing.launcher.launch(app, intent: .foreground)
        XCTAssertEqual(opened, [app.url])
    }
}

extension AppsMenuStoreTests {
    func testDirectoryAndIndexShareOnePinnedCopyWithItsOriginalMetadata() async throws {
        let root = try makeCatalogDirectory()
        let roots = ["New","Old"].map { root.appendingPathComponent($0) }
        let a = roots[1].appendingPathComponent("A.app", isDirectory: true)
        let b = roots[0].appendingPathComponent("B.app", isDirectory: true)
        try createApplication(at: a, identifier: "test.dupe", name: "Original", category: "public.app-category.utilities")
        var now = ContinuousClock.now
        let store = makeAppsFixtureStore(applicationDirectories: roots, readIndex: { _ in
            [a, b].map { .init(url: $0, displayName: $0.lastPathComponent, hiddenBySystem: false) }
        }, catalogNow: { now })
        let initial = await store.loadCatalog()
        store.pinboard.pin(try XCTUnwrap(initial.installed.first))
        try createApplication(at: b, identifier: "test.dupe", name: "Newer")
        now += .seconds(6)
        let refreshed = await store.loadCatalog()
        let chosen = try XCTUnwrap(refreshed.applications(in: store.pinboard.pins[0]).first)
        XCTAssertEqual(chosen.name, "Original")
        XCTAssertEqual(chosen.category, "utilities")
        XCTAssertEqual(chosen.url, a.resolvingSymlinksInPath())
        XCTAssertEqual(refreshed.additionalCopies.filter { $0.url == chosen.url }.count, 1)
    }

    func testPinnedIndexAlternateKeepsItsDisplayName() async throws {
        let root = try makeCatalogDirectory()
        let first = root.appendingPathComponent("Z.app", isDirectory: true)
        let preferred = root.appendingPathComponent("A.app", isDirectory: true)
        try createApplication(at: first, identifier: "test.alternate", name: "Original Internal")
        try createApplication(at: preferred, identifier: "test.alternate", name: "Alternate Internal")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [.init(url: first, displayName: "Original Visible", hiddenBySystem: false)]
        })
        let original = await initial.loadCatalog()
        initial.pinboard.pin(try XCTUnwrap(original.all?.first))
        let updated = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [.init(url: preferred, displayName: "Alternate Visible", hiddenBySystem: false),
             .init(url: first, displayName: "Original Visible", hiddenBySystem: false)]
        })
        let catalog = await updated.loadCatalog()
        let pin = try XCTUnwrap(updated.pinboard.pins.first)
        let current = try XCTUnwrap(catalog.applications(in: pin).first)
        XCTAssertEqual(current.url, first.resolvingSymlinksInPath())
        XCTAssertEqual(current.name, "Original Visible")
        let cached = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in nil })
        XCTAssertEqual(cached.catalogSnapshot?.applications(in: pin).first?.name, "Original Visible")
    }
}

extension AppsMenuStoreTests {
    func testFailedIndexAllowsFinderAndEligibleIndexedPackages() async throws {
        let root = try makeCatalogDirectory()
        let finder = root.appendingPathComponent("Finder.app", isDirectory: true)
        let indexed = root.appendingPathComponent("Indexed.app", isDirectory: true)
        try createApplication(at: finder, identifier: "test.finder", package: "FNDR")
        try createApplication(at: indexed, identifier: "test.indexed", package: "XPC!")
        let manager = AppsMenuApplication(id: "test.finder", name: "Finder", url: finder.resolvingSymlinksInPath(), category: "utilities")
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in
            [.init(url: indexed, displayName: "Indexed", hiddenBySystem: false)]
        }, systemFileManager: manager)
        let initial = await first.loadCatalog()
        let selected = try XCTUnwrap(initial.all?.first)
        var opened: [URL] = []
        let failing = makeAppsFixtureStore(defaults: defaults, applicationDirectories: [], readIndex: { _ in nil },
            systemFileManager: manager, openApplication: { url, _ in opened.append(url) })
        let failed = await failing.loadCatalog()
        XCTAssertTrue(failed.allUnavailable)
        var dismissals = 0
        let view = AppsMenuView(observeWorkspace: false, makeMenuItem: TaskbarNativeMenuFactory.actionItem,
            frame: CGRect(x: 0, y: 0, width: 642, height: 676), store: failing) { dismissals += 1 }
        func findManager(_ view: NSView) -> NSButton? {
            if let button = view as? NSButton, button.title == manager.name { return button }
            return view.subviews.lazy.compactMap(findManager).first
        }
        let button = try XCTUnwrap(findManager(view))
        XCTAssertTrue(NSApplication.shared.sendAction(try XCTUnwrap(button.action), to: button.target, from: button))
        failing.launcher.launch(selected, intent: .foreground)
        XCTAssertEqual(opened, [manager.url, selected.url])
        XCTAssertEqual(dismissals, 1)
    }

    func testWarmCatalogRejectsSamePathReplacementBeforeDismissal() async throws {
        let root = try makeCatalogDirectory()
        let url = root.appendingPathComponent("Warm.app", isDirectory: true)
        try createApplication(at: url, identifier: "test.warm")
        var opened: [URL] = []
        var dismissals = 0
        var now = ContinuousClock.now
        var pending: CheckedContinuation<[AppsMenuIndexedApplication]?, Never>?
        var readCount = 0
        let store = makeAppsFixtureStore(applicationDirectories: [], readIndex: { _ in
            readCount += 1
            if readCount == 1 { return [.init(url: url, displayName: "Warm", hiddenBySystem: false)] }
            return await withCheckedContinuation { pending = $0 }
        }, catalogNow: { now }, openApplication: { url, _ in opened.append(url) })
        let catalog = await store.loadCatalog()
        let app = try XCTUnwrap(catalog.all?.first)
        store.pinboard.pin(app)
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("Offline"))
        try createApplication(at: url, identifier: "test.substitute")
        store.launcher.launch(app, intent: .foreground) { dismissals += 1 }
        now += .seconds(6)
        let refresh = Task { await store.loadCatalog() }
        let deadline = ContinuousClock.now + .seconds(2)
        while pending == nil, ContinuousClock.now < deadline { await Task.yield() }
        guard let pending else { return XCTFail("No pending catalog refresh") }
        store.launcher.launch(app, intent: .foreground) { dismissals += 1 }
        pending.resume(returning: nil)
        _ = await refresh.value
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(dismissals, 0)
    }
}

extension AppsMenuStoreTests {
    func testChangingOnlyTheIndexedCopySetSurvivesRestart() async throws {
        for retained in [true, false] {
            let root = try makeCatalogDirectory()
            let directories = ["Primary", "Links"].map { root.appendingPathComponent($0) }
            let primary = directories[0].appendingPathComponent("A.app", isDirectory: true)
            let other = root.appendingPathComponent("Z.app", isDirectory: true)
            let link = directories[1].appendingPathComponent("Link.app", isDirectory: true)
            for url in [primary, other] { try createApplication(at: url, identifier: "test.provenance", name: "Directory") }
            try FileManager.default.createDirectory(at: directories[1], withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            var responses = [!retained, retained].makeIterator()
            var now = ContinuousClock.now
            let store = makeAppsFixtureStore(defaults: defaults, applicationDirectories: directories, readIndex: { _ in
                var entries = [AppsMenuIndexedApplication(url: primary, displayName: "Primary", hiddenBySystem: false)]
                if responses.next() == true { entries.append(.init(url: other, displayName: "Indexed Z", hiddenBySystem: false)) }
                return entries
            }, catalogNow: { now })
            store.pinboard.pin(.init(id: "test.provenance", name: "Directory", url: other.resolvingSymlinksInPath(), category: "other"))
            let before = await store.loadCatalog()
            now += .seconds(6)
            let after = await store.loadCatalog()
            XCTAssertEqual(before.installed, after.installed)
            XCTAssertEqual(before.all, after.all)
            try FileManager.default.removeItem(at: link)
            let reopened = makeAppsFixtureStore(defaults: defaults, applicationDirectories: directories, readIndex: { _ in nil })
            let cached = await reopened.loadCatalog()
            let pin = try XCTUnwrap(reopened.pinboard.pins.first)
            XCTAssertEqual(cached.applications(in: pin).map(\.name), retained ? ["Indexed Z"] : [])
        }
    }

    func testPreferredPinDoesNotMaterializeMetadataForUnselectedAlternates() async throws {
        let root = try makeCatalogDirectory()
        let roots = ["Primary", "Other", "Third"].map { root.appendingPathComponent($0) }
        for directory in roots {
            try createApplication(at: directory.appendingPathComponent("Tools.app"), identifier: "test.tools", name: "Tools")
        }
        var now = ContinuousClock.now
        let store = makeAppsFixtureStore(applicationDirectories: roots, catalogNow: { now })
        let catalog = await store.loadCatalog()
        store.pinboard.pin(try XCTUnwrap(catalog.installed.first))
        now += .seconds(6)
        let refreshed = await store.loadCatalog()
        XCTAssertEqual(refreshed.additionalCopies.count, 2)
        XCTAssertTrue(refreshed.additionalCopies.allSatisfy { $0.name == nil && $0.category == nil })
        XCTAssertEqual(refreshed.applications(in: store.pinboard.pins[0]).first?.name, "Tools")
    }
}
