import AppKit

@MainActor
final class AppsMenuPreferences {
    private static let catalogModeKey = "deskmote.appsMenu.catalogMode"
    private static let expandedKey = "deskmote.appsMenu.expanded"
    private let defaults: UserDefaults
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

    init(defaults: UserDefaults) {
        self.defaults = defaults
        catalogMode = defaults.string(forKey: Self.catalogModeKey).flatMap(AppsMenuCatalogMode.init(rawValue:)) ?? .list
        expanded = defaults.bool(forKey: Self.expandedKey)
    }
}

@MainActor
final class AppsCatalogCache {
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

    private let defaults: UserDefaults
    private let applicationDirectories: [URL]?
    let usesIndex: Bool
    private(set) var lastIndexDuplicates: [AppsMenuCopy] = []
    private(set) var catalogSnapshot: AppsMenuCatalog?

    init(defaults: UserDefaults, applicationDirectories: [URL]?, usesIndex: Bool) {
        self.defaults = defaults
        self.applicationDirectories = applicationDirectories
        self.usesIndex = usesIndex
        if let catalog = StoredCatalog.load(from: defaults, directories: applicationDirectories) {
            let installed = AppsCatalogDiscovery.disambiguatedCatalog(catalog.applications) ?? catalog.applications
            if usesIndex, catalog.allApplications != nil {
                lastIndexDuplicates = catalog.indexedCopies ?? catalog.additionalCopies ?? []
            }
            catalogSnapshot = AppsMenuCatalog(installed: installed,
                all: !usesIndex ? installed : catalog.allApplications, allUnavailable: false,
                additionalCopies: catalog.additionalCopies ?? [])
        }
    }

    func publish(_ snapshot: AppsMenuCatalog, indexedCopies: [AppsMenuCopy]) {
        guard snapshot != catalogSnapshot || indexedCopies != lastIndexDuplicates else { return }
        lastIndexDuplicates = indexedCopies
        catalogSnapshot = snapshot
        guard !snapshot.allUnavailable else { return }
        let catalog = StoredCatalog(directories: applicationDirectories, applications: snapshot.installed,
                                    allApplications: !usesIndex ? nil : snapshot.all,
                                    additionalCopies: snapshot.additionalCopies,
                                    indexedCopies: indexedCopies)
        catalog.save(to: defaults)
    }
}
