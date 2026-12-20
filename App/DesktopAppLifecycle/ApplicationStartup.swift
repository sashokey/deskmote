import AppKit
import Darwin

@MainActor
enum InstallationCheck {
    static func report(_ modules: [DeskMoteModuleToggle]) {
        let bundle = Bundle.main
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
              let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              let revision = bundle.object(forInfoDictionaryKey: "DeskMoteSourceRevision") as? String,
              bundle.url(forResource: "AppIcon", withExtension: "icns") != nil,
              !NSApp.windows.contains(where: \.isVisible),
              modules.allSatisfy({ !$0.isRunning && !$0.title.isEmpty }) else { exit(EXIT_FAILURE) }
        print(version, build, revision, modules.count)
        exit(EXIT_SUCCESS)
    }
}

@MainActor
enum PreviousInstances {
    static func retire() -> (@MainActor @Sendable () async -> Bool)? {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let origin = ApplicationOrigin(bundleURL: Bundle.main.bundleURL) else { return nil }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated
                && ApplicationOrigin(bundleURL: $0.bundleURL) == origin }
        guard !others.isEmpty else { return nil }
        guard let myStart = ProcessLiveness.startTime(pid: myPID) else { return { false } }

        let myRank = (myStart.tv_sec, myStart.tv_usec, myPID)
        var earlier: [(NSRunningApplication, ProcessGeneration)] = []
        for app in others {
            let pid = app.processIdentifier
            guard let start = ProcessLiveness.startTime(pid: pid) else {
                if ProcessLiveness.isAlive(pid: pid) { return { false } }
                continue
            }
            if (start.tv_sec, start.tv_usec, pid) < myRank {
                earlier.append((app, ProcessGeneration(start)))
            }
        }
        guard !earlier.isEmpty else { return nil }

        let predecessors = earlier
        return {
            guard !Task.isCancelled else { return false }
            let deadline = ContinuousClock.now + .seconds(10)
            for (app, expected) in predecessors {
                guard !app.isTerminated,
                      ProcessLiveness.startTime(pid: app.processIdentifier).map(ProcessGeneration.init) == expected,
                      ApplicationOrigin(bundleURL: app.bundleURL) == origin else { continue }
                _ = app.terminate()
            }

            while predecessors.contains(where: { app, expected in
                guard !app.isTerminated else { return false }
                let pid = app.processIdentifier
                guard let current = ProcessLiveness.startTime(pid: pid) else {
                    return ProcessLiveness.isAlive(pid: pid)
                }
                return ProcessGeneration(current) == expected
            }) {
                guard !Task.isCancelled, ContinuousClock.now < deadline else { return false }
                try? await Task.sleep(for: .milliseconds(100))
            }
            return !Task.isCancelled
        }
    }
}

@MainActor
final class ApplicationStartup {
    private var startupTask: Task<Void, Never>?
    private(set) var installLocation: AppInstallLocation = .other

    func begin(in environment: ApplicationEnvironment, proceed: @escaping (AppInstallLocation) -> Void,
               terminate: @escaping () -> Void) {
        let permissionService = environment.permissionService
        environment.resetAppearance()

        let location = AppInstallLocation(
            bundleURL: environment.bundleURL,
            isReadOnlyVolume: { [permissionService] in permissionService.isReadOnlyVolume($0) }
        )
        installLocation = location
        guard !location.isTransient, let waitForExit = environment.retirePreviousInstances() else {
            proceed(location)
            return
        }
        startupTask = Task { @MainActor [weak self] in
            let ready = await waitForExit()
            guard !Task.isCancelled, let self else { return }
            self.startupTask = nil
            if ready {
                proceed(location)
            } else {
                terminate()
            }
        }
    }

    func cancel() {
        startupTask?.cancel()
        startupTask = nil
    }
}
