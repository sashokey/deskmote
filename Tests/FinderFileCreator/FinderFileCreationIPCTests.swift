import Darwin
import Foundation
import Synchronization

@objc private protocol LegacyFinderFileCreationProtocol {
    func ready(withReply reply: @escaping @Sendable (Bool) -> Void)
    @objc(createFile:in:identity:withReply:)
    func createFile(_ type: Int, in path: String, identity: Data, withReply reply: @escaping @Sendable (Bool) -> Void)
}

@main
enum FinderFileCreationIPCTests {
    static func main() {
        do {
            try expect(FinderFileCreationClient.awaitReply(deadline: .now()) { _ in } == .unconfirmed,
                       "A missing XPC reply cannot confirm that creation failed")
            try expect(FinderFileCreationClient.awaitReply(deadline: .now()) { $0(.failed) } == .unconfirmed,
                       "A reply delivered after the deadline must leave the result unconfirmed")
            try expect(FinderFileCreationClient.awaitReply(deadline: .now() + .seconds(1)) { $0(.failed) } == .failed,
                       "A timely service rejection must still report failure")
            try testDestinationPathValidation()
            try testExactPeerRequirementsPrecedeActivation()
            let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            try testInvalidPeerNeverPerformsFileCreation(in: folder)
            try testLegacyZIPRequestLeavesDestinationUntouched(in: folder)
            try testAnonymousTextRequests(in: folder)
            print("Finder file creation XPC handler and anonymous client tests passed")
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func testDestinationPathValidation() throws {
        let atLimit = "/" + String(repeating: "é", count: 2047) + "x"
        try expect(FinderFileCreationIPC.destination(for: atLimit) != nil, "Accept exactly 4096 UTF-8 bytes")
        try expect(FinderFileCreationIPC.destination(for: atLimit + "x") == nil, "Reject 4097 UTF-8 bytes")
        try expect(FinderFileCreationIPC.destination(for: "relative") == nil, "Reject relative destination paths")
        try expect(FinderFileCreationIPC.destination(for: "/selected\0other") == nil, "Reject an embedded NUL")
    }

    private static func testExactPeerRequirementsPrecedeActivation() throws {
        try expect(FinderFileCreationIPC.serviceName == "io.github.sashokey.deskmote.finder-sync.service",
                   "The connection must address the signed production service")
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let extensionURL = directory.appending(path: "Fixture.appex")
        let serviceURL = extensionURL.appending(path: FinderFileCreationIPC.servicePath)
        defer { try? FileManager.default.removeItem(at: directory) }
        try createSignedFixture(at: serviceURL, identifier: FinderFileCreationIPC.serviceName)
        try createSignedFixture(at: extensionURL, identifier: "io.github.sashokey.deskmote.finder-sync")
        let serviceRequirement = try signingRequirement(at: serviceURL)
        let extensionRequirement = try signingRequirement(at: extensionURL)
        try expect(serviceRequirement != extensionRequirement, "The two peers must pin different code")

        let listener = NSXPCListener.anonymous()
        let connection = RecordingConnection(listenerEndpoint: listener.endpoint)
        guard let delegate = FinderFileCreationListener(extensionURL: extensionURL) else {
            throw Failure(description: "A signed extension must admit its exact peer")
        }
        try expect(delegate.listener(listener, shouldAcceptNewConnection: connection), "Configure the admitted peer")
        try expect(connection.events == [extensionRequirement, "activate"], "Pin the enclosing extension before activation")
        try expect(connection.exportedObject is FinderFileCreationHandler, "Export only the Finder file-creation handler")
        try expect(FinderFileCreationListener(extensionURL: directory) == nil, "An invalid enclosing signature cannot admit a peer")

        let client = RecordingConnection(listenerEndpoint: listener.endpoint)
        guard let extensionBundle = Bundle(url: extensionURL), let identity = FinderDirectoryIdentity.capture(at: directory) else {
            throw Failure(description: "The signed fixture must be usable as a bundle")
        }
        for address in ["https://example.invalid/folder", "file://example.invalid/folder"] {
            guard let destination = URL(string: address) else { throw Failure(description: "Build the URL fixture") }
            let outcome = FinderFileCreationClient.send(to: destination, identity: identity, in: extensionBundle) { _ in client }
            try expect(outcome == .failed && client.events.isEmpty,
                       "A non-local URL must be rejected before activation")
        }
        let outcome = FinderFileCreationClient.send(to: directory, identity: identity, in: extensionBundle) { name in
            if name == FinderFileCreationIPC.serviceName { client.events.append("service") }
            return client
        }
        try expect(outcome == .failed, "A peer that rejects readiness must stop the request")
        try expect(client.events == ["service", serviceRequirement, "activate", "request", "invalidate"],
                   "Pin the embedded service before activation and send no create request after rejection")
        try expect(client.refusingPeer.attemptedCreations.withLock { $0 } == 0, "A rejected peer received a create request")
    }

    private static func testInvalidPeerNeverPerformsFileCreation(in directory: URL) throws {
        guard let identity = FinderDirectoryIdentity.capture(at: directory) else {
            throw Failure(description: "Capture the test folder")
        }
        try expect(FinderFileCreationIPC.requirement(for: directory) == nil, "An unsigned peer must fail validation")
        try expect(FinderFileCreationClient.send(to: directory, identity: identity, in: .main) == .failed,
                   "A missing embedded service must fail closed")
        try expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
                   "A refused client must leave the directory empty")
    }

    private static func testLegacyZIPRequestLeavesDestinationUntouched(in root: URL) throws {
        let directory = try makeDirectory("Legacy", in: root)
        let identity = try JSONEncoder().encode(capture(directory))
        let listener = NSXPCListener.anonymous()
        let delegate = AnonymousListener { _ in FinderFileCreationHandler() }
        listener.delegate = delegate
        listener.activate()
        defer { listener.invalidate() }
        try withExtendedLifetime(delegate) {
            let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
            connection.remoteObjectInterface = NSXPCInterface(with: LegacyFinderFileCreationProtocol.self)
            connection.activate()
            defer { connection.invalidate() }

            let readiness = FinderFileCreationClient.awaitReply(deadline: .now() + .seconds(4)) { complete in
                let proxy = connection.remoteObjectProxyWithErrorHandler { _ in complete(.unconfirmed) }
                guard let peer = proxy as? LegacyFinderFileCreationProtocol else {
                    complete(.failed)
                    return
                }
                peer.ready { complete($0 ? .created : .failed) }
            }
            try expect(readiness == .created, "Readiness must establish the old client's connection to the service")

            let signal = DispatchSemaphore(value: 0)
            let response = Mutex<Result<Bool, NSError>?>(nil)
            let complete: @Sendable (Result<Bool, NSError>) -> Void = { result in
                response.withLock { $0 = result }
                signal.signal()
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { complete(.failure($0 as NSError)) }
            guard let peer = proxy as? LegacyFinderFileCreationProtocol else {
                throw Failure(description: "The old client must be able to issue the legacy request")
            }
            peer.createFile(1, in: directory.path, identity: identity) { complete(.success($0)) }
            try expect(signal.wait(timeout: .now() + .seconds(4)) == .success,
                       "The legacy request must receive a reply or an XPC error")
            let result = response.withLock { $0 }
            let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            try expect(files.isEmpty, "The legacy request returned \(String(describing: result)) and created \(files)")
            guard case .failure(let error) = result else {
                throw Failure(description: "The removed request must produce an XPC error, got \(String(describing: result))")
            }
            try expect(error.domain == NSCocoaErrorDomain, "The removed request must be rejected by XPC")
        }
    }

    private static func testAnonymousTextRequests(in root: URL) throws {
        let extensionURL = root.appending(path: "AnonymousFixture.appex")
        let serviceURL = extensionURL.appending(path: FinderFileCreationIPC.servicePath)
        try createSignedFixture(at: serviceURL, identifier: FinderFileCreationIPC.serviceName)
        try createSignedFixture(at: extensionURL, identifier: "io.github.sashokey.deskmote.finder-sync")
        guard let bundle = Bundle(url: extensionURL) else { throw Failure(description: "Load the signed service fixture") }

        let clean = try makeDirectory("Clean", in: root)
        let cleanIdentity = try capture(clean)
        let cleanOutcome = requestText(in: clean, identity: cleanIdentity, bundle: bundle) { _ in FinderFileCreationHandler() }
        try expect(cleanOutcome == .created, "An ordinary text request must report successful creation across XPC")
        try expectOnlyEmptyTextDocument(in: clean)

        let cleanup = try makeDirectory("Cleanup", in: root)
        let cleanupIdentity = try capture(cleanup)
        let cleanupCalls = Mutex(0)
        let cleanupOutcome = requestText(in: cleanup, identity: cleanupIdentity, bundle: bundle) { _ in
            FinderFileCreationHandler { descriptor in
                var info = stat()
                let isTextFile = fstat(descriptor, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
                let result = close(descriptor)
                guard isTextFile, result == 0 else { return result }
                let call = cleanupCalls.withLock { count in
                    count += 1
                    return count
                }
                guard call == 1 else { return result }
                errno = EEXIST
                return -1
            }
        }
        try expect(cleanupOutcome == .createdWithCleanupError, "The distinct cleanup outcome must survive the XPC reply")
        try expect(cleanupCalls.withLock { $0 } == 1, "A post-creation EEXIST must never retry")
        try expectOnlyEmptyTextDocument(in: cleanup)

        let selected = try makeDirectory("Selected", in: root)
        let staleIdentity = try capture(selected)
        let moved = root.appending(path: "Moved")
        try FileManager.default.moveItem(at: selected, to: moved)
        _ = try makeDirectory("Selected", in: root)
        let rejected = requestText(in: selected, identity: staleIdentity, bundle: bundle) { _ in FinderFileCreationHandler() }
        try expect(rejected == .failed, "A stale selection must return confirmed failure over XPC")
        for directory in [selected, moved] {
            try expect(FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty,
                       "A stale selection must leave both directories untouched")
        }

        let unknown = try makeDirectory("Unknown", in: root)
        let unknownIdentity = try capture(unknown)
        let unknownOutcome = requestText(in: unknown, identity: unknownIdentity, bundle: bundle) { _ in
            TextReplyPeer { _, _, reply in reply(.max) }
        }
        try expect(unknownOutcome == .unconfirmed, "An unrecognized scalar reply must leave completion unconfirmed")

        let lost = try makeDirectory("Lost", in: root)
        let lostIdentity = try capture(lost)
        let lostOutcome = requestText(in: lost, identity: lostIdentity, bundle: bundle) { connection in
            let handler = FinderFileCreationHandler()
            return TextReplyPeer { path, identity, _ in
                handler.createTextDocument(in: path, identity: identity) { _ in }
                connection.invalidate()
            }
        }
        try expect(lostOutcome == .unconfirmed, "Losing the connection after creation must leave completion unconfirmed")
        try expectOnlyEmptyTextDocument(in: lost)
    }

    private static func requestText(in directory: URL, identity: FinderDirectoryIdentity, bundle: Bundle,
                                    makePeer: @escaping (NSXPCConnection) -> any FinderFileCreationProtocol) -> FinderFileCreationClient.Outcome {
        let listener = NSXPCListener.anonymous()
        let delegate = AnonymousListener(makePeer: makePeer)
        listener.delegate = delegate
        listener.activate()
        defer { listener.invalidate() }
        return withExtendedLifetime(delegate) {
            FinderFileCreationClient.send(to: directory, identity: identity, in: bundle) { _ in
                AnonymousConnection(listenerEndpoint: listener.endpoint)
            }
        }
    }

    private static func makeDirectory(_ name: String, in root: URL) throws -> URL {
        let path = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        return path
    }

    private static func capture(_ directory: URL) throws -> FinderDirectoryIdentity {
        guard let identity = FinderDirectoryIdentity.capture(at: directory) else {
            throw Failure(description: "Capture the selected directory")
        }
        return identity
    }

    private static func expectOnlyEmptyTextDocument(in directory: URL) throws {
        let name = "New Text Document.txt"
        try expect(FileManager.default.contentsOfDirectory(atPath: directory.path) == [name],
                   "Exactly one text document must exist after the request")
        try expect(Data(contentsOf: directory.appending(path: name)).isEmpty, "The new document must be empty")
    }

    private final class AnonymousListener: NSObject, NSXPCListenerDelegate {
        let makePeer: (NSXPCConnection) -> any FinderFileCreationProtocol

        init(makePeer: @escaping (NSXPCConnection) -> any FinderFileCreationProtocol) {
            self.makePeer = makePeer
        }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: FinderFileCreationProtocol.self)
            connection.exportedObject = makePeer(connection)
            connection.activate()
            return true
        }
    }

    private final class AnonymousConnection: NSXPCConnection, @unchecked Sendable {
        override func setCodeSigningRequirement(_ requirement: String) {}
    }

    private final class TextReplyPeer: NSObject, FinderFileCreationProtocol {
        let sendReply: (String, Data, @escaping @Sendable (Int) -> Void) -> Void

        init(sendReply: @escaping (String, Data, @escaping @Sendable (Int) -> Void) -> Void) {
            self.sendReply = sendReply
        }

        func ready(withReply reply: @escaping @Sendable (Bool) -> Void) { reply(true) }

        func createTextDocument(in path: String, identity: Data, withReply reply: @escaping @Sendable (Int) -> Void) {
            sendReply(path, identity, reply)
        }
    }

    private final class RecordingConnection: NSXPCConnection, @unchecked Sendable {
        var events: [String] = []
        let refusingPeer = RefusingPeer()

        override func setCodeSigningRequirement(_ requirement: String) {
            events.append(requirement)
        }

        override func activate() {
            events.append("activate")
        }

        override func invalidate() {
            events.append("invalidate")
        }

        override func remoteObjectProxyWithErrorHandler(_ handler: @escaping (any Error) -> Void) -> Any {
            events.append("request")
            return refusingPeer
        }
    }

    private final class RefusingPeer: NSObject, FinderFileCreationProtocol, @unchecked Sendable {
        let attemptedCreations = Mutex(0)

        func ready(withReply reply: @escaping @Sendable (Bool) -> Void) { reply(false) }

        func createTextDocument(in path: String, identity: Data, withReply reply: @escaping @Sendable (Int) -> Void) {
            attemptedCreations.withLock { $0 += 1 }
            reply(0)
        }
    }

    private static func createSignedFixture(at path: URL, identifier: String) throws {
        let contents = path.appending(path: "Contents")
        let executables = contents.appending(path: "MacOS")
        try FileManager.default.createDirectory(at: executables, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: executables.appending(path: "Fixture"))
        let info = ["CFBundleIdentifier": identifier, "CFBundleExecutable": "Fixture", "CFBundlePackageType": "XPC!"]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appending(path: "Info.plist"))
        _ = try codesign(["--force", "--sign", "-", "--timestamp=none", path.path])
    }

    private static func signingRequirement(at path: URL) throws -> String {
        let details = try codesign(["--display", "--verbose=4", path.path])
        guard let record = details.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("CDHash=") }) else {
            throw Failure(description: "The signed test fixture must have a cdhash")
        }
        return "cdhash H\"\(record.dropFirst(7))\""
    }

    private static func codesign(_ arguments: [String]) throws -> String {
        let process = Process()
        let errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = arguments
        process.standardError = errors
        try process.run()
        let result = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        try expect(process.terminationStatus == 0, result)
        return result
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(description: message) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }
}
