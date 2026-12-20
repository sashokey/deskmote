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
    private static let pinsKey = "deskmote.appsMenu.pins"
    private static let catalogModeKey = "deskmote.appsMenu.catalogMode"
    private static let expandedKey = "deskmote.appsMenu.expanded"
    private static let concurrentIconReads = 4

    private struct StoredCatalog: Codable {
        private static let key = "deskmote.appsMenu.catalog.v1"
        private static let maximumBytes = 1_048_576

        let directories: [URL]?
        let applications: [AppsMenuApplication]
        let allApplications: [AppsMenuApplication]?
        let additionalCopies: [AppsMenuCopy]?
        let indexedCopies: [AppsMenuCopy]?

        static func load(from defaults: UserDefaults, directories: [URL]?) -> Self? {
            guard let data = defaults.data(forKey: key), data.count <= maximumBytes,
                  let catalog = try? JSONDecoder().decode(Self.self, from: data),
                  catalog.directories == directories else { return nil }
            return catalog
        }

        func save(to defaults: UserDefaults) {
            guard let data = try? JSONEncoder().encode(self), data.count <= Self.maximumBytes else { return }
            defaults.set(data, forKey: Self.key)
        }
    }

    private struct BundleMetadata {
        let package: String?
        let identifier: String?
        let background: Bool
        let agent: Bool
        let category: String?
        let displayName: String?
        let name: String?

        init?(_ info: NSDictionary?) {
            guard let info else { return nil }
            package = info["CFBundlePackageType"] as? String
            identifier = info["CFBundleIdentifier"] as? String
            background = info["LSBackgroundOnly"] as? Bool == true
            agent = info["LSUIElement"] as? Bool == true
            category = info["LSApplicationCategoryType"] as? String
            displayName = info["CFBundleDisplayName"] as? String
            name = info["CFBundleName"] as? String
        }
    }

    private struct Discovery: Sendable {
        var listed: [AppsMenuApplication] = []
        var duplicates: [AppsMenuCopy] = []
        private var identifiers = Set<String>()

        mutating func add(id: String, url: URL, indexedName: String? = nil, application: @autoclosure () -> AppsMenuApplication) {
            if identifiers.insert(id).inserted { listed.append(application()) }
            else { duplicates.append(AppsMenuCopy(id: id, url: url, name: indexedName)) }
        }
    }

    @concurrent
    nonisolated private static func resolveCopies(_ candidates: [AppsMenuCopy], preferred: [AppsMenuApplication],
                                                   pins: [AppsMenuPin]) async -> [AppsMenuCopy] {
        let pinned = Set(pins.flatMap { ($0.urls ?? [:]).values })
        var seen = Set(preferred.map(\.url))
        var resolved: [AppsMenuCopy] = []
        for var copy in candidates where seen.insert(copy.url).inserted {
            if pinned.contains(copy.url), let bundle = Bundle(url: copy.url), let metadata = BundleMetadata(bundle.infoDictionary as NSDictionary?) {
                copy.name = nonEmpty(copy.name).map(displayTitle)
                    ?? bundleDisplayTitle(bundle, metadata: metadata, url: copy.url)
                copy.category = applicationCategory(metadata)
            } else if !pinned.contains(copy.url) {
                copy.name = nil
                copy.category = nil
            }
            resolved.append(copy)
        }
        return resolved
    }

    typealias ReadIndex = @MainActor ([URL]) async -> [AppsMenuIndexedApplication]?

    private let isDeskMote: @Sendable (String?) -> Bool
    private let defaults: UserDefaults
    private let applicationDirectories: [URL]?
    private let readIndex: ReadIndex?
    private let suppliedSystemFileManager: AppsMenuApplication?
    private let openApplication: @MainActor (URL, OpenIntent) -> Void
    private let runningApplicationSnapshot: () -> [NSRunningApplication]
    private let readIcon: @MainActor (URL) async -> NSImage
    private let catalogNow: () -> ContinuousClock.Instant
    private let applicationIcons = NSCache<NSURL, NSImage>()
    private var iconCompletions: [URL: [(NSImage) -> Void]] = [:]
    private var queuedIconURLs: ArraySlice<URL> = []
    private var activeIconReads = 0
    private var catalogRead: Task<AppsMenuCatalog, Never>?
    private var lastCatalogRefresh: ContinuousClock.Instant?
    private var lastIndexDuplicates: [AppsMenuCopy] = []
    private(set) var catalogSnapshot: AppsMenuCatalog?

    private(set) var pins: [AppsMenuPin]
    var catalogMode: AppsMenuCatalogMode {
        didSet {
            guard catalogMode != oldValue else { return }
            defaults.set(catalogMode.rawValue, forKey: Self.catalogModeKey)
        }
    }
    var expanded: Bool {
        didSet {
            guard expanded != oldValue else { return }
            defaults.set(expanded, forKey: Self.expandedKey)
        }
    }

    init(isDeskMote: @escaping @Sendable (String?) -> Bool = { _ in false },
         defaults: UserDefaults = .standard, applicationDirectories: [URL]? = nil,
         runningApplicationSnapshot: @escaping () -> [NSRunningApplication] = { NSWorkspace.shared.runningApplications },
         readIcon: (@MainActor (URL) async -> NSImage)? = nil,
         readIndex: ReadIndex? = nil,
         systemFileManager: AppsMenuApplication? = nil,
         catalogNow: @escaping () -> ContinuousClock.Instant = { .now },
         openApplication: (@MainActor (URL, OpenIntent) -> Void)? = nil) {
        let catalogIndex: ReadIndex?
        if let readIndex {
            catalogIndex = readIndex
        } else if applicationDirectories == nil {
            catalogIndex = AppsMenuSpotlightQuery().read
        } else {
            catalogIndex = nil
        }
        self.isDeskMote = isDeskMote
        self.defaults = defaults
        self.applicationDirectories = applicationDirectories
        self.readIndex = catalogIndex
        suppliedSystemFileManager = systemFileManager
        self.openApplication = openApplication ?? { Self.openWorkspaceApplication(at: $0, intent: $1) }
        self.runningApplicationSnapshot = runningApplicationSnapshot
        self.readIcon = readIcon ?? { await Self.workspaceIcon(at: $0) }
        self.catalogNow = catalogNow
        applicationIcons.countLimit = 256
        if let catalog = StoredCatalog.load(from: defaults, directories: applicationDirectories) {
            let installed = Self.disambiguatedCatalog(catalog.applications) ?? catalog.applications
            if catalogIndex != nil, catalog.allApplications != nil {
                lastIndexDuplicates = catalog.indexedCopies ?? catalog.additionalCopies ?? []
            }
            catalogSnapshot = AppsMenuCatalog(installed: installed,
                all: catalogIndex == nil ? installed : catalog.allApplications, allUnavailable: false,
                additionalCopies: catalog.additionalCopies ?? [])
        }
        pins = defaults.data(forKey: Self.pinsKey)
            .flatMap { try? JSONDecoder().decode([AppsMenuPin].self, from: $0) } ?? []
        catalogMode = defaults.string(forKey: Self.catalogModeKey).flatMap(AppsMenuCatalogMode.init(rawValue:)) ?? .list
        expanded = defaults.bool(forKey: Self.expandedKey)
    }

    #if DEBUG || DESKMOTE_TEST
    func installedApplications() -> [AppsMenuApplication] {
        Self.installedApplications(in: applicationDirectories, fileManagerApplication: systemFileManager).listed
    }
    #endif

    var systemFileManager: AppsMenuApplication? {
        suppliedSystemFileManager ?? (applicationDirectories == nil ? Self.builtInFileManager : nil)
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
            async let installed = Self.discoverInstalledApplications(in: directories, fileManager: suppliedSystemFileManager)
            let indexedApps: Discovery?
            if let readIndex {
                let roots = directories ?? Self.defaultApplicationDirectories()
                let indexed = await readIndex(roots)
                indexedApps = await Self.discoverIndexedApplications(indexed, in: roots, isDeskMote: isDeskMote)
            } else {
                indexedApps = nil
            }
            let scan = await installed
            let all = readIndex == nil ? scan.listed : indexedApps?.listed
            let alternatives = indexedApps?.duplicates ?? self?.lastIndexDuplicates ?? []
            let visible = all ?? self?.catalogSnapshot?.all
            let candidates = scan.duplicates + alternatives
            let preferred = scan.listed + (visible ?? [])
            func makeSnapshot(for pins: [AppsMenuPin]) async -> AppsMenuCatalog {
                let copies = candidates.isEmpty ? [] : await Self.resolveCopies(candidates, preferred: preferred, pins: pins)
                return AppsMenuCatalog(installed: scan.listed, all: visible, allUnavailable: all == nil, additionalCopies: copies)
            }
            var snapshot = await makeSnapshot(for: self?.pins ?? [])
            let references = self?.missingReferences(in: snapshot) ?? []
            if !references.isEmpty {
                let moves = await snapshot.relocatedPins(references)
                if !moves.isEmpty {
                    self?.applyRelocations(moves)
                    snapshot = await makeSnapshot(for: self?.pins ?? [])
                }
            }
            self?.updateCatalogSnapshot(snapshot, indexedCopies: alternatives)
            return snapshot
        }
        catalogRead = read
        return read
    }

    private func missingReferences(in catalog: AppsMenuCatalog) -> [PinnedFileReference] {
        guard !catalog.allUnavailable else { return [] }
        return pins.flatMap { pin in
            (pin.urls ?? [:]).compactMap { id, url -> PinnedFileReference? in
                guard catalog.application(id, in: pin) == nil,
                      let data = defaults.data(forKey: PinnedFileReference.key(for: id)) else { return nil }
                return PinnedFileReference(id: id, url: url, bookmark: data)
            }
        }
    }

    private func applyRelocations(_ moves: [PinnedFileReference.Move]) {
        let current = moves.filter { move in
            guard let position = location(of: move.source.id) else { return false }
            return pins[position.pin].urls?[move.source.id] == move.source.url
                && defaults.data(forKey: PinnedFileReference.key(for: move.source.id)) == move.source.bookmark
        }
        guard !current.isEmpty else { return }
        updatePins { entries in
            for move in current {
                guard let position = location(of: move.source.id) else { continue }
                entries[position.pin].urls?[move.source.id] = move.destination
            }
        }
        for move in current {
            defaults.set(move.bookmark, forKey: PinnedFileReference.key(for: move.source.id))
        }
    }

    private func updateCatalogSnapshot(_ snapshot: AppsMenuCatalog, indexedCopies: [AppsMenuCopy]) {
        catalogRead = nil
        lastCatalogRefresh = catalogNow()
        guard snapshot != catalogSnapshot || indexedCopies != lastIndexDuplicates else { return }
        lastIndexDuplicates = indexedCopies
        catalogSnapshot = snapshot
        guard !snapshot.allUnavailable else { return }
        let catalog = StoredCatalog(directories: applicationDirectories, applications: snapshot.installed,
                                    allApplications: readIndex == nil ? nil : snapshot.all,
                                    additionalCopies: snapshot.additionalCopies,
                                    indexedCopies: indexedCopies)
        catalog.save(to: defaults)
    }

    @concurrent
    private nonisolated static func discoverInstalledApplications(
        in directories: [URL]?, fileManager: AppsMenuApplication?
    ) async -> Discovery {
        installedApplications(in: directories, fileManagerApplication: fileManager ?? (directories == nil ? builtInFileManager : nil))
    }

    private nonisolated static func defaultApplicationDirectories() -> [URL] {
        FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
    }

    @concurrent
    private nonisolated static func discoverIndexedApplications(
        _ indexed: [AppsMenuIndexedApplication]?, in directories: [URL], isDeskMote: @Sendable (String?) -> Bool
    ) async -> Discovery? {
        guard let indexed else { return nil }
        let roots = directories.map { $0.standardizedFileURL.resolvingSymlinksInPath().path }
        let ordered = indexed.map { entry in
            let url = entry.url.standardizedFileURL.resolvingSymlinksInPath()
            let rank = roots.firstIndex { url.path.hasPrefix($0 + "/") } ?? roots.count
            return (entry: entry, url: url, rank: rank)
        }.sorted { ($0.rank, $0.url.path) < ($1.rank, $1.url.path) }
        var paths = Set<URL>()
        var result = Discovery()
        for (entry, url, _) in ordered {
            guard !Task.isCancelled else { return nil }
            guard !entry.hiddenBySystem, entry.url.isFileURL, url.pathExtension.lowercased() == "app",
                  !url.pathComponents.dropLast().contains(where: { $0.lowercased().hasSuffix(".app") }),
                  paths.insert(url).inserted, let bundle = Bundle(url: url),
                  let metadata = BundleMetadata(bundle.infoDictionary as NSDictionary?),
                  (!metadata.background || metadata.agent) else { continue }
            let identifier = nonEmpty(bundle.bundleIdentifier) ?? url.path
            guard identifier != "com.apple.apps.launcher", !isDeskMote(identifier) else { continue }
            result.add(id: identifier, url: url, indexedName: entry.displayName, application: .init(id: identifier,
                name: displayTitle(nonEmpty(entry.displayName) ?? FileManager.default.displayName(atPath: url.path)),
                url: url, category: applicationCategory(metadata)))
        }
        result.listed = sortedCatalog(result.listed)
        return result
    }

    private nonisolated static let builtInFileManager: AppsMenuApplication? = {
        let fileManager = FileManager.default
        guard let coreServices = fileManager.urls(for: .coreServiceDirectory, in: .systemDomainMask).first,
              let children = try? fileManager.contentsOfDirectory(at: coreServices, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { return nil }
        let candidates = children.compactMap { path -> AppsMenuApplication? in
            guard path.pathExtension.lowercased() == "app", let bundle = Bundle(url: path),
                  let identifier = nonEmpty(bundle.bundleIdentifier), let metadata = BundleMetadata(bundle.infoDictionary as NSDictionary?),
                  metadata.package == "FNDR" else { return nil }
            let url = path.standardizedFileURL.resolvingSymlinksInPath()
            return .init(id: identifier, name: bundleDisplayTitle(bundle, metadata: metadata, url: url), url: url,
                         category: applicationCategory(metadata))
        }
        return candidates.count == 1 ? candidates.first : nil
    }()

    private nonisolated static func installedApplications(
        in directories: [URL]?, fileManagerApplication: AppsMenuApplication?
    ) -> Discovery {
        let fileManager = FileManager.default
        var paths: Set<URL> = []
        var result = Discovery()

        func appendApplication(at candidate: URL) {
            let url = candidate.standardizedFileURL.resolvingSymlinksInPath()
            guard paths.insert(url).inserted,
                  let bundle = Bundle(url: url),
                  let metadata = BundleMetadata(bundle.infoDictionary as NSDictionary?),
                  metadata.package == "APPL",
                  !metadata.background else { return }
            let identifier = nonEmpty(bundle.bundleIdentifier) ?? url.path
            result.add(id: identifier, url: url, application: .init(id: identifier, name: bundleDisplayTitle(bundle, metadata: metadata, url: url), url: url,
                                      category: applicationCategory(metadata)))
        }

        guard !Task.isCancelled else { return Discovery() }
        if let fileManagerApplication {
            paths.insert(fileManagerApplication.url)
            result.add(id: fileManagerApplication.id, url: fileManagerApplication.url, application: fileManagerApplication)
        }
        let applicationDirectories = directories ?? defaultApplicationDirectories()
        for directory in applicationDirectories {
            guard let enumerator = fileManager.enumerator(at: directory, includingPropertiesForKeys: nil,
                                                           options: [.skipsHiddenFiles, .skipsPackageDescendants],
                                                           errorHandler: { _, _ in true }) else { continue }
            for case let candidate as URL in enumerator {
                guard !Task.isCancelled else { return Discovery() }
                guard candidate.pathExtension.lowercased() == "app" else { continue }
                enumerator.skipDescendants()
                appendApplication(at: candidate)
            }
        }
        result.listed = disambiguatedCatalog(result.listed) ?? sortedCatalog(result.listed)
        return result
    }

    private nonisolated static func displayTitle(_ name: String) -> String {
        name.lowercased().hasSuffix(".app") && name.count > 4 ? String(name.dropLast(4)) : name
    }

    private nonisolated static func bundleDisplayTitle(_ bundle: Bundle, metadata: BundleMetadata, url: URL) -> String {
        let local = BundleMetadata(bundle.localizedInfoDictionary as NSDictionary?)
        let name = nonEmpty(local?.displayName)
            ?? nonEmpty(local?.name)
            ?? nonEmpty(metadata.displayName)
            ?? nonEmpty(metadata.name)
            ?? FileManager.default.displayName(atPath: url.path)
        return displayTitle(name)
    }

    private nonisolated static func applicationCategory(_ metadata: BundleMetadata) -> String {
        let prefix = "public.app-category."
        return metadata.category
            .flatMap { $0.hasPrefix(prefix) ? nonEmpty(String($0.dropFirst(prefix.count))) : nil } ?? "other"
    }

    private nonisolated static func disambiguatedCatalog(_ applications: [AppsMenuApplication]) -> [AppsMenuApplication]? {
        let displayNames = applications.reduce(into: [String: Int]()) { counts, application in
            counts[application.name, default: 0] += 1
        }
        guard displayNames.count < applications.count else { return nil }

        let bundleNames = applications.map { $0.url.deletingPathExtension().lastPathComponent }
        let bundleNameCounts = bundleNames.reduce(into: [String: Int]()) { counts, name in
            counts[name, default: 0] += 1
        }
        let renamed = zip(applications, bundleNames).map { application, bundleName in
            guard displayNames[application.name, default: 0] > 1, nonEmpty(bundleName) != nil,
                  displayNames[bundleName] == nil, bundleNameCounts[bundleName] == 1 else { return application }
            return AppsMenuApplication(id: application.id, name: bundleName, url: application.url, category: application.category)
        }
        return sortedCatalog(renamed)
    }

    private nonisolated static func sortedCatalog(_ applications: [AppsMenuApplication]) -> [AppsMenuApplication] {
        applications.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    private nonisolated static func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return string
    }

    struct RunningApplicationState {
        let pid: pid_t
        let bundleIdentifier: String?
        let url: URL?
        let policy: NSApplication.ActivationPolicy
        let isTerminated: Bool
        let isActive: Bool
    }

    struct RunningEntry: Equatable {
        let id: String
        let application: NSRunningApplication
        let bundleIdentifier: String?
        let url: URL?
        let name: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.name == rhs.name && lhs.url == rhs.url &&
                lhs.bundleIdentifier == rhs.bundleIdentifier && lhs.application.isEqual(rhs.application)
        }
    }

    #if DEBUG || DESKMOTE_TEST
    static func runningApplications<Application>(in snapshot: [Application],
                                                  state: (Application) -> RunningApplicationState) -> [Application] {
        identifiedRunningApplications(in: snapshot, state: state).map(\.application)
    }
    #endif

    private static func identifiedRunningApplications<Application>(
        in snapshot: [Application], state: (Application) -> RunningApplicationState
    ) -> [(id: String, application: Application, info: RunningApplicationState)] {
        var indices: [String: Int] = [:]
        var applications: [(id: String, application: Application, info: RunningApplicationState)] = []
        for application in snapshot {
            let info = state(application)
            guard info.pid > 0, info.policy == .regular, !info.isTerminated else { continue }
            let identity: String
            if let bundleID = nonEmpty(info.bundleIdentifier) {
                identity = "bundle:\(bundleID)"
            } else if let url = info.url, url.isFileURL {
                identity = "path:\(url.standardizedFileURL.resolvingSymlinksInPath().path)"
            } else {
                identity = "pid:\(info.pid)"
            }
            if let index = indices[identity] {
                if info.isActive, !applications[index].info.isActive {
                    applications[index] = (identity, application, info)
                }
            } else {
                indices[identity] = applications.count
                applications.append((identity, application, info))
            }
        }
        return applications
    }

    func runningEntries() -> [RunningEntry] {
        Self.identifiedRunningApplications(in: runningApplicationSnapshot()) { application in
            .init(pid: application.processIdentifier, bundleIdentifier: application.bundleIdentifier,
                  url: application.bundleURL, policy: application.activationPolicy,
                  isTerminated: application.isTerminated, isActive: application.isActive)
        }.map { entry in
            let info = entry.info
            let name = entry.application.localizedName ?? info.bundleIdentifier ??
                info.url?.deletingPathExtension().lastPathComponent ?? String(info.pid)
            return RunningEntry(id: entry.id, application: entry.application, bundleIdentifier: info.bundleIdentifier,
                                url: info.url, name: name)
        }
    }

    func requestIcon(at url: URL, completion: @escaping (NSImage) -> Void) {
        if let icon = applicationIcons.object(forKey: url as NSURL) {
            completion(icon)
            return
        }
        if iconCompletions[url] != nil {
            iconCompletions[url]?.append(completion)
            return
        }
        iconCompletions[url] = [completion]
        queuedIconURLs.append(url)
        startNextIconRead()
    }

    private func startNextIconRead() {
        guard activeIconReads < Self.concurrentIconReads, let url = queuedIconURLs.popFirst() else { return }
        if queuedIconURLs.startIndex >= queuedIconURLs.count {
            queuedIconURLs = Array(queuedIconURLs)[...]
        }
        activeIconReads += 1
        let readIcon = self.readIcon
        Task { [weak self] in
            let icon = await readIcon(url)
            guard let self else { return }
            applicationIcons.setObject(icon, forKey: url as NSURL)
            let completions = iconCompletions.removeValue(forKey: url) ?? []
            activeIconReads -= 1
            for completion in completions { completion(icon) }
            startNextIconRead()
        }
    }

    @concurrent
    private nonisolated static func workspaceIcon(at url: URL) async -> sending NSImage {
        let source = NSWorkspace.shared.icon(forFile: url.path)
        let icon = source.copy() as? NSImage ?? source
        icon.size = CGSize(width: 64, height: 64)
        return icon
    }

    enum OpenIntent: Equatable {
        case background
        case foreground
    }

    func launch(_ application: AppsMenuApplication, intent: OpenIntent, beforeOpening: () -> Void = {}) {
        if readIndex != nil || matchesPinnedTarget(application) {
            guard isCurrentBundle(application) else { return }
        }
        beforeOpening()
        openApplication(application.url, intent)
    }

    private func isCurrentBundle(_ application: AppsMenuApplication) -> Bool {
        let url = application.url
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              url.resolvingSymlinksInPath().standardizedFileURL.path == url.path,
              let info = BundleMetadata(CFBundleCopyInfoDictionaryForURL(url as CFURL) as NSDictionary?),
              (Self.nonEmpty(info.identifier) ?? url.path) == application.id else { return false }
        let package = info.package
        if package == "FNDR" {
            return systemFileManager?.url == url && systemFileManager?.id == application.id
        }
        let background = info.background
        if package == "APPL", !background { return true }
        guard !background || info.agent else { return false }
        return catalogSnapshot?.all?.contains { $0.id == application.id && $0.url == url } == true ||
            lastIndexDuplicates.contains { $0.id == application.id && $0.url == url }
    }

    func reopen(_ application: NSRunningApplication) {
        if let url = application.bundleURL, url.isFileURL {
            openApplication(url, .foreground)
        } else {
            application.activate(options: [])
        }
    }

    static func openConfiguration(for intent: OpenIntent) -> NSWorkspace.OpenConfiguration {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = intent == .foreground
        return configuration
    }

    private static func openWorkspaceApplication(at url: URL, intent: OpenIntent) {
        let configuration = openConfiguration(for: intent)
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
    }

    func pin(_ application: AppsMenuApplication) {
        guard location(of: application.id) == nil else { return }
        let pin = AppsMenuPin(id: UUID(), name: nil, applicationIDs: [application.id], urls: [application.id: application.url])
        updatePins { $0.append(pin) }
        let key = PinnedFileReference.key(for: application.id)
        if let bookmark = try? application.url.bookmarkData() {
            defaults.set(bookmark, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    func matchesPinnedTarget(_ app: AppsMenuApplication) -> Bool {
        guard let location = location(of: app.id) else { return false }
        return catalogSnapshot?.application(app.id, in: pins[location.pin])?.url == app.url
    }

    func unpin(_ appID: String) {
        guard let location = location(of: appID) else { return }
        updatePins { Self.removeApp(at: location, from: &$0) }
        defaults.removeObject(forKey: PinnedFileReference.key(for: appID))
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
        guard Self.nonEmpty(name) != nil,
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
            defaults.removeObject(forKey: PinnedFileReference.key(for: appID))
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
        guard updated != pins, let data = try? JSONEncoder().encode(updated) else { return false }
        defaults.set(data, forKey: Self.pinsKey)
        pins = updated
        return true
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
