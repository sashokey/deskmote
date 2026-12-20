import AppKit

@MainActor
final class AppsLauncher {
    private let cache: AppsCatalogCache
    private let pinboard: AppsPinboard
    private let fileManager: () -> AppsMenuApplication?
    private let openApplication: @MainActor (URL, OpenIntent) -> Void

    init(cache: AppsCatalogCache, pinboard: AppsPinboard, fileManager: @escaping () -> AppsMenuApplication?,
         openApplication: (@MainActor (URL, OpenIntent) -> Void)?) {
        self.cache = cache
        self.pinboard = pinboard
        self.fileManager = fileManager
        self.openApplication = openApplication ?? { Self.openWorkspaceApplication(at: $0, intent: $1) }
    }

    enum OpenIntent: Equatable {
        case background
        case foreground
    }

    func launch(_ application: AppsMenuApplication, intent: OpenIntent, beforeOpening: () -> Void = {}) {
        if cache.usesIndex || pinboard.matchesPinnedTarget(application, in: cache.catalogSnapshot) {
            guard isCurrentBundle(application) else { return }
        }
        beforeOpening()
        openApplication(application.url, intent)
    }

    private func isCurrentBundle(_ application: AppsMenuApplication) -> Bool {
        let url = application.url
        guard url.isFileURL, url.pathExtension.lowercased() == "app",
              url.resolvingSymlinksInPath().standardizedFileURL.path == url.path,
              let info = AppsBundleMetadata(CFBundleCopyInfoDictionaryForURL(url as CFURL) as NSDictionary?),
              (nonEmptyAppValue(info.identifier) ?? url.path) == application.id else { return false }
        let package = info.package
        if package == "FNDR" {
            let systemFileManager = fileManager()
            return systemFileManager?.url == url && systemFileManager?.id == application.id
        }
        let background = info.background
        if package == "APPL", !background { return true }
        guard !background || info.agent else { return false }
        return cache.catalogSnapshot?.all?.contains { $0.id == application.id && $0.url == url } == true ||
            cache.lastIndexDuplicates.contains { $0.id == application.id && $0.url == url }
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

}
