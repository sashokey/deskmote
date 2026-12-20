import AppKit

@MainActor
struct AppsRunningApplications {
    private let runningApplicationSnapshot: () -> [NSRunningApplication]

    init(snapshot: @escaping () -> [NSRunningApplication]) {
        runningApplicationSnapshot = snapshot
    }

    struct RunningApplicationState {
        let pid: pid_t
        let bundleIdentifier: String?
        let url: URL?
        let policy: NSApplication.ActivationPolicy
        let isTerminated: Bool
        let isActive: Bool
    }

    struct RunningEntry: Equatable {
        let id: String
        let application: NSRunningApplication
        let bundleIdentifier: String?
        let url: URL?
        let name: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.name == rhs.name && lhs.url == rhs.url &&
                lhs.bundleIdentifier == rhs.bundleIdentifier && lhs.application.isEqual(rhs.application)
        }
    }

    #if DEBUG || DESKMOTE_TEST
    static func runningApplications<Application>(in snapshot: [Application],
                                                  state: (Application) -> RunningApplicationState) -> [Application] {
        identifiedRunningApplications(in: snapshot, state: state).map(\.application)
    }
    #endif

    private static func identifiedRunningApplications<Application>(
        in snapshot: [Application], state: (Application) -> RunningApplicationState
    ) -> [(id: String, application: Application, info: RunningApplicationState)] {
        var indices: [String: Int] = [:]
        var applications: [(id: String, application: Application, info: RunningApplicationState)] = []
        for application in snapshot {
            let info = state(application)
            guard info.pid > 0, info.policy == .regular, !info.isTerminated else { continue }
            let identity: String
            if let bundleID = nonEmptyAppValue(info.bundleIdentifier) {
                identity = "bundle:\(bundleID)"
            } else if let url = info.url, url.isFileURL {
                identity = "path:\(url.standardizedFileURL.resolvingSymlinksInPath().path)"
            } else {
                identity = "pid:\(info.pid)"
            }
            if let index = indices[identity] {
                if info.isActive, !applications[index].info.isActive {
                    applications[index] = (identity, application, info)
                }
            } else {
                indices[identity] = applications.count
                applications.append((identity, application, info))
            }
        }
        return applications
    }

    func entries() -> [RunningEntry] {
        Self.identifiedRunningApplications(in: runningApplicationSnapshot()) { application in
            .init(pid: application.processIdentifier, bundleIdentifier: application.bundleIdentifier,
                  url: application.bundleURL, policy: application.activationPolicy,
                  isTerminated: application.isTerminated, isActive: application.isActive)
        }.map { entry in
            let info = entry.info
            let name = entry.application.localizedName ?? info.bundleIdentifier ??
                info.url?.deletingPathExtension().lastPathComponent ?? String(info.pid)
            return RunningEntry(id: entry.id, application: entry.application, bundleIdentifier: info.bundleIdentifier,
                                url: info.url, name: name)
        }
    }

}

@MainActor
final class AppsIconQueue {
    private static let concurrentIconReads = 4
    private let readIcon: @MainActor (URL) async -> NSImage
    private let applicationIcons = NSCache<NSURL, NSImage>()
    private var iconCompletions: [URL: [(NSImage) -> Void]] = [:]
    private var queuedIconURLs: ArraySlice<URL> = []
    private var activeIconReads = 0

    init(readIcon: (@MainActor (URL) async -> NSImage)?) {
        self.readIcon = readIcon ?? { await Self.workspaceIcon(at: $0) }
        applicationIcons.countLimit = 256
    }

    func requestIcon(at url: URL, completion: @escaping (NSImage) -> Void) {
        if let icon = applicationIcons.object(forKey: url as NSURL) {
            completion(icon)
            return
        }
        if iconCompletions[url] != nil {
            iconCompletions[url]?.append(completion)
            return
        }
        iconCompletions[url] = [completion]
        queuedIconURLs.append(url)
        startNextIconRead()
    }

    private func startNextIconRead() {
        guard activeIconReads < Self.concurrentIconReads, let url = queuedIconURLs.popFirst() else { return }
        if queuedIconURLs.startIndex >= queuedIconURLs.count {
            queuedIconURLs = Array(queuedIconURLs)[...]
        }
        activeIconReads += 1
        let readIcon = self.readIcon
        Task { [weak self] in
            let icon = await readIcon(url)
            guard let self else { return }
            applicationIcons.setObject(icon, forKey: url as NSURL)
            let completions = iconCompletions.removeValue(forKey: url) ?? []
            activeIconReads -= 1
            for completion in completions { completion(icon) }
            startNextIconRead()
        }
    }

    @concurrent
    private nonisolated static func workspaceIcon(at url: URL) async -> sending NSImage {
        let source = NSWorkspace.shared.icon(forFile: url.path)
        let icon = source.copy() as? NSImage ?? source
        icon.size = CGSize(width: 64, height: 64)
        return icon
    }

}
