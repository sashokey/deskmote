import AppKit

@MainActor
final class AppsRunningObservation {
    private let applications: AppsRunningApplications
    private let observeWorkspace: Bool
    var acceptsChanges: () -> Bool = { false }
    var onChange: () -> Void = {}
    private(set) var runningApps: [AppsRunningApplications.RunningEntry] = []
    private var runningObservation: NSKeyValueObservation?
    private var frontmostObservation: NSKeyValueObservation?
    private var activationObservations: [(application: NSRunningApplication, token: NSKeyValueObservation)] = []

    init(applications: AppsRunningApplications, observeWorkspace: Bool) {
        self.applications = applications
        self.observeWorkspace = observeWorkspace
    }

    func capture() {
        runningApps = applications.entries()
    }

    func startObserving() {
        guard observeWorkspace else {
            refresh()
            return
        }
        runningObservation = NSWorkspace.shared.observe(\.runningApplications, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.observeApplicationPolicies() }
        }
        frontmostObservation = NSWorkspace.shared.observe(\.frontmostApplication, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        observeApplicationPolicies()
    }

    func refresh() {
        guard acceptsChanges() else { return }
        let entries = applications.entries()
        guard entries != runningApps else { return }
        runningApps = entries
        onChange()
    }

    private func observeApplicationPolicies() {
        guard runningObservation != nil else { return }
        stopObservingActivationPolicies()
        activationObservations = NSWorkspace.shared.runningApplications.map { app in
            let token = app.observe(\.activationPolicy, options: [.new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in self?.refresh() }
            }
            return (app, token)
        }
        refresh()
    }

    private func stopObservingActivationPolicies() {
        for observer in activationObservations { observer.token.invalidate() }
        activationObservations.removeAll()
    }

    func stopObserving() {
        stopObservingActivationPolicies()
        frontmostObservation?.invalidate()
        frontmostObservation = nil
        runningObservation?.invalidate()
        runningObservation = nil
    }
}
