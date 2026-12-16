import Foundation

final class FinderFileCreationHandler: NSObject, FinderFileCreationProtocol {
    private let closeTextDescriptor: @Sendable (Int32) -> Int32

    init(closeTextDescriptor: @escaping @Sendable (Int32) -> Int32 = { close($0) }) {
        self.closeTextDescriptor = closeTextDescriptor
    }

    func ready(withReply reply: @escaping @Sendable (Bool) -> Void) {
        reply(true)
    }

    func createTextDocument(in path: String, identity: Data, withReply reply: @escaping @Sendable (Int) -> Void) {
        guard let destination = Self.validatedDestination(path, identity: identity) else {
            reply(FinderTextDocument.Status.failed.rawValue)
            return
        }

        let outcome = FileCreator.createTextDocument(in: destination.directory, expectedDirectory: destination.identity,
                                                     closeDescriptor: closeTextDescriptor)
        let status: FinderTextDocument.Status = switch outcome {
        case .created: .created
        case .createdWithCleanupError: .createdWithCleanupError
        case .failed: .failed
        }
        reply(status.rawValue)
    }

    private static func validatedDestination(_ path: String, identity: Data) -> (directory: URL, identity: FinderDirectoryIdentity)? {
        guard let directory = FinderFileCreationIPC.destination(for: path),
              identity.count <= 256,
              let captured = try? JSONDecoder().decode(FinderDirectoryIdentity.self, from: identity) else { return nil }
        return (directory, captured)
    }
}

final class FinderFileCreationListener: NSObject, NSXPCListenerDelegate {
    private let peerRequirement: String

    init?(extensionURL: URL) {
        guard let requirement = FinderFileCreationIPC.requirement(for: extensionURL) else { return nil }
        peerRequirement = requirement
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.setCodeSigningRequirement(peerRequirement)
        connection.exportedInterface = NSXPCInterface(with: (any FinderFileCreationProtocol).self)
        connection.exportedObject = FinderFileCreationHandler()
        connection.activate()
        return true
    }
}
