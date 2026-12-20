import AppKit
import Combine
import Foundation

struct TaskbarBorderlessWindow: Equatable {
    let target: WindowActionIdentity
    let frame: CGRect
    let display: String
}

@MainActor
final class TaskbarWindowPolling {
    private enum PollingMode: Equatable {
        case visible
        case borderless(TaskbarBorderlessWindow)
    }

    private let runtime: AppRuntime
    private let spaceStore: TaskbarSpaceStore
    private let windowPoller: OnScreenWindowPoller?
    private let windowHeightFallback: WindowHeightFallback?
    private var windowPolling: (mode: PollingMode, startedAt: ContinuousClock.Instant)?
    private var borderlessWatch: TaskbarBorderlessWindow?
    private var heightPollingReconciliationScheduled = false
    private let panels: TaskbarPanelSet
    private var isRunning = false

    init(runtime: AppRuntime, panels: TaskbarPanelSet, spaceStore: TaskbarSpaceStore,
         poller: OnScreenWindowPoller?, fallback: WindowHeightFallback?) {
        self.runtime = runtime
        self.panels = panels
        self.spaceStore = spaceStore
        windowPoller = poller
        windowHeightFallback = fallback
    }

    func start() { isRunning = true }

    func stop() {
        isRunning = false
        stopWindowPolling()
    }

    func invalidateHeights() { windowHeightFallback?.invalidatePendingWork() }

    func spaceWillChange() {
        invalidateHeights()
        borderlessWatch = nil
        scheduleWindowHeightPollingReconciliation()
    }

    func watch(_ watch: TaskbarBorderlessWindow?) {
        guard borderlessWatch != watch else { return }
        borderlessWatch = watch
        scheduleWindowHeightPollingReconciliation()
    }

    func panelPresentationChanged() {
        guard isRunning else { return }
        if !panels.units.contains(where: { $0.coordinator.panelsAreVisible }) {
            windowHeightFallback?.invalidatePendingWork()
        }
        scheduleWindowHeightPollingReconciliation()
    }

    func scheduleWindowHeightPollingReconciliation() {
        guard isRunning, !heightPollingReconciliationScheduled,
              windowPoller != nil else { return }
        heightPollingReconciliationScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.heightPollingReconciliationScheduled = false
            self.reconcileWindowHeightPolling()
        }
    }

    private func reconcileWindowHeightPolling() {
        guard isRunning, let windowPoller else { return }
        if panels.units.contains(where: { $0.coordinator.panelsAreVisible }) {
            guard windowPolling?.mode != .visible else { return }
            stopWindowPolling()
            windowHeightFallback?.start()
            windowPolling = (.visible, .now)
            windowPoller.start { [weak self, windowHeightFallback] sample in
                let accepted = DispatchQueue.main.sync { self?.acceptWindowSample(sample) == true }
                if accepted { windowHeightFallback?.accept(sample) }
            }
            return
        }
        guard !panels.units.contains(where: { $0.coordinator.presentation.hasPendingPanelShow }) else { return }
        guard let watch = borderlessWatch, let id = watch.target.cgWindowID, !spaceStore.isAwaitingPanelLayout else {
            stopWindowPolling()
            return
        }
        guard windowPolling?.mode != .borderless(watch) else { return }
        stopWindowPolling()
        windowPolling = (.borderless(watch), .now)
        windowPoller.watchWindow(id, pid: watch.target.pid, frame: watch.frame) { [weak self] frame, capturedAt in
            DispatchQueue.main.sync {
                guard let self, let polling = self.windowPolling, polling.mode == .borderless(watch),
                      self.borderlessWatch == watch, capturedAt >= polling.startedAt else { return }
                self.runtime.acceptBorderlessFrame(frame, for: watch.target, capturedAt: capturedAt)
            }
        }
    }

    private func acceptWindowSample(_ sample: OnScreenWindowPoller.Sample) -> Bool {
        guard let windowPolling, windowPolling.mode == .visible, sample.capturedAt >= windowPolling.startedAt,
              panels.units.contains(where: { $0.coordinator.panelsAreVisible }) else { return false }
        runtime.acceptOnScreenInventory(sample.inventory, capturedAt: sample.capturedAt)
        return true
    }

    private func stopWindowPolling() {
        guard let mode = windowPolling?.mode else { return }
        windowPolling = nil
        windowPoller?.stop()
        guard mode == .visible else { return }
        windowHeightFallback?.stop()
        runtime.resetOnScreenInventory()
    }
}
