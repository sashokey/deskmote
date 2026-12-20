import AppKit
import Combine
@MainActor
final class TaskbarProjectionActions {
    private struct CloseProjectionInput: Equatable {
        let windows: DockSnapshot
        let spaces: WindowSpaceSnapshot
        let filter: StripDisplayFilter
    }

    private final class CloseBatch {
        var projection: (input: CloseProjectionInput, items: [String: StripItem])?
    }

    private let runtime: AppRuntime
    private let topology: DisplayTopologyStore
    private let spaces: TaskbarSpaceStore
    private let displayUUID: String?
    private weak var view: TaskbarView?
    private var renderedSpaceRevision: UInt64 = 0
    private var panelAllowsWindowActions: Bool
    private let panelInvalidations = PassthroughSubject<Void, Never>()
    private var closeBatch: CloseBatch?
    private let system: any WindowSystemAccess

    init(view: TaskbarView, runtime: AppRuntime, topology: DisplayTopologyStore, spaces: TaskbarSpaceStore,
         displayUUID: String?, system: any WindowSystemAccess, initiallyVisible: Bool) {
        self.view = view
        self.runtime = runtime
        self.topology = topology
        self.spaces = spaces
        self.displayUUID = displayUUID
        panelAllowsWindowActions = initiallyVisible
        self.system = system
    }

    func suspend() { panelAllowsWindowActions = false }
    func invalidate() { panelInvalidations.send() }
    func resume() { panelAllowsWindowActions = true }
    func didRender(revision: UInt64) { renderedSpaceRevision = revision }

    var canUseWindowActions: Bool {
        panelAllowsWindowActions && allowsProjection(revision: renderedSpaceRevision)
    }

    func quit(_ group: TaskbarGroupPresentation) {
        guard canUseWindowActions else { return }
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
    }

    var displayFilter: StripDisplayFilter {
        StripDisplayFilter(scope: displayUUID, connectedUUIDs: topology.table.connectedUUIDs,
                           primaryUUID: topology.table.primaryUUID, physicalDisplayCount: topology.physicalDisplayCount)
    }

    private func visibleItems() -> [String: StripItem] {
        TaskbarPresentation.visibleItems(StripItem.openWindows(from: runtime.snapshot),
                                       filter: displayFilter, spaces: spaces.snapshot)
    }

    func withCloseBatch(_ perform: () -> Void) {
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

    func allowsProjection(revision: UInt64, includePendingTransfers: Bool = false) -> Bool {
        if displayFilter.needsPrimaryDisplayEvidence(layoutCount: spaces.snapshot.layouts.count),
           !spaces.snapshot.layouts.isEmpty, spaces.snapshot.layouts["Main"] == nil { return false }
        return spaces.canUseProjection(on: displayUUID ?? topology.table.primaryUUID, renderedSpaceRevision: revision,
                                       includePendingTransfers: includePendingTransfers)
    }

    func trigger(_ intent: UserIntent, expected: WindowActionIdentity) {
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

}
