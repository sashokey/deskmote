import AppKit
import Combine
import ApplicationServices
import CoreGraphics
import Foundation

@MainActor
final class InventoryProcesses {
    private let source: InventorySources

    init(source: InventorySources) {
        self.source = source
    }

    private(set) var apps: [pid_t: AppEntry] = [:]
    struct OwnerBinding {
        let process: ScanAdmissionDecision.ProcessIdentity
        let owner: ApplicationOwnerRead
        let origin: ApplicationOrigin
    }

    private(set) var ownerBindings: [pid_t: OwnerBinding] = [:]

    private(set) var appOrder: [pid_t] = []

    struct DestroyedWindow {
        let element: AXUIElement?
    }
    private(set) var destroyedWindows: [pid_t: [CGWindowID: DestroyedWindow]] = [:]


    private(set) var mutationGenerations: [pid_t: UInt64] = [:]

    func commitSeats(_ app: AppEntry) {
        apps[app.pid] = app
    }

    func updateSeat(pid: pid_t, id: CGWindowID, _ update: (inout WindowEntry) -> Void) {
        apps[pid]?.updateSeat(id, update)
    }

    func setHidden(_ hidden: Bool, pid: pid_t) {
        apps[pid]?.isHidden = hidden
    }

    func recordDestruction(pid: pid_t, id: CGWindowID, element: AXUIElement?) {
        destroyedWindows[pid, default: [:]][id] = DestroyedWindow(element: element)
    }

    func clearDestructions(pid: pid_t, ids: Set<CGWindowID>) {
        for id in ids { destroyedWindows[pid]?.removeValue(forKey: id) }
        if destroyedWindows[pid]?.isEmpty == true { destroyedWindows[pid] = nil }
    }

    func retainDestructions(pid: pid_t, matching keep: (CGWindowID) -> Bool) {
        guard let destroyed = destroyedWindows[pid] else { return }
        let retained = destroyed.filter { keep($0.key) }
        destroyedWindows[pid] = retained.isEmpty ? nil : retained
    }

    func register(_ app: AppEntry) {
        apps[app.pid] = app
        appOrder.append(app.pid)
    }

    func retire(_ pid: pid_t) {
        apps.removeValue(forKey: pid)
        destroyedWindows.removeValue(forKey: pid)
        ownerBindings.removeValue(forKey: pid)
        appOrder.removeAll { $0 == pid }
    }

    func invalidateReads(_ pid: pid_t) {
        mutationGenerations[pid, default: 0] &+= 1
    }

    func retireReads(_ pid: pid_t) { mutationGenerations.removeValue(forKey: pid) }

    func discardUntrackedOwner(_ pid: pid_t) {
        if apps[pid] == nil { ownerBindings.removeValue(forKey: pid) }
    }

    #if DESKMOTE_TEST
    func install(_ app: AppEntry) {
        var admitted = app
        if admitted.processGeneration == nil {
            admitted.processGeneration = processGeneration(processIdentity(pid: app.pid, bundleID: app.bundleIdentifier))
        }
        apps[app.pid] = admitted
        if !appOrder.contains(app.pid) { appOrder.append(app.pid) }
        invalidateReads(app.pid)
    }
    #endif

    func trackedApp(matching identity: ScanAdmissionDecision.ProcessIdentity) -> AppEntry? {
        guard let app = apps[identity.pid], let generation = app.processGeneration,
              generation == processGeneration(identity),
              ScanAdmissionDecision.ProcessIdentity.matches(probed: identity,
                  current: processIdentity(pid: app.pid, bundleID: app.bundleIdentifier)) else { return nil }
        return app
    }

    func processIdentity(pid: pid_t, bundleID: String?) -> ScanAdmissionDecision.ProcessIdentity {
        source.processProvider.identity(pid: pid, bundleID: bundleID)
    }

    func processGeneration(_ identity: ScanAdmissionDecision.ProcessIdentity) -> ProcessGeneration? {
        guard let seconds = identity.startTimeSec, let microseconds = identity.startTimeUsec else { return nil }
        return ProcessGeneration(timeval(tv_sec: Int(seconds), tv_usec: microseconds))
    }

    func rememberOwner(_ probe: ApplicationProbe) {
        guard apps[probe.pid] == nil else { return }
        if let owner = probe.owner, let origin = ApplicationOrigin(bundleURL: owner.application.bundleURL) {
            ownerBindings[probe.pid] = OwnerBinding(process: probe.identity, owner: owner, origin: origin)
        }
    }

    func applicationOwner(for pid: pid_t) -> ApplicationIdentity? {
        guard let binding = ownerBindings[pid],
              ScanAdmissionDecision.ProcessIdentity.matches(probed: binding.process,
                  current: processIdentity(pid: pid, bundleID: binding.process.bundleID)),
              ScanAdmissionDecision.ProcessIdentity.matches(probed: binding.owner.identity,
                  current: processIdentity(pid: binding.owner.identity.pid, bundleID: binding.owner.identity.bundleID)),
              let seconds = binding.owner.identity.startTimeSec, let microseconds = binding.owner.identity.startTimeUsec,
              let bundleID = binding.owner.application.bundleIdentifier else { return nil }
        return ApplicationIdentity(pid: binding.owner.identity.pid, bundleIdentifier: bundleID,
            origin: binding.origin,
            generation: ProcessGeneration(timeval(tv_sec: Int(seconds), tv_usec: microseconds)))
    }

    func reset() {
        apps.removeAll()
        appOrder.removeAll()
        destroyedWindows.removeAll()
        ownerBindings.removeAll()
        mutationGenerations.removeAll()
    }
}

@MainActor
final class InventoryEligibility {
    private let registry: InventoryProcesses
    private let source: InventorySources

    init(registry: InventoryProcesses, source: InventorySources) {
        self.registry = registry
        self.source = source
    }

    private let windowEligibility = AppTrackerWindowEligibility()

    #if DESKMOTE_TEST
    var admissionAppsForTesting: [NSRunningApplication]?
    var admissionApplicationForTesting: AppTrackerWindowEligibility.Application?
    #endif
    var runningApplications: [NSRunningApplication] {
        #if DESKMOTE_TEST
        if let admissionAppsForTesting { return admissionAppsForTesting }
        #endif
        return NSWorkspace.shared.runningApplications
    }

    func isEligible(
        _ snap: AXWindowSnapshot,
        application: AppTrackerWindowEligibility.Application,
        cgSnapshot: AppTrackerCGWindowSnapshot
    ) -> Bool {
        if !cgSnapshot.captureFailed, let id = snap.cgWindowID,
           let owner = cgSnapshot.ownerPIDByWindowID[id], owner != snap.pid {
            return false
        }
        let alpha = snap.cgWindowID.flatMap { cgSnapshot.alphaByWindowID[$0] }
        let isNativeRoot = snap.cgWindowID.map { cgSnapshot.isNormalRoot(windowID: $0, pid: snap.pid) } ?? false
        let previousSeat = snap.cgWindowID.flatMap { registry.apps[snap.pid]?.windowsByID[$0] }
            ?? (isNativeRoot ? registry.apps[snap.pid]?.windowsByID.values.first { $0.matchesAXElement(snap.element) } : nil)
        let matchesPreviousElement = previousSeat?.matchesAXElement(snap.element) == true
        let eligibilityTitle: String?
        if case .unread = snap.titleRead, matchesPreviousElement {
            eligibilityTitle = previousSeat?.title
        } else {
            eligibilityTitle = snap.title
        }
        let retainsUntitledAccessoryWindow = application.activationPolicy == .accessory && snap.title == nil
            && matchesPreviousElement
        return windowEligibility.isEligible(
            title: eligibilityTitle,
            role: snap.role,
            subrole: snap.subrole,
            bounds: snap.bounds,
            alpha: alpha,
            isMinimized: snap.isMinimized,
            isBelowNormalLayer: snap.cgWindowID.map {
                cgSnapshot.belowNormalLayerWindowIDs.contains($0)
            } ?? false,
            application: application, isModal: snap.isModal, isTopLevel: snap.isTopLevel,
            isNativeRoot: isNativeRoot,
            isFocusedWindow: snap.isFocusedWindow,
            isKnownWindow: matchesPreviousElement,
            retainsUntitledAccessoryWindow: retainsUntitledAccessoryWindow
        )
    }

    func eligibilityApplication(for app: AppEntry) -> AppTrackerWindowEligibility.Application {
        AppTrackerWindowEligibility.Application(
            bundleIdentifier: app.bundleIdentifier,
            appName: app.appName,
            activationPolicy: app.activationPolicy,
            executablePath: app.executablePath
        )
    }

    func eligibilityApplication(for app: NSRunningApplication) -> AppTrackerWindowEligibility.Application {
        #if DESKMOTE_TEST
        if admissionAppsForTesting?.contains(where: { $0.processIdentifier == app.processIdentifier }) == true,
           let admissionApplicationForTesting {
            return admissionApplicationForTesting
        }
        #endif
        return AppTrackerWindowEligibility.Application(
            bundleIdentifier: app.bundleIdentifier,
            appName: app.localizedName ?? app.bundleIdentifier ?? "\(app.processIdentifier)",
            activationPolicy: app.activationPolicy,
            executablePath: app.executableURL?.path,
            bundleURL: app.bundleURL
        )
    }

    func applicationForAdmission(pid: pid_t) -> NSRunningApplication? {
        #if DESKMOTE_TEST
        if let fixture = admissionAppsForTesting?.first(where: { $0.processIdentifier == pid }) {
            return fixture
        }
        #endif
        return NSRunningApplication(processIdentifier: pid)
    }

    func isTerminatedForAdmission(_ app: NSRunningApplication) -> Bool {
        #if DESKMOTE_TEST
        if admissionAppsForTesting?.contains(where: { $0.processIdentifier == app.processIdentifier }) == true {
            return !source.processProvider.isAlive(pid: app.processIdentifier)
        }
        #endif
        return app.isTerminated
    }

    func isWindowCandidate(_ app: NSRunningApplication) -> Bool {
        let application = eligibilityApplication(for: app)
        return application.canOwnTaskbarWindows || application.isEmbeddedHelper
    }

    func isWindowApplication(_ app: NSRunningApplication) -> Bool {
        let application = eligibilityApplication(for: app)
        return application.canOwnTaskbarWindows || application.isEmbeddedHelper && registry.applicationOwner(for: app.processIdentifier) != nil
    }

    nonisolated static func probeApplication(
        _ identity: ScanAdmissionDecision.ProcessIdentity, requiresOwner: Bool,
        owner: ApplicationOwnerRead?, reader: any AppTrackerWindowReading,
        timeout: TimeInterval?, cancellation: OperationCancellation
    ) -> ApplicationProbe {
        guard !cancellation.isCancelled else { return .init(identity: identity, result: .unread(.cannotComplete), owner: nil) }
        guard !requiresOwner || owner != nil else { return .init(identity: identity, result: .success([]), owner: nil) }
        guard !cancellation.isCancelled else { return .init(identity: identity, result: .unread(.cannotComplete), owner: nil) }
        let result = timeout.map { reader.inventoryWindows(forPID: identity.pid, messagingTimeout: $0, cancellation: cancellation) }
            ?? reader.windowReadResult(forPID: identity.pid)
        return .init(identity: identity, result: result, owner: owner)
    }
}
