import AppKit
import Combine
import Foundation

@MainActor
final class TaskbarTopologyObservation: NSObject {
    private let topologySnapshotProvider: @MainActor () -> ScreenTopologySnapshot
    private let topologyRetryScheduler: DisplayTopologyRefreshController.ScheduleAfter
    private var topologyRefreshController: DisplayTopologyRefreshController?
    private let apply: (ScreenTopologySnapshot) -> Void
    private let reconfigure: (ScreenTopologySnapshot) -> Void

    init(snapshot: @escaping @MainActor () -> ScreenTopologySnapshot,
         retry: @escaping DisplayTopologyRefreshController.ScheduleAfter,
         apply: @escaping (ScreenTopologySnapshot) -> Void,
         reconfigure: @escaping (ScreenTopologySnapshot) -> Void) {
        topologySnapshotProvider = snapshot
        topologyRetryScheduler = retry
        self.apply = apply
        self.reconfigure = reconfigure
        super.init()
    }

    func prepare() -> ScreenTopologySnapshot {
        let seedController = makeTopologyRefreshController()
        topologyRefreshController = seedController
        return seedController.prepareForTopologyChange()
    }

    func observe() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    func stop() {
        topologyRefreshController?.cancel()
        topologyRefreshController = nil
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func screenParametersChanged() {
        let snapshot: ScreenTopologySnapshot
        if let seedController = topologyRefreshController {
            snapshot = seedController.prepareForTopologyChange()
        } else {
            snapshot = topologySnapshotProvider()
            apply(snapshot)
        }
        reconfigure(snapshot)
    }

    private func makeTopologyRefreshController() -> DisplayTopologyRefreshController {
        DisplayTopologyRefreshController(
            snapshotProvider: topologySnapshotProvider,
            applySnapshot: { [weak self] snapshot in
                self?.apply(snapshot)
            },
            onRetrySnapshot: { [weak self] snapshot in self?.reconfigure(snapshot) },
            scheduleAfter: topologyRetryScheduler
        )
    }
}
