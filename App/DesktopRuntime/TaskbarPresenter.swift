import AppKit
import Combine
@MainActor
final class TaskbarPresenter {
    private let runtime: AppRuntime
    private let ordering: StripOrderStore
    private let spaces: TaskbarSpaceStore
    private let applicationName: @MainActor (StripItem) -> String
    private weak var view: TaskbarView?
    private var subscriptions = Set<AnyCancellable>()
    private var refreshing = false
    private var liveIDs: [String] = []
    private var renderedNameGeneration: UInt64?
    private var panelIsVisible: Bool
    private let projection: TaskbarProjectionActions

    init(view: TaskbarView, runtime: AppRuntime, ordering: StripOrderStore,
         topology: DisplayTopologyStore, spaces: TaskbarSpaceStore, displayUUID: String?,
         backgroundMenu: @escaping (NSEvent, NSView) -> Void,
         contextMenuVisibilityChanged: @escaping (Bool) -> Void,
         icons: AppIconResolver = .shared, system: any WindowSystemAccess = NativeWindowSystem(),
         applicationName: (@MainActor (StripItem) -> String)? = nil, initiallyVisible: Bool = true) {
        self.view = view
        self.runtime = runtime
        self.ordering = ordering
        self.spaces = spaces
        panelIsVisible = initiallyVisible
        projection = TaskbarProjectionActions(view: view, runtime: runtime, topology: topology,
            spaces: spaces, displayUUID: displayUUID, system: system, initiallyVisible: initiallyVisible)
        view.taskbarContent.setPresentationSuspended(!initiallyVisible)
        self.applicationName = applicationName ?? { item in
            if let bundleID = item.bundleIdentifier {
                return AppDisplayNameResolver.displayName(for: bundleID, origin: item.resourceOrigin)
            }
            return NSRunningApplication(processIdentifier: item.resourcePID)?.localizedName ?? item.appID
        }
        view.taskbarContent.canUseWindowActions = { [weak projection] in projection?.canUseWindowActions == true }
        view.taskbarContent.actions = TaskbarViewActions(
            toggle: { [weak projection] in projection?.trigger(.toggle($0.windowID), expected: $0) },
            activate: { [weak projection] in projection?.trigger(.activate($0.windowID), expected: $0) },
            close: { [weak projection] in projection?.trigger(.close($0.windowID), expected: $0) },
            withCloseBatch: { [weak projection] perform in projection?.withCloseBatch(perform) },
            quit: { [weak projection] group in projection?.quit(group) },
            reorder: { [weak self] app, target, after in
                guard let self else { return }
                self.ordering.reorderGroup(app, relativeTo: target, after: after, current: self.liveIDs)
            },
            backgroundMenu: backgroundMenu,
            contextMenuVisibilityChanged: contextMenuVisibilityChanged
        )
        view.taskbarContent.iconProvider = { item in
            if let bundleID = item.item.bundleIdentifier { return icons.icon(for: bundleID, origin: item.item.resourceOrigin) }
            return NSRunningApplication(processIdentifier: item.item.resourcePID)?.icon
        }
        runtime.$snapshot.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        ordering.$liveOrder.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        topology.$table.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        topology.$physicalDisplayCount.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        spaces.activeSpaceChanges.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        spaces.$activeLayouts.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        spaces.$snapshot
            .map { snapshot in
                var presentation = snapshot
                presentation.heightMembershipStamps = [:]
                return presentation
            }
            .removeDuplicates(by: { [weak self] previous, current in
                guard let self, previous == current,
                      let renderedNameGeneration = self.renderedNameGeneration else { return false }
                return renderedNameGeneration == AppDisplayNameResolver.cacheGeneration
            })
            .sink { [weak self] _ in self?.scheduleRefresh() }
            .store(in: &subscriptions)
        spaces.$confirmedSpaceRevision.sink { [weak self] _ in self?.scheduleRefresh() }.store(in: &subscriptions)
        icons.changes.sink { [weak self] in self?.scheduleRefresh(refreshIcons: true) }.store(in: &subscriptions)
        refresh()
    }

    private var refreshScheduled = false
    private var refreshGeneration: UInt64 = 0
    private var iconsDirty = false

    func setPanelVisible(_ visible: Bool) {
        guard panelIsVisible != visible else { return }
        panelIsVisible = visible
        projection.suspend()
        refreshGeneration &+= 1
        refreshScheduled = false
        guard visible else {
            view?.taskbarContent.setPresentationSuspended(true)
            projection.invalidate()
            return
        }
        view?.layoutSubtreeIfNeeded()
        view?.taskbarContent.setPresentationSuspended(false)
        refresh()
        view?.taskbarContent.layoutSubtreeIfNeeded()
        if panelIsVisible { projection.resume() }
    }

    private func scheduleRefresh(refreshIcons: Bool = false) {
        iconsDirty = iconsDirty || refreshIcons
        guard panelIsVisible, !refreshing, !refreshScheduled else { return }
        refreshScheduled = true
        let generation = refreshGeneration
        spaces.schedulePresenterRefresh { [weak self] in
            guard let self, self.panelIsVisible, self.refreshGeneration == generation else { return }
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        guard panelIsVisible, !refreshing, let view else { return }
        refreshing = true
        let refreshIcons = iconsDirty
        iconsDirty = false
        defer {
            refreshing = false
            if iconsDirty { scheduleRefresh() }
        }
        let items = StripItem.openWindows(from: runtime.snapshot)
        liveIDs = items.map(\.id)
        let keys = Dictionary(items.map { ($0.id, $0.applicationKey) }, uniquingKeysWith: { first, _ in first })
        let order = TaskbarGroupOrdering.contiguous(ordering.reconciled(current: liveIDs, appKeyOf: keys), appKeys: keys)
        let confirmedSpaceRevision = spaces.confirmedSpaceRevision
        let permitsProjection = projection.allowsProjection(revision: confirmedSpaceRevision, includePendingTransfers: true)
        let activeItemID = runtime.effectiveActiveWindowID.flatMap { runtime.snapshot.windows[$0]?.groupID }
        let nameGeneration = AppDisplayNameResolver.cacheGeneration
        var namesAreCached = true
        let groups = TaskbarPresentation.groups(items: permitsProjection ? items : [], order: order, filter: projection.displayFilter,
                                                activeItemID: activeItemID, spaces: spaces.snapshot) { item in
            let name = applicationName(item)
            if item.bundleIdentifier == nil || item.bundleIdentifier == name { namesAreCached = false }
            return name
        }
        view.taskbarContent.update(groups: groups, refreshIcons: refreshIcons)
        projection.didRender(revision: confirmedSpaceRevision)
        renderedNameGeneration = namesAreCached ? nameGeneration : nil
    }
}
