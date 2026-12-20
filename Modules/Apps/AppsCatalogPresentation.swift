import AppKit

struct AppsAlphabeticalLayout {
    struct Item: Equatable {
        enum Kind: Hashable {
            case section
            case list
            case grid
        }

        enum Target: Equatable {
            case section(String)
            case application(AppsMenuApplication)
        }

        enum Role: Equatable {
            case section(String)
            case listApp(AppsMenuApplication)
            case gridApp(AppsMenuApplication)

            var kind: Kind {
                switch self {
                case .section: .section
                case .listApp: .list
                case .gridApp: .grid
                }
            }

            var label: String {
                switch self {
                case .section(let letter): letter
                case .listApp(let app), .gridApp(let app): app.name
                }
            }

            var target: Target {
                switch self {
                case .section(let letter): .section(letter)
                case .listApp(let app), .gridApp(let app): .application(app)
                }
            }
        }

        let identifier: NSUserInterfaceItemIdentifier
        let frame: CGRect
        let role: Role
    }

    let items: [Item]
    let height: CGFloat
    private let indices: [NSUserInterfaceItemIdentifier: Int]

    init(items: [Item], height: CGFloat) {
        self.items = items
        self.height = height
        indices = Dictionary(items.enumerated().map { ($0.element.identifier, $0.offset) },
                             uniquingKeysWith: { first, _ in first })
    }

    func frame(for identifier: NSUserInterfaceItemIdentifier) -> CGRect? {
        item(for: identifier)?.frame
    }

    func item(for identifier: NSUserInterfaceItemIdentifier) -> Item? {
        indices[identifier].map { items[$0] }
    }

    func items(intersecting rect: CGRect) -> [Item] {
        guard !rect.isEmpty else { return [] }
        var lower = 0
        var upper = items.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if items[middle].frame.maxY <= rect.minY {
                lower = middle + 1
            } else {
                upper = middle
            }
        }
        return items[lower...].prefix { $0.frame.minY < rect.maxY }.filter { $0.frame.intersects(rect) }
    }
}

struct AppsCatalogGeometry {
    static let rowPitch: CGFloat = 42
    static let tilePitch: CGFloat = 84
    static let tileIconSize: CGFloat = 38
    let width: CGFloat

    func horizontal(_ value: CGFloat) -> CGFloat {
        value * min(1, width / 642)
    }

    static func applicationIdentifier(_ app: AppsMenuApplication) -> NSUserInterfaceItemIdentifier {
        NSUserInterfaceItemIdentifier("catalog-app-" + app.id)
    }

    static func alphabetKey(_ app: AppsMenuApplication) -> String {
        guard let initial = app.name.first, initial.isLetter else { return "#" }
        return String(initial).folding(options: .diacriticInsensitive, locale: .current).localizedUppercase
    }

    func appRowFrame(index: Int, top: CGFloat) -> CGRect {
        let leading = horizontal(62)
        return CGRect(x: leading, y: top + CGFloat(index) * Self.rowPitch - 6,
                      width: max(0, width - leading * 2), height: 40)
    }

    func alphabeticalLayout(_ apps: [AppsMenuApplication], grid: Bool, top: CGFloat) -> AppsAlphabeticalLayout {
        var items: [AppsAlphabeticalLayout.Item] = []
        var y = top
        let groups = Dictionary(grouping: apps, by: Self.alphabetKey)
        let sectionInset = horizontal(53)
        let tileWidth = max(1, horizontal(96) - 2)
        for key in groups.keys.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
            guard let group = groups[key] else { continue }
            let sectionFrame = CGRect(x: sectionInset, y: y - 10, width: max(0, width - sectionInset * 2), height: 40)
            items.append(.init(identifier: NSUserInterfaceItemIdentifier("section-\(key)"),
                               frame: sectionFrame, role: .section(key)))
            y += 40
            for (index, app) in group.enumerated() {
                let identifier = Self.applicationIdentifier(app)
                if grid {
                    let x = horizontal(81 + CGFloat(index % 6) * 96)
                    let frame = CGRect(x: x - tileWidth / 2, y: y + CGFloat(index / 6) * Self.tilePitch - 7,
                                       width: tileWidth, height: 79)
                    items.append(.init(identifier: identifier, frame: frame, role: .gridApp(app)))
                } else {
                    let frame = appRowFrame(index: index, top: y)
                    items.append(.init(identifier: identifier, frame: frame, role: .listApp(app)))
                }
            }
            if grid {
                y += CGFloat((group.count + 5) / 6) * Self.tilePitch + 16
            } else {
                y += CGFloat(group.count) * Self.rowPitch + 10
            }
        }
        return AppsAlphabeticalLayout(items: items, height: y)
    }
}

@MainActor
final class AppsCatalogPresentation {
    private(set) var snapshot: AppsMenuCatalog?
    let search = AppsCatalogSearch()
    private var read: Task<Void, Never>?

    var notice: String? {
        snapshot?.allUnavailable == true ? String(localized: "macOS app catalog is unavailable.", table: "Apps") : nil
    }

    func load(from store: AppsMenuStore, changed: @escaping (AppsMenuCatalog) -> Void) {
        cancelLoading()
        read = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let next = await store.loadCatalog()
            guard !Task.isCancelled, let self else { return }
            self.read = nil
            if self.snapshot != next { changed(next) }
        }
    }

    func cancelLoading() {
        read?.cancel()
        read = nil
    }

    isolated deinit { read?.cancel() }

    func replace(with snapshot: AppsMenuCatalog) {
        self.snapshot = snapshot
        search.replace(applications: snapshot.all, notice: notice)
    }
}

@MainActor
final class AppsCatalogSearch {
    struct SearchPage {
        let rows: [AppsMenuApplication]
        let notice: String?
        let status: String?
        let width: CGFloat
        let layout: AppsAlphabeticalLayout
    }

    private(set) var query = ""
    private(set) var currentPage: SearchPage?
    private var searchMatches: [AppsMenuApplication]?
    private var applications: [AppsMenuApplication]?
    private var notice: String?

    func replace(applications: [AppsMenuApplication]?, notice: String?) {
        self.applications = applications
        self.notice = notice
        searchMatches = nil
    }

    func setQuery(_ query: String) {
        guard self.query != query else { return }
        self.query = query
        searchMatches = nil
    }

    func clearSearch() {
        searchMatches = nil
        currentPage = nil
    }

    func page(in geometry: AppsCatalogGeometry) -> SearchPage {
        if let page = currentPage, page.width == geometry.width, searchMatches != nil { return page }
        let rows = searchMatches ?? applications?.filter { $0.name.localizedStandardContains(query) } ?? []
        searchMatches = rows
        let status: String?
        if applications == nil {
            status = notice ?? String(localized: "Loading apps…", table: "Apps")
        } else {
            status = rows.isEmpty ? String(localized: "No matching apps", table: "Apps") : nil
        }
        let visibleNotice = applications == nil ? nil : notice
        let offset: CGFloat = visibleNotice == nil ? 0 : 40
        let top = 6 + offset
        let items = rows.enumerated().map { index, app in
            AppsAlphabeticalLayout.Item(identifier: AppsCatalogGeometry.applicationIdentifier(app),
                frame: geometry.appRowFrame(index: index, top: top), role: .listApp(app))
        }
        let height = status == nil ? top + CGFloat(items.count) * AppsCatalogGeometry.rowPitch : 42 + offset
        let next = SearchPage(rows: rows, notice: visibleNotice, status: status, width: geometry.width,
                              layout: AppsAlphabeticalLayout(items: items, height: height + 12))
        currentPage = next
        return next
    }
}
