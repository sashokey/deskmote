import AppKit
import Combine
import Foundation

@MainActor
final class TaskbarPanelSet {
    struct Unit {
        let key: String?
        let coordinator: PanelCoordinator
    }

    private(set) var units: [Unit] = []

    private let runtime: AppRuntime
    private let stripOrderStore: StripOrderStore
    private let displayTopologyStore: DisplayTopologyStore
    private let spaceStore: TaskbarSpaceStore
    private let startCoordinator: (PanelCoordinator) -> Bool
    var leadingSlotFactory: TaskbarLeadingSlotFactory?

    var onRequestTaskbarMenu: ((NSEvent, NSView) -> Void)? {
        didSet { units.forEach { $0.coordinator.onRequestTaskbarMenu = onRequestTaskbarMenu } }
    }

    private weak var transparencySettings: SettingsCoordinator?
    private var transparencySubscription: AnyCancellable?
    private var isTaskbarTransparent = true
    var presentationChanged: () -> Void = {}

    init(runtime: AppRuntime, stripOrderStore: StripOrderStore, displayTopologyStore: DisplayTopologyStore,
         spaceStore: TaskbarSpaceStore, startCoordinator: @escaping (PanelCoordinator) -> Bool) {
        self.runtime = runtime
        self.stripOrderStore = stripOrderStore
        self.displayTopologyStore = displayTopologyStore
        self.spaceStore = spaceStore
        self.startCoordinator = startCoordinator
    }

    func bindTaskbarTransparency(to settings: SettingsCoordinator) {
        guard transparencySettings !== settings else { return }
        transparencySubscription?.cancel()
        transparencySettings = settings
        transparencySubscription = settings.$isTaskbarTransparent.sink { [weak self] value in
            guard let self, self.isTaskbarTransparent != value else { return }
            self.isTaskbarTransparent = value
            self.units.forEach { $0.coordinator.setTaskbarTransparent(value) }
        }
    }

    func stopObservingSettings() {
        transparencySubscription?.cancel()
        transparencySubscription = nil
        transparencySettings = nil
    }

    func tearDown() {
        for unit in units {
            unit.coordinator.tearDown()
        }
        units = []
    }

    func rebuild(snapshot: ScreenTopologySnapshot) -> Bool {
        let desired = TaskbarDisplaySet.desiredUnitKeys(
            connectedKeys: snapshot.identifiedDisplayUUIDs, physicalDisplayCount: snapshot.physicalDisplayCount,
            hasIdentifiedPrimary: snapshot.attributionTable.primaryUUID != nil
        )
        let current = units.map(\.key)
        guard desired != current else { return false }
        let desiredSet = Set(desired.map { $0 ?? "" })
        var survivors: [String?: Unit] = [:]
        for unit in units {
            if desiredSet.contains(unit.key ?? "") {
                survivors[unit.key] = unit
            } else {
                unit.coordinator.tearDown()
            }
        }
        units = desired.compactMap { key in
            if let survivor = survivors[key] { return survivor }
            guard let unit = makeUnit(key: key) else { return nil }
            return unit
        }
        return true
    }

    private func makeUnit(key: String?) -> Unit? {
        let placement: TaskbarUnitPlacement = key.map { .fixed(displayUUID: $0) } ?? .primary
        let coordinator = PanelCoordinator(
            placement: placement,
            runtime: runtime,
            stripOrderStore: stripOrderStore,
            displayTopologyStore: displayTopologyStore,
            spaceStore: spaceStore
        )
        coordinator.leadingSlotFactory = leadingSlotFactory
        coordinator.setTaskbarTransparent(isTaskbarTransparent)
        coordinator.onRequestTaskbarMenu = onRequestTaskbarMenu
        coordinator.onAccessoryInteraction = { [weak self] unit, kind in
            self?.admitAccessory(for: unit, kind: kind) ?? false
        }
        coordinator.presentation.onPanelPresentationChanged = { [weak self] in self?.presentationChanged() }
        guard startCoordinator(coordinator) else { return nil }
        return Unit(key: key, coordinator: coordinator)
    }

    private func admitAccessory(for unit: PanelCoordinator, kind: PanelCoordinator.AccessoryKind) -> Bool {
        let others = units.filter { $0.coordinator !== unit }
        if kind == .backgroundClick {
            for other in others { other.coordinator.taskbarView?.taskbarContent.dismissLeadingSlot() }
            return true
        }
        if kind == .implicit, others.contains(where: { $0.coordinator.taskbarView?.taskbarContent.hasExplicitPopup == true }) {
            return false
        }
        for other in others {
            other.coordinator.dismissTaskbarPopups()
        }
        return true
    }
}
