import Darwin
import Foundation
import Security
import Synchronization

@objc protocol FinderFileCreationProtocol {
    func ready(withReply reply: @escaping @Sendable (Bool) -> Void)
    @objc(createTextDocumentIn:identity:withReply:)
    func createTextDocument(in path: String, identity: Data, withReply reply: @escaping @Sendable (Int) -> Void)
}

enum FinderTextDocument {
    static let title = "New Text Document"

    enum Status: Int {
        case failed = 0
        case created = 1
        case createdWithCleanupError = 2
    }
}

struct FinderDirectoryIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64

    init?(_ info: stat) {
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_ino != 0, info.st_birthtimespec.tv_sec > 0 else { return nil }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = Int64(info.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
    }

    static func capture(at directory: URL) -> Self? {
        unsafe directory.withUnsafeFileSystemRepresentation { path in
            guard let path = unsafe path else { return nil }
            var info = stat()
            guard unsafe stat(path, &info) == 0 else { return nil }
            return Self(info)
        }
    }
}

enum FinderFileCreationIPC {
    static let serviceName = "io.github.sashokey.deskmote.finder-sync.service"
    static let servicePath = "Contents/XPCServices/DeskMoteFinderService.xpc"

    static func destination(for path: String) -> URL? {
        let bytes = path.utf8
        guard bytes.first == 47, bytes.count <= 4096, !bytes.contains(0) else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func requirement(for bundleURL: URL) -> String? {
        let flags = SecCSFlags(rawValue: 0)
        var code: SecStaticCode?
        guard unsafe SecStaticCodeCreateWithPath(bundleURL as CFURL, flags, &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, flags, nil) == errSecSuccess else { return nil }

        var information: CFDictionary?
        guard unsafe SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
              let signature = (information as? [String: Any])?[kSecCodeInfoUnique as String] as? Data,
              !signature.isEmpty else { return nil }

        let digits = Array("0123456789abcdef".utf8)
        let fingerprint = String(decoding: signature.flatMap {
            [digits[Int($0 >> 4)], digits[Int($0 & 15)]]
        }, as: UTF8.self)
        return "cdhash H\"\(fingerprint)\""
    }
}

enum FinderFileCreationClient {
    enum Outcome: Sendable {
        case created
        case createdWithCleanupError
        case failed
        case unconfirmed
    }

    static func send(to directory: URL, identity: FinderDirectoryIdentity,
                     in extensionBundle: Bundle,
                     makeConnection: (String) -> NSXPCConnection = { NSXPCConnection(serviceName: $0) }) -> Outcome {
        let path = directory.path
        let host = directory.host()
        guard directory.isFileURL, host == nil || host == "" || host == "localhost",
              FinderFileCreationIPC.destination(for: path) != nil,
              let identityData = try? JSONEncoder().encode(identity) else { return .failed }
        let serviceURL = extensionBundle.bundleURL.appending(path: FinderFileCreationIPC.servicePath)
        guard let requirement = FinderFileCreationIPC.requirement(for: serviceURL) else {
            return .failed
        }

        let connection = makeConnection(FinderFileCreationIPC.serviceName)
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: FinderFileCreationProtocol.self)
        connection.activate()
        defer { connection.invalidate() }

        let readiness = request(on: connection, deadline: .now() + .seconds(4), decode: booleanOutcome) { service, reply in
            service.ready(withReply: reply)
        }
        guard readiness == .created else { return .failed }
        let deadline = DispatchTime.now() + .seconds(4)
        return request(on: connection, deadline: deadline, decode: textDocumentOutcome) { service, reply in
            service.createTextDocument(in: path, identity: identityData, withReply: reply)
        }
    }

    private static func booleanOutcome(_ value: Bool) -> Outcome {
        value ? .created : .failed
    }

    private static func textDocumentOutcome(_ value: Int) -> Outcome {
        switch FinderTextDocument.Status(rawValue: value) {
        case .created: .created
        case .createdWithCleanupError: .createdWithCleanupError
        case .failed: .failed
        case nil: .unconfirmed
        }
    }

    private static func request<Reply: Sendable>(
        on connection: NSXPCConnection,
        deadline: DispatchTime,
        decode: @escaping @Sendable (Reply) -> Outcome,
        _ invoke: (FinderFileCreationProtocol, @escaping @Sendable (Reply) -> Void) -> Void
    ) -> Outcome {
        awaitReply(deadline: deadline) { complete in
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in
                complete(.unconfirmed)
            }
            guard let service = proxy as? FinderFileCreationProtocol else {
                complete(.failed)
                return
            }
            invoke(service) { complete(decode($0)) }
        }
    }

    static func awaitReply(deadline: DispatchTime,
                           send: (@escaping @Sendable (Outcome) -> Void) -> Void) -> Outcome {
        let signal = DispatchSemaphore(value: 0)
        let result = Mutex<Outcome?>(nil)
        send { outcome in
            guard DispatchTime.now() <= deadline else { return }
            result.withLock { if $0 == nil { $0 = outcome } }
            signal.signal()
        }
        guard signal.wait(timeout: deadline) == .success else { return .unconfirmed }
        return result.withLock { $0 ?? .unconfirmed }
    }
}
