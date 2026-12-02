import AppKit
import FinderSync

final class FinderSync: FIFinderSync {
    private let targetedURL: @Sendable () -> URL?
    private let submit: @Sendable (URL, FinderDirectoryIdentity) -> FinderFileCreationClient.Outcome
    private let requestQueue: DispatchQueue
    private let signalFailure: @Sendable () -> Void
    private static let defaultRequestQueue = DispatchQueue(label: "io.github.sashokey.deskmote.finder-sync.requests", qos: .userInitiated)

    override convenience init() {
        let extensionBundle = Bundle(for: FinderSync.self)
        self.init(
            targetedURL: { FIFinderSyncController.default().targetedURL() },
            submit: { FinderFileCreationClient.send(to: $0, identity: $1, in: extensionBundle) }
        )
        FIFinderSyncController.default().directoryURLs = [URL(fileURLWithPath: "/", isDirectory: true)]
    }

    init(targetedURL: @escaping @Sendable () -> URL?,
         submit: @escaping @Sendable (URL, FinderDirectoryIdentity) -> FinderFileCreationClient.Outcome,
         requestQueue: DispatchQueue = FinderSync.defaultRequestQueue,
         signalFailure: @escaping @Sendable () -> Void = { NSSound.beep() }) {
        self.targetedURL = targetedURL
        self.submit = submit
        self.requestQueue = requestQueue
        self.signalFailure = signalFailure
        super.init()
    }

    override func menu(for kind: FIMenuKind) -> NSMenu? {
        guard kind == .contextualMenuForContainer, targetedURL()?.isFileURL == true else {
            return nil
        }

        let item = NSMenuItem(title: FinderTextDocument.title,
                              action: #selector(createTextDocument(_:)), keyEquivalent: "")
        item.target = self
        let menu = NSMenu()
        menu.addItem(item)
        return menu
    }

    @objc nonisolated private func createTextDocument(_: NSMenuItem) {
        guard let directory = targetedURL(),
              directory.isFileURL,
              let identity = FinderDirectoryIdentity.capture(at: directory) else {
            signalFailure()
            return
        }

        requestQueue.async { [submit, signalFailure] in
            if submit(directory, identity) == .failed {
                signalFailure()
            }
        }
    }
}
