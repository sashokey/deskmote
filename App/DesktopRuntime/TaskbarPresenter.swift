import AppKit
import Combine
@MainActor
final class TaskbarPresenter {
    private struct CloseProjectionInput: Equatable {
        let windows: DockSnapshot
        let spaces: WindowSpaceSnapshot
        let filter: StripDisplayFilter
    }

    private final class CloseBatch {
        var projection: (input: CloseProjectionInput, items: [String: StripItem])?
    }

    private let runtime: AppRuntime
    private let ordering: StripOrderStore
    private let topology: DisplayTopologyStore
    private let spaces: TaskbarSpaceStore
    private let displayUUID: String?
    private let applicationName: @MainActor (StripItem) -> String
    private weak var view: TaskbarView?
    private var subscriptions = Set<AnyCancellable>()
    private var refreshing = false
    private var liveIDs: [String] = []
    private var renderedSpaceRevision: UInt64 = 0
    private var renderedNameGeneration: UInt64?
    private var panelIsVisible: Bool
    private var panelAllowsWindowActions: Bool
    private let panelInvalidations = PassthroughSubject<Void, Never>()
    private var closeBatch: CloseBatch?

    init(view: TaskbarView, runtime: AppRuntime, ordering: StripOrderStore,
         topology: DisplayTopologyStore, spaces: TaskbarSpaceStore, displayUUID: String?,
         backgroundMenu: @escaping (NSEvent, NSView) -> Void,
         contextMenuVisibilityChanged: @escaping (Bool) -> Void,
         icons: AppIconResolver = .shared, system: any WindowSystemAccess = NativeWindowSystem(),
         applicationName: (@MainActor (StripItem) -> String)? = nil, initiallyVisible: Bool = true) {
        self.view = view
        self.runtime = runtime
        self.ordering = ordering
        self.topology = topology
        self.spaces = spaces
        self.displayUUID = displayUUID
        panelIsVisible = initiallyVisible
        panelAllowsWindowActions = initiallyVisible
        view.taskbarContent.setPresentationSuspended(!initiallyVisible)
        self.applicationName = applicationName ?? { item in
            if let bundleID = item.bundleIdentifier {
                return AppDisplayNameResolver.displayName(for: bundleID, origin: item.resourceOrigin)
            }
            return NSRunningApplication(processIdentifier: item.resourcePID)?.localizedName ?? item.appID
        }
        view.taskbarContent.canUseWindowActions = { [weak self] in
            guard let self, self.panelAllowsWindowActions else { return false }
            return self.allowsProjection(revision: self.renderedSpaceRevision)
        }
        view.taskbarContent.actions = TaskbarViewActions(
            toggle: { [weak self] in self?.trigger(.toggle($0.windowID), expected: $0) },
            activate: { [weak self] in self?.trigger(.activate($0.windowID), expected: $0) },
            close: { [weak self] in self?.trigger(.close($0.windowID), expected: $0) },
            withCloseBatch: { [weak self] perform in self?.withCloseBatch(perform) },
            quit: { [weak self] group in
                guard let self, self.panelAllowsWindowActions,
                      self.allowsProjection(revision: self.renderedSpaceRevision) else { return }
                let visible = self.visibleItems()
                var attempted = Set<pid_t>()
                for window in group.windows {
                    let item = window.item
                    guard visible[item.id]?.actionIdentity == item.actionIdentity,
                          let app = system.app(item.pid), !app.isTerminated,
                          let expected = item.processGeneration,
                          system.generation(item.pid) == expected,
                          app.origin == item.applicationOrigin else { continue }
                    let pid = item.owningApplication?.pid ?? item.pid
                    if let owner = item.owningApplication {
                        guard let parent = system.app(pid), !parent.isTerminated,
                              system.generation(pid) == owner.generation,
                              parent.origin == owner.origin else { continue }
                    }
                    guard attempted.insert(pid).inserted else { continue }
                    _ = system.terminate(pid, generation: item.owningApplication?.generation ?? expected,
                                         origin: item.owningApplication?.origin ?? item.applicationOrigin)
                }
            },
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

    private var displayFilter: StripDisplayFilter {
        StripDisplayFilter(scope: displayUUID, connectedUUIDs: topology.table.connectedUUIDs,
                           primaryUUID: topology.table.primaryUUID, physicalDisplayCount: topology.physicalDisplayCount)
    }

    private func visibleItems() -> [String: StripItem] {
        TaskbarPresentation.visibleItems(StripItem.openWindows(from: runtime.snapshot),
                                       filter: displayFilter, spaces: spaces.snapshot)
    }

    private func withCloseBatch(_ perform: () -> Void) {
        let previous = closeBatch
        closeBatch = CloseBatch()
        defer { closeBatch = previous }
        perform()
    }

    private func visibleCloseItems(in batch: CloseBatch) -> [String: StripItem] {
        let input = CloseProjectionInput(windows: runtime.snapshot, spaces: spaces.snapshot, filter: displayFilter)
        if let previous = batch.projection, previous.input == input { return previous.items }

        let items = visibleItems()
        batch.projection = (input, items)
        return items
    }

    private func allowsProjection(revision: UInt64, includePendingTransfers: Bool = false) -> Bool {
        if displayFilter.needsPrimaryDisplayEvidence(layoutCount: spaces.snapshot.layouts.count),
           !spaces.snapshot.layouts.isEmpty, spaces.snapshot.layouts["Main"] == nil { return false }
        return spaces.canUseProjection(on: displayUUID ?? topology.table.primaryUUID, renderedSpaceRevision: revision,
                                       includePendingTransfers: includePendingTransfers)
    }

    private func trigger(_ intent: UserIntent, expected: WindowActionIdentity) {
        let revision = renderedSpaceRevision
        let invalidations = spaces.activeSpaceChanges.merge(with: panelInvalidations).eraseToAnyPublisher()
        runtime.trigger(intent, expected: expected, projectionInvalidations: invalidations) { [weak self] in
            guard let self, self.view != nil, self.panelAllowsWindowActions,
                  self.allowsProjection(revision: revision) else { return false }
            let items: [String: StripItem]
            if intent.action == .close, let batch = self.closeBatch {
                items = self.visibleCloseItems(in: batch)
            } else {
                items = self.visibleItems()
            }
            return items[expected.groupID]?.actionIdentity == expected
        }
    }

    func setPanelVisible(_ visible: Bool) {
        guard panelIsVisible != visible else { return }
        panelIsVisible = visible
        panelAllowsWindowActions = false
        refreshGeneration &+= 1
        refreshScheduled = false
        guard visible else {
            view?.taskbarContent.setPresentationSuspended(true)
            panelInvalidations.send()
            return
        }
        view?.layoutSubtreeIfNeeded()
        view?.taskbarContent.setPresentationSuspended(false)
        refresh()
        view?.taskbarContent.layoutSubtreeIfNeeded()
        panelAllowsWindowActions = panelIsVisible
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
        let permitsProjection = allowsProjection(revision: confirmedSpaceRevision, includePendingTransfers: true)
        let activeItemID = runtime.effectiveActiveWindowID.flatMap { runtime.snapshot.windows[$0]?.groupID }
        let nameGeneration = AppDisplayNameResolver.cacheGeneration
        var namesAreCached = true
        let groups = TaskbarPresentation.groups(items: permitsProjection ? items : [], order: order, filter: displayFilter,
                                                activeItemID: activeItemID, spaces: spaces.snapshot) { item in
            let name = applicationName(item)
            if item.bundleIdentifier == nil || item.bundleIdentifier == name { namesAreCached = false }
            return name
        }
        view.taskbarContent.update(groups: groups, refreshIcons: refreshIcons)
        renderedSpaceRevision = confirmedSpaceRevision
        renderedNameGeneration = namesAreCached ? nameGeneration : nil
    }
}
