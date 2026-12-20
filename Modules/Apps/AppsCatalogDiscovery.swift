import AppKit

struct AppsBundleMetadata {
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

func nonEmptyAppValue(_ string: String?) -> String? {
    guard let string, !string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return string
}

enum AppsCatalogDiscovery {
    struct Discovery: Sendable {
        var listed: [AppsMenuApplication] = []
        var duplicates: [AppsMenuCopy] = []
        private var identifiers = Set<String>()

        mutating func add(id: String, url: URL, indexedName: String? = nil, application: @autoclosure () -> AppsMenuApplication) {
            if identifiers.insert(id).inserted { listed.append(application()) }
            else { duplicates.append(AppsMenuCopy(id: id, url: url, name: indexedName)) }
        }
    }

    @concurrent
    nonisolated static func resolveCopies(_ candidates: [AppsMenuCopy], preferred: [AppsMenuApplication],
                                                   pins: [AppsMenuPin]) async -> [AppsMenuCopy] {
        let pinned = Set(pins.flatMap { ($0.urls ?? [:]).values })
        var seen = Set(preferred.map(\.url))
        var resolved: [AppsMenuCopy] = []
        for var copy in candidates where seen.insert(copy.url).inserted {
            if pinned.contains(copy.url), let bundle = Bundle(url: copy.url), let metadata = AppsBundleMetadata(bundle.infoDictionary as NSDictionary?) {
                copy.name = nonEmptyAppValue(copy.name).map(displayTitle)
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

    @concurrent
    nonisolated static func discoverInstalledApplications(
        in directories: [URL]?, fileManager: AppsMenuApplication?
    ) async -> Discovery {
        installedApplications(in: directories, fileManagerApplication: fileManager ?? (directories == nil ? builtInFileManager : nil))
    }

    nonisolated static func defaultApplicationDirectories() -> [URL] {
        FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
    }

    @concurrent
    nonisolated static func discoverIndexedApplications(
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
                  let metadata = AppsBundleMetadata(bundle.infoDictionary as NSDictionary?),
                  (!metadata.background || metadata.agent) else { continue }
            let identifier = nonEmptyAppValue(bundle.bundleIdentifier) ?? url.path
            guard identifier != "com.apple.apps.launcher", !isDeskMote(identifier) else { continue }
            result.add(id: identifier, url: url, indexedName: entry.displayName, application: .init(id: identifier,
                name: displayTitle(nonEmptyAppValue(entry.displayName) ?? FileManager.default.displayName(atPath: url.path)),
                url: url, category: applicationCategory(metadata)))
        }
        result.listed = sortedCatalog(result.listed)
        return result
    }

    nonisolated static let builtInFileManager: AppsMenuApplication? = {
        let fileManager = FileManager.default
        guard let coreServices = fileManager.urls(for: .coreServiceDirectory, in: .systemDomainMask).first,
              let children = try? fileManager.contentsOfDirectory(at: coreServices, includingPropertiesForKeys: nil,
                                                                  options: [.skipsHiddenFiles]) else { return nil }
        let candidates = children.compactMap { path -> AppsMenuApplication? in
            guard path.pathExtension.lowercased() == "app", let bundle = Bundle(url: path),
                  let identifier = nonEmptyAppValue(bundle.bundleIdentifier), let metadata = AppsBundleMetadata(bundle.infoDictionary as NSDictionary?),
                  metadata.package == "FNDR" else { return nil }
            let url = path.standardizedFileURL.resolvingSymlinksInPath()
            return .init(id: identifier, name: bundleDisplayTitle(bundle, metadata: metadata, url: url), url: url,
                         category: applicationCategory(metadata))
        }
        return candidates.count == 1 ? candidates.first : nil
    }()

    nonisolated static func installedApplications(
        in directories: [URL]?, fileManagerApplication: AppsMenuApplication?
    ) -> Discovery {
        let fileManager = FileManager.default
        var paths: Set<URL> = []
        var result = Discovery()

        func appendApplication(at candidate: URL) {
            let url = candidate.standardizedFileURL.resolvingSymlinksInPath()
            guard paths.insert(url).inserted,
                  let bundle = Bundle(url: url),
                  let metadata = AppsBundleMetadata(bundle.infoDictionary as NSDictionary?),
                  metadata.package == "APPL",
                  !metadata.background else { return }
            let identifier = nonEmptyAppValue(bundle.bundleIdentifier) ?? url.path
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

    private nonisolated static func bundleDisplayTitle(_ bundle: Bundle, metadata: AppsBundleMetadata, url: URL) -> String {
        let local = AppsBundleMetadata(bundle.localizedInfoDictionary as NSDictionary?)
        let name = nonEmptyAppValue(local?.displayName)
            ?? nonEmptyAppValue(local?.name)
            ?? nonEmptyAppValue(metadata.displayName)
            ?? nonEmptyAppValue(metadata.name)
            ?? FileManager.default.displayName(atPath: url.path)
        return displayTitle(name)
    }

    private nonisolated static func applicationCategory(_ metadata: AppsBundleMetadata) -> String {
        let prefix = "public.app-category."
        return metadata.category
            .flatMap { $0.hasPrefix(prefix) ? nonEmptyAppValue(String($0.dropFirst(prefix.count))) : nil } ?? "other"
    }

    nonisolated static func disambiguatedCatalog(_ applications: [AppsMenuApplication]) -> [AppsMenuApplication]? {
        let displayNames = applications.reduce(into: [String: Int]()) { counts, application in
            counts[application.name, default: 0] += 1
        }
        guard displayNames.count < applications.count else { return nil }

        let bundleNames = applications.map { $0.url.deletingPathExtension().lastPathComponent }
        let bundleNameCounts = bundleNames.reduce(into: [String: Int]()) { counts, name in
            counts[name, default: 0] += 1
        }
        let renamed = zip(applications, bundleNames).map { application, bundleName in
            guard displayNames[application.name, default: 0] > 1, nonEmptyAppValue(bundleName) != nil,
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

}
