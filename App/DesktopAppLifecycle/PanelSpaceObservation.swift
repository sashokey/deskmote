import AppKit
import Combine
import Foundation

struct PanelSpaceLayouts {
    let layouts: TaskbarSpaceStore.Layouts
    let panelCount: Int

    func layout(for key: String?) -> SpaceLayoutSnapshot? {
        let local = key.flatMap { layouts[$0] }
        let shared = layouts.count == 1 ? layouts["Main"] : nil
        let primaryFallback = key == nil && panelCount == 1 && layouts.count == 1 ? layouts.values.first : nil
        return local ?? shared ?? primaryFallback
    }
}

@MainActor
final class PanelSpaceObservation {
    private struct PanelDisplayState: Equatable {
        let primary: String?
        let borderlessWindow: TaskbarBorderlessWindow?

        init(snapshot: DockSnapshot, table: WindowDisplayAttribution.Table, presentation: SystemPresentation) {
            primary = table.primaryUUID
            guard let owner = presentation.fullscreenPID,
                  let window = snapshot.windows.values.first(where: {
                      $0.status == .active && $0.isOnDesktop && $0.cgWindowID != nil &&
                      ($0.pid == owner || $0.owningApplication?.pid == owner)
                  }),
                  let frame = window.borderlessFullscreenFrame,
                  let display = DisplayCoverage.display(for: frame, in: table) else {
                borderlessWindow = nil
                return
            }
            borderlessWindow = TaskbarBorderlessWindow(target: window.actionIdentity, frame: frame, display: display)
        }
    }

    private let runtime: AppRuntime
    private let stripOrderStore: StripOrderStore
    private let displayTopologyStore: DisplayTopologyStore
    private let spaceStore: TaskbarSpaceStore
    private let presentationChanges: AnyPublisher<SystemPresentation, Never>?
    private var presentation = SystemPresentation(pid: nil, options: [])
    private var spaceSubscriptions = Set<AnyCancellable>()
    private let panels: TaskbarPanelSet
    private let polling: TaskbarWindowPolling
    private var isRunning = false

    init(runtime: AppRuntime, stripOrderStore: StripOrderStore, displayTopologyStore: DisplayTopologyStore,
         spaceStore: TaskbarSpaceStore, panels: TaskbarPanelSet, polling: TaskbarWindowPolling,
         presentationChanges: AnyPublisher<SystemPresentation, Never>?) {
        self.runtime = runtime
        self.stripOrderStore = stripOrderStore
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        self.presentationChanges = presentationChanges
        self.panels = panels
        self.polling = polling
    }

    func start() {
        isRunning = true
        let spaceUpdates = spaceStore.$snapshot.merge(with: spaceStore.activeSpaceChanges.compactMap { [weak spaceStore] in
            spaceStore?.snapshot
        })
        stripOrderStore.trackInventory(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                                       spaceSnapshots: spaceUpdates.eraseToAnyPublisher())
            .store(in: &spaceSubscriptions)
        startSpaceObservation()
        spaceStore.start(snapshots: runtime.$snapshot.eraseToAnyPublisher(),
                         windowInvalidations: runtime.windowSpaceInvalidations)
    }

    func stop() {
        isRunning = false
        spaceSubscriptions.removeAll()
        spaceStore.stop()
    }

    func screenParametersChanged(_ snapshot: ScreenTopologySnapshot) {
        guard isRunning else { return }
        let displaySetChanged = rebuildPanels(snapshot)
        panels.units.forEach { $0.coordinator.screenParametersChanged(displaySetChanged: displaySetChanged) }
    }

    @discardableResult
    func rebuildPanels(_ snapshot: ScreenTopologySnapshot) -> Bool {
        guard isRunning, panels.rebuild(snapshot: snapshot) else { return false }
        applySpaceLayouts(spaceStore.activeLayouts,
                          displays: PanelDisplayState(snapshot: runtime.snapshot, table: snapshot.attributionTable,
                                                      presentation: presentation))
        polling.scheduleWindowHeightPollingReconciliation()
        return true
    }

    private func startSpaceObservation() {
        let presentation = (presentationChanges ?? SystemPresentation.changes())
            .handleEvents(receiveOutput: { [weak self] in self?.presentation = $0 })
        let displays = runtime.$snapshot.combineLatest(displayTopologyStore.$table, presentation)
            .map { PanelDisplayState(snapshot: $0, table: $1, presentation: $2) }
            .removeDuplicates()
        spaceStore.$activeLayouts.combineLatest(displays).sink { [weak self] layouts, displays in
            self?.applySpaceLayouts(layouts, displays: displays)
        }.store(in: &spaceSubscriptions)
        spaceStore.panelLayoutConfirmations.sink { [weak self] layouts in
            guard let self else { return }
            self.applySpaceLayouts(layouts, displays: PanelDisplayState(
                snapshot: self.runtime.snapshot, table: self.displayTopologyStore.table, presentation: self.presentation))
        }.store(in: &spaceSubscriptions)
        spaceStore.activeSpaceChanges.sink { [weak self] _ in
            guard let self else { return }
            self.polling.spaceWillChange()
            self.panels.units.forEach { $0.coordinator.presentation.spaceWillChange() }
        }.store(in: &spaceSubscriptions)
        spaceStore.desktopReturns.sink { [weak self] _ in
            self?.runtime.refreshFrontmostWindow()
        }.store(in: &spaceSubscriptions)
    }

    private func applySpaceLayouts(_ layouts: TaskbarSpaceStore.Layouts, displays: PanelDisplayState) {
        guard isRunning else { return }
        let selection = PanelSpaceLayouts(layouts: layouts, panelCount: panels.units.count)
        var watch: TaskbarBorderlessWindow?
        for unit in panels.units {
            let key = unit.key ?? displays.primary
            guard let layout = selection.layout(for: key) else {
                unit.coordinator.presentation.applySpaceUnavailable()
                continue
            }
            let fullscreen = layout.fullscreenSpaceIDs.contains(layout.currentSpaceID)
            let borderless = key.map { $0 == displays.borderlessWindow?.display } ?? false
            if borderless, !fullscreen, unit.coordinator.dockPanel != nil { watch = displays.borderlessWindow }
            unit.coordinator.presentation.applySpaceFullscreen(fullscreen || borderless)
        }
        polling.watch(watch)
    }
}
