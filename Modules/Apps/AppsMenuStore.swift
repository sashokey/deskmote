import AppKit

struct AppsMenuApplication: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let url: URL
    let category: String
}

struct AppsMenuCopy: Codable, Equatable, Sendable {
    let id: String
    let url: URL
    var name: String?
    var category: String?

    var application: AppsMenuApplication {
        .init(id: id, name: name ?? url.deletingPathExtension().lastPathComponent,
              url: url, category: category ?? "other")
    }
}

struct AppsMenuCatalog: Equatable, Sendable {
    let installed: [AppsMenuApplication]
    let all: [AppsMenuApplication]?
    let allUnavailable: Bool
    let additionalCopies: [AppsMenuCopy]
    private let alternateByURL: [URL: AppsMenuCopy]
    private let copiesByID: [String: [URL: AppsMenuApplication]]
    private let preferredByID: [String: AppsMenuApplication]

    init(installed: [AppsMenuApplication], all: [AppsMenuApplication]?, allUnavailable: Bool,
         additionalCopies: [AppsMenuCopy] = []) {
        self.installed = installed
        self.all = all
        self.allUnavailable = allUnavailable
        self.additionalCopies = additionalCopies
        alternateByURL = Dictionary(additionalCopies.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        let preferred = installed + (all ?? [])
        preferredByID = Dictionary(preferred.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var copies: [String: [URL: AppsMenuApplication]] = [:]
        for app in preferred.reversed() {
            copies[app.id, default: [:]][app.url] = app
        }
        copiesByID = copies
    }

    func applications(in pin: AppsMenuPin) -> [AppsMenuApplication] {
        pin.applicationIDs.compactMap { application($0, in: pin) }
    }

    func application(_ id: String, in pin: AppsMenuPin) -> AppsMenuApplication? {
        guard let url = pin.urls?[id] else { return preferredByID[id] }
        return application(id, at: url)
    }

    private func application(_ id: String, at url: URL) -> AppsMenuApplication? {
        if let app = copiesByID[id]?[url] { return app }
        guard let alternate = alternateByURL[url], alternate.id == id else { return nil }
        return alternate.application
    }

    @concurrent
    nonisolated func relocatedPins(_ references: [PinnedFileReference]) async -> [PinnedFileReference.Move] {
        guard !allUnavailable else { return [] }
        return references.compactMap { reference in
            guard let destination = reference.destination(),
                  let match = application(reference.id, at: destination),
                  let data = try? match.url.bookmarkData() else { return nil }
            return PinnedFileReference.Move(source: reference, destination: match.url, bookmark: data)
        }
    }
}

struct PinnedFileReference: Sendable {
    let id: String
    let url: URL
    let bookmark: Data

    struct Move: Sendable {
        let source: PinnedFileReference
        let destination: URL
        let bookmark: Data
    }

    static func key(for id: String) -> String { "deskmote.appsMenu.bookmark." + id }

    func destination() -> URL? {
        var info = stat()
        guard unsafe lstat(url.path, &info) == -1, errno == ENOENT else { return nil }
        var stale = false
        guard let resolved = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
              resolved.isFileURL, Bundle(url: resolved)?.bundleIdentifier == id else { return nil }
        return resolved.standardizedFileURL.resolvingSymlinksInPath()
    }
}

struct AppsMenuIndexedApplication: Sendable {
    let url: URL
    let displayName: String?
    let hiddenBySystem: Bool
}

struct AppsMenuPin: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String?
    var applicationIDs: [String]
    var urls: [String: URL]?

    mutating func append(_ id: String, url: URL?) {
        applicationIDs.append(id)
        if let url {
            if urls == nil { urls = [:] }
            urls?[id] = url
        }
    }
}

enum AppsMenuCatalogMode: String, CaseIterable, Codable {
    case category
    case grid
    case list
}

@MainActor
final class AppsMenuStore {
    typealias ReadIndex = @MainActor ([URL]) async -> [AppsMenuIndexedApplication]?

    private let isDeskMote: @Sendable (String?) -> Bool
    private let applicationDirectories: [URL]?
    private let readIndex: ReadIndex?
    private let suppliedSystemFileManager: AppsMenuApplication?
    private let catalogNow: () -> ContinuousClock.Instant
    private var catalogRead: Task<AppsMenuCatalog, Never>?
    private var lastCatalogRefresh: ContinuousClock.Instant?
    private let cache: AppsCatalogCache
    let preferences: AppsMenuPreferences
    let pinboard: AppsPinboard
    let launcher: AppsLauncher
    let running: AppsRunningApplications
    let readDockBadges: (@MainActor () async -> [String: String])?
    let icons: AppsIconQueue

    var catalogSnapshot: AppsMenuCatalog? { cache.catalogSnapshot }

    init(isDeskMote: @escaping @Sendable (String?) -> Bool = { _ in false },
         defaults: UserDefaults = .standard, applicationDirectories: [URL]? = nil,
         runningApplicationSnapshot: @escaping () -> [NSRunningApplication] = { NSWorkspace.shared.runningApplications },
         readDockBadges: (@MainActor () async -> [String: String])? = nil,
         readIcon: (@MainActor (URL) async -> NSImage)? = nil,
         readIndex: ReadIndex? = nil,
         systemFileManager: AppsMenuApplication? = nil,
         catalogNow: @escaping () -> ContinuousClock.Instant = { .now },
         openApplication: (@MainActor (URL, AppsLauncher.OpenIntent) -> Void)? = nil) {
        let catalogIndex: ReadIndex?
        if let readIndex {
            catalogIndex = readIndex
        } else if applicationDirectories == nil {
            catalogIndex = AppsMenuSpotlightQuery().read
        } else {
            catalogIndex = nil
        }
        self.isDeskMote = isDeskMote
        self.applicationDirectories = applicationDirectories
        self.readIndex = catalogIndex
        suppliedSystemFileManager = systemFileManager
        self.catalogNow = catalogNow
        icons = AppsIconQueue(readIcon: readIcon)
        running = AppsRunningApplications(snapshot: runningApplicationSnapshot)
        self.readDockBadges = readDockBadges
        cache = AppsCatalogCache(defaults: defaults, applicationDirectories: applicationDirectories,
                                 usesIndex: catalogIndex != nil)
        pinboard = AppsPinboard(defaults: defaults)
        preferences = AppsMenuPreferences(defaults: defaults)
        launcher = AppsLauncher(cache: cache, pinboard: pinboard, fileManager: {
            systemFileManager ?? (applicationDirectories == nil ? AppsCatalogDiscovery.builtInFileManager : nil)
        }, openApplication: openApplication)
    }

    func matchesPinnedTarget(_ app: AppsMenuApplication) -> Bool {
        pinboard.matchesPinnedTarget(app, in: catalogSnapshot)
    }

    #if DESKMOTE_TEST
    func installedApplications() -> [AppsMenuApplication] {
        AppsCatalogDiscovery.installedApplications(in: applicationDirectories, fileManagerApplication: systemFileManager).listed
    }
    #endif

    var systemFileManager: AppsMenuApplication? {
        suppliedSystemFileManager ?? (applicationDirectories == nil ? AppsCatalogDiscovery.builtInFileManager : nil)
    }

    func loadCatalog() async -> AppsMenuCatalog {
        if let catalogSnapshot, let lastCatalogRefresh, lastCatalogRefresh.duration(to: catalogNow()) < .seconds(5) {
            return catalogSnapshot
        }
        return await (catalogRead ?? beginCatalogRead()).value
    }

    func preloadCatalog() {
        if lastCatalogRefresh == nil, catalogRead == nil { _ = beginCatalogRead() }
    }

    private func beginCatalogRead() -> Task<AppsMenuCatalog, Never> {
        let directories = applicationDirectories
        let readIndex = readIndex
        let suppliedSystemFileManager = suppliedSystemFileManager
        let read = Task { [weak self, isDeskMote] in
            async let installed = AppsCatalogDiscovery.discoverInstalledApplications(in: directories, fileManager: suppliedSystemFileManager)
            let indexedApps: AppsCatalogDiscovery.Discovery?
            if let readIndex {
                let roots = directories ?? AppsCatalogDiscovery.defaultApplicationDirectories()
                let indexed = await readIndex(roots)
                indexedApps = await AppsCatalogDiscovery.discoverIndexedApplications(indexed, in: roots, isDeskMote: isDeskMote)
            } else {
                indexedApps = nil
            }
            let scan = await installed
            let all = readIndex == nil ? scan.listed : indexedApps?.listed
            let alternatives = indexedApps?.duplicates ?? self?.cache.lastIndexDuplicates ?? []
            let visible = all ?? self?.catalogSnapshot?.all
            let candidates = scan.duplicates + alternatives
            let preferred = scan.listed + (visible ?? [])
            func makeSnapshot(for pins: [AppsMenuPin]) async -> AppsMenuCatalog {
                let copies = candidates.isEmpty ? [] : await AppsCatalogDiscovery.resolveCopies(candidates, preferred: preferred, pins: pins)
                return AppsMenuCatalog(installed: scan.listed, all: visible, allUnavailable: all == nil, additionalCopies: copies)
            }
            var snapshot = await makeSnapshot(for: self?.pinboard.pins ?? [])
            let references = self?.pinboard.missingReferences(in: snapshot) ?? []
            if !references.isEmpty {
                let moves = await snapshot.relocatedPins(references)
                if !moves.isEmpty {
                    self?.pinboard.applyRelocations(moves)
                    snapshot = await makeSnapshot(for: self?.pinboard.pins ?? [])
                }
            }
            self?.updateCatalogSnapshot(snapshot, indexedCopies: alternatives)
            return snapshot
        }
        catalogRead = read
        return read
    }

    private func updateCatalogSnapshot(_ snapshot: AppsMenuCatalog, indexedCopies: [AppsMenuCopy]) {
        catalogRead = nil
        lastCatalogRefresh = catalogNow()
        cache.publish(snapshot, indexedCopies: indexedCopies)
    }
}

@MainActor
private final class AppsMenuSpotlightQuery {
    private struct Entry: Sendable {
        let url: URL
        let displayName: String?
    }

    private var query: NSMetadataQuery?
    private var observer: (any NSObjectProtocol)?
    private var timeout: Task<Void, Never>?
    private var visibilityRead: Task<Void, Never>?
    private var completion: CheckedContinuation<[AppsMenuIndexedApplication]?, Never>?

    func read(in roots: [URL]) async -> [AppsMenuIndexedApplication]? {
        guard completion == nil, visibilityRead == nil else { return nil }
        let scopes = roots.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !scopes.isEmpty else { return nil }

        return await withCheckedContinuation { continuation in
            completion = continuation
            let query = NSMetadataQuery()
            query.predicate = NSPredicate(format: "%K == %@", NSMetadataItemContentTypeKey, "com.apple.application-bundle")
            query.searchScopes = scopes
            self.query = query
            let queryID = ObjectIdentifier(query)
            observer = NotificationCenter.default.addObserver(
                forName: .NSMetadataQueryDidFinishGathering, object: query, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.finishGathering(queryID: queryID) }
            }
            timeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { self?.finish(nil) }
            }
            if !query.start() { finish(nil) }
        }
    }

    private func finishGathering(queryID: ObjectIdentifier) {
        guard let query, ObjectIdentifier(query) == queryID else { return }
        query.disableUpdates()
        guard let results = query.results as? [NSMetadataItem] else {
            stopQuery()
            finish(nil)
            return
        }
        let entries: [Entry] = results.compactMap { item in
            guard let path = item.value(forAttribute: NSMetadataItemPathKey) as? String,
                  path.hasPrefix("/") else { return nil }
            return Entry(url: URL(fileURLWithPath: path),
                         displayName: item.value(forAttribute: NSMetadataItemDisplayNameKey) as? String)
        }
        stopQuery()
        guard !entries.isEmpty, entries.count == results.count else {
            finish(nil)
            return
        }
        visibilityRead = Task { [weak self] in
            let indexed = await Self.checkVisibility(entries)
            guard let self else { return }
            visibilityRead = nil
            finish(indexed)
        }
    }

    private func finish(_ indexed: [AppsMenuIndexedApplication]?) {
        guard let completion else { return }
        self.completion = nil
        timeout?.cancel()
        timeout = nil
        visibilityRead?.cancel()
        stopQuery()
        completion.resume(returning: indexed)
    }

    private func stopQuery() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        let query = query
        self.query = nil
        query?.stop()
    }

    @concurrent
    private nonisolated static func checkVisibility(_ entries: [Entry]) async -> [AppsMenuIndexedApplication]? {
        let key = "_NSURLIsHiddenBySystemKey" as CFString
        var indexed: [AppsMenuIndexedApplication] = []
        indexed.reserveCapacity(entries.count)
        for entry in entries {
            guard !Task.isCancelled else { return nil }
            let url = entry.url.standardizedFileURL.resolvingSymlinksInPath()
            var value: Unmanaged<CFTypeRef>?
            let succeeded = unsafe CFURLCopyResourcePropertyForKey(url as CFURL, key, &value, nil)
            let hidden = unsafe value?.takeRetainedValue()
            guard succeeded else {
                if !FileManager.default.fileExists(atPath: url.path) { continue }
                return nil
            }
            let hiddenBySystem: Bool
            if let hidden {
                guard let flag = hidden as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
                hiddenBySystem = flag.boolValue
            } else {
                hiddenBySystem = false
            }
            indexed.append(.init(url: url, displayName: entry.displayName, hiddenBySystem: hiddenBySystem))
        }
        return indexed.isEmpty ? nil : indexed
    }
}
