import AppKit
import Darwin
import Foundation
import Synchronization

@main
enum FileCreatorTests {
    static func main() async {
        do {
            try testCreatesEmptyTextDocument()
            try testTextCleanupFailuresRetainCreatedFile()
            try testDirectoryCleanupFailureRetainsCreatedFile()
            try testLeavesAnExistingFileUntouched()
            try testSkipsOccupiedNames()
            try testConcurrentCreation()
            try testFailsOutsideAnExistingDirectory()
            try testTextRejectsAReplacedDestination()
            try testTextCanBeCreatedWhenOnlyFilesMayBeAdded()
            try testTextInheritsDestinationACL()
            try testTextCanBeCreatedWhenOnlySubdirectoriesInheritTheRestriction()
            try testTextInheritsDeletionRestriction()
            try testFinderMenuOffersOnlyNewTextDocument()
            try testFinderMenuRequiresAFileContainer()
            try await Task.detached { try testFinderActionUsesCurrentTarget() }.value
            try await Task.detached { try testFinderSignalsOnlyConfirmedFailuresWithoutRetrying() }.value
            print("16 tests passed")
        } catch {
            FileHandle.standardError.write(Data("\(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func testFinderMenuOffersOnlyNewTextDocument() throws {
        let failureSignals = Mutex(0)
        let finder = FinderSync(
            targetedURL: { URL(fileURLWithPath: "/tmp", isDirectory: true) },
            submit: { _, _ in .failed },
            signalFailure: { failureSignals.withLock { $0 += 1 } }
        )
        guard let menu = finder.menu(for: .contextualMenuForContainer) else {
            throw Failure("Finder must receive the menu")
        }
        let items = menu.items
        try expect(items.map(\.title) == ["New Text Document"],
                   "Finder must show exactly New Text Document, found \(items.map(\.title))")
        try expect(items.allSatisfy { $0.isEnabled && $0.action != nil && $0.submenu == nil },
                   "The creation command must be directly actionable")
        try expect(failureSignals.withLock { $0 } == 0, "Opening the Finder menu must be silent")
    }

    private static func testFinderMenuRequiresAFileContainer() throws {
        let target = Mutex<URL?>(URL(fileURLWithPath: "/tmp", isDirectory: true))
        let failureSignals = Mutex(0)
        let finder = FinderSync(targetedURL: { target.withLock { $0 } }, submit: { _, _ in .failed },
                                signalFailure: { failureSignals.withLock { $0 += 1 } })
        try expect(finder.menu(for: .contextualMenuForItems) == nil, "Selected items must have no creation menu")
        try expect(finder.menu(for: .contextualMenuForSidebar) == nil, "Sidebar items must have no creation menu")
        try expect(finder.menu(for: .toolbarItemMenu) == nil, "The toolbar must have no creation menu")

        target.withLock { $0 = URL(string: "https://example.invalid/folder") }
        try expect(finder.menu(for: .contextualMenuForContainer) == nil, "A non-file URL must have no creation menu")
        target.withLock { $0 = nil }
        try expect(finder.menu(for: .contextualMenuForContainer) == nil, "A missing target must have no creation menu")
        try expect(failureSignals.withLock { $0 } == 0, "Unavailable menus must be silent")
    }

    private static func testFinderActionUsesCurrentTarget() throws {
        try expect(!Thread.isMainThread, "Finder action must run on a worker thread")
        try inTemporaryDirectory { menuTarget in
            try inTemporaryDirectory { actionTarget in
                let target = Mutex(menuTarget)
                let request = Mutex<(directory: URL, identity: FinderDirectoryIdentity, asynchronous: Bool)?>(nil)
                let actionReturned = DispatchSemaphore(value: 0)
                let requestSubmitted = DispatchSemaphore(value: 0)
                let queue = DispatchQueue(label: "Finder action test")
                let failureSignals = Mutex(0)
                let finder = FinderSync(
                    targetedURL: { target.withLock { $0 } },
                    submit: { directory, identity in
                        let asynchronous = actionReturned.wait(timeout: .now() + .seconds(1)) == .success
                        request.withLock { $0 = (directory, identity, asynchronous) }
                        requestSubmitted.signal()
                        return .created
                    },
                    requestQueue: queue,
                    signalFailure: { failureSignals.withLock { $0 += 1 } }
                )
                guard let item = finder.menu(for: .contextualMenuForContainer)?.item(withTitle: "New Text Document"),
                      let action = item.action else {
                    throw Failure("Finder menu did not provide a text document action")
                }

                target.withLock { $0 = actionTarget }
                _ = unsafe finder.perform(action, with: item)
                target.withLock { $0 = menuTarget }
                actionReturned.signal()

                try expect(requestSubmitted.wait(timeout: .now() + .seconds(2)) == .success,
                           "Finder must submit the chosen command")
                queue.sync {}
                try expect(failureSignals.withLock { $0 } == 0, "Successful creation must be silent")
                let sent = request.withLock { $0 }
                try expect(sent?.directory == actionTarget && sent?.identity == FinderDirectoryIdentity.capture(at: actionTarget),
                           "Finder must submit the current target and its identity")
                try expect(sent?.asynchronous == true, "Finder must return before XPC completes")
                try expect(FileManager.default.contentsOfDirectory(atPath: actionTarget.path).isEmpty,
                           "Finder Sync must leave file creation to the broker")
            }
        }
    }

    private static func testCreatesEmptyTextDocument() throws {
        try inTemporaryDirectory { directory in
            guard case .created(let file) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("Ordinary text creation must report success")
            }
            try expect(file == directory.appending(path: "New Text Document.txt"), "First filename")
            try expect(Data(contentsOf: file).isEmpty, "New document must be empty")
        }
    }

    private static func readFileStatus(_ descriptor: Int32, into status: inout stat) -> Bool {
        unsafe fstat(descriptor, &status) == 0
    }

    private static func testTextCleanupFailuresRetainCreatedFile() throws {
        for cleanupError in [EIO, EEXIST] {
            try inTemporaryDirectory { directory in
                let expected = directory.appending(path: "New Text Document.txt")
                var cleanupCalls = 0
                var fileExistedAtCleanup = false
                let outcome = FileCreator.createTextDocument(in: directory) { descriptor in
                    var info = stat()
                    let isTextFile = readFileStatus(descriptor, into: &info) && info.st_mode & S_IFMT == S_IFREG
                    let result = close(descriptor)
                    guard isTextFile else { return result }
                    cleanupCalls += 1
                    guard cleanupCalls == 1, result == 0 else { return result }
                    fileExistedAtCleanup = FileManager.default.fileExists(atPath: expected.path)
                    errno = cleanupError
                    return -1
                }
                try expect(fileExistedAtCleanup, "Cleanup must follow real exclusive text creation")
                try expect(cleanupCalls == 1, "A cleanup error must not trigger another creation: \(cleanupError)")
                try expect(FileManager.default.contentsOfDirectory(atPath: directory.path) == [expected.lastPathComponent],
                           "A cleanup error must leave exactly one file: \(cleanupError)")
                try expect(Data(contentsOf: expected).isEmpty, "The created text document must remain empty")
                guard case .createdWithCleanupError(let file) = outcome else {
                    throw Failure("Cleanup after publication must report a created file: \(cleanupError)")
                }
                try expect(file == expected, "Report the file that was published before cleanup failed")
            }
        }
    }

    private static func testDirectoryCleanupFailureRetainsCreatedFile() throws {
        try inTemporaryDirectory { directory in
            var closedFile = false
            var directoryCleanupFailed = false
            let outcome = FileCreator.createTextDocument(in: directory) { descriptor in
                var info = stat()
                let isDirectory = readFileStatus(descriptor, into: &info) && info.st_mode & S_IFMT == S_IFDIR
                let result = close(descriptor)
                guard result == 0 else { return result }
                guard isDirectory else {
                    closedFile = true
                    return result
                }
                directoryCleanupFailed = true
                errno = EIO
                return -1
            }
            let expected = directory.appending(path: "New Text Document.txt")
            guard case .createdWithCleanupError(let file) = outcome else {
                throw Failure("A destination close error after publication must report a created file")
            }
            try expect(closedFile && directoryCleanupFailed, "The operation must close both of its descriptors")
            try expect(file == expected && Data(contentsOf: file).isEmpty, "The new document must remain present and empty")
        }
    }

    private static func testLeavesAnExistingFileUntouched() throws {
        try inTemporaryDirectory { directory in
            let existing = directory.appending(path: "New Text Document.txt")
            let original = Data("keep this".utf8)
            try original.write(to: existing)

            guard case .created(let file) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("An occupied name must retry exclusive creation with the next name")
            }
            try expect(file.lastPathComponent == "New Text Document (2).txt", "Second filename")
            try expect(Data(contentsOf: existing) == original, "Existing document was changed")
            try expect(Data(contentsOf: file).isEmpty, "Second document must be empty")
        }
    }

    private static func testSkipsOccupiedNames() throws {
        try inTemporaryDirectory { directory in
            let occupied = directory.appending(path: "New Text Document.txt")
            let link = directory.appending(path: "New Text Document (2).txt")
            try FileManager.default.createDirectory(at: occupied, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory.appending(path: "missing"))

            guard case .created(let file) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("An occupied directory or symbolic link must trigger name retry")
            }
            try expect(file.lastPathComponent == "New Text Document (3).txt", "Directories and dangling links occupy names")
            try expect(!FileManager.default.fileExists(atPath: directory.appending(path: "missing").path), "Symlink target was created")
        }
    }

    private static func testConcurrentCreation() throws {
        try inTemporaryDirectory { directory in
            DispatchQueue.concurrentPerform(iterations: 12) { _ in
                _ = FileCreator.createTextDocument(in: directory)
            }

            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            let expected = ["New Text Document.txt"] + (2...12).map { "New Text Document (\($0)).txt" }
            try expect(Set(names) == Set(expected), "Concurrent requests must each create a unique file")
        }
    }

    private static func testFailsOutsideAnExistingDirectory() throws {
        try inTemporaryDirectory { directory in
            var cleanupRan = false
            let outcome = FileCreator.createTextDocument(in: directory.appending(path: "missing")) { descriptor in
                cleanupRan = true
                return close(descriptor)
            }
            guard case .failed(let underlyingError) = outcome else {
                throw Failure("Creation without a destination must report a confirmed failure")
            }
            let error = underlyingError as NSError
            try expect(
                (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileNoSuchFile.rawValue) ||
                (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)),
                "A missing destination must report a missing file error"
            )
            try expect(!cleanupRan, "A pre-creation failure must skip file cleanup")
            try expect(FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty, "Unexpected files after failed creation")
        }
    }

    private static func testTextRejectsAReplacedDestination() throws {
        try inTemporaryDirectory { root in
            let directory = try fixtureDirectory("Selected", in: root)
            let moved = root.appending(path: "Moved")
            guard let identity = FinderDirectoryIdentity.capture(at: directory) else {
                throw Failure("Could not capture the selected directory")
            }
            try FileManager.default.moveItem(at: directory, to: moved)
            _ = try fixtureDirectory("Selected", in: root)
            guard case .failed(let error as POSIXError) = FileCreator.createTextDocument(in: directory, expectedDirectory: identity) else {
                throw Failure("A stale directory must report a confirmed failure")
            }
            try expect(error.code == .ESTALE, "A replaced directory must fail its identity check")
            for path in [directory, moved] {
                try expect(FileManager.default.contentsOfDirectory(atPath: path.path).isEmpty,
                           "A stale selection must leave both directories untouched")
            }
        }
    }

    private static func testFinderSignalsOnlyConfirmedFailuresWithoutRetrying() throws {
        let outcomes: [(FinderFileCreationClient.Outcome, Int)] = [
            (.created, 0), (.createdWithCleanupError, 0), (.failed, 1), (.unconfirmed, 0)
        ]
        try inTemporaryDirectory { directory in
            for (outcome, expectedSignals) in outcomes {
                let queue = DispatchQueue(label: "Finder file creation test")
                let submissions = Mutex(0)
                let failureSignals = Mutex(0)
                let finder = FinderSync(
                    targetedURL: { directory },
                    submit: { _, _ in
                        submissions.withLock { $0 += 1 }
                        return outcome
                    },
                    requestQueue: queue,
                    signalFailure: { failureSignals.withLock { $0 += 1 } }
                )
                guard let item = finder.menu(for: .contextualMenuForContainer)?.item(withTitle: "New Text Document"),
                      let action = item.action else {
                    throw Failure("Finder menu did not provide a text document action")
                }
                _ = unsafe finder.perform(action, with: item)
                queue.sync {}
                queue.sync {}
                try expect(submissions.withLock { $0 } == 1, "Finder must submit once for \(outcome)")
                try expect(failureSignals.withLock { $0 } == expectedSignals, "Wrong failure feedback for \(outcome)")
            }
        }
    }

    private static func testTextCanBeCreatedWhenOnlyFilesMayBeAdded() throws {
        try inTemporaryDirectory { directory in
            try changeFixtureACL(["+a", "everyone deny add_subdirectory"], at: directory)
            guard case .created(let text) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("A restriction on adding subdirectories must allow text document creation")
            }
            try expect(Data(contentsOf: text).isEmpty, "The new document must be empty")
        }
    }

    private static func testTextInheritsDestinationACL() throws {
        try inTemporaryDirectory { directory in
            try changeFixtureACL(["+a", "everyone allow read,file_inherit,only_inherit,limit_inherit"], at: directory)
            guard case .created(let text) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("The destination ACL must allow text document creation")
            }
            let permissions = try aclText(text)
            try expect(permissions.contains("inherited") && permissions.contains("read"),
                       "The text document must inherit the destination's read permission")
        }
    }

    private static func testTextCanBeCreatedWhenOnlySubdirectoriesInheritTheRestriction() throws {
        try inTemporaryDirectory { directory in
            try changeFixtureACL(["+a", "everyone deny add_file,directory_inherit,only_inherit"], at: directory)
            guard case .created(let text) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("A restriction inherited only by subdirectories must allow text document creation")
            }
            try expect(Data(contentsOf: text).isEmpty, "The new document must be empty")
        }
    }

    private static func testTextInheritsDeletionRestriction() throws {
        try inTemporaryDirectory { directory in
            defer { try? changeFixtureACL(["-RN"], at: directory) }
            try changeFixtureACL(["+a", "everyone deny delete,file_inherit,only_inherit"], at: directory)
            guard case .created(let text) = FileCreator.createTextDocument(in: directory) else {
                throw Failure("The inherited deletion restriction must allow text document creation")
            }
            let permissions = try aclText(text)
            try expect(permissions.contains("inherited") && permissions.contains("deny") && permissions.contains("delete"),
                       "The text document must inherit the destination's deletion restriction")
        }
    }

    private static func aclText(_ file: URL) throws -> String {
        guard let acl = unsafe acl_get_file(file.path, ACL_TYPE_EXTENDED) else { throw Failure("Could not read file ACL") }
        defer { unsafe acl_free(UnsafeMutableRawPointer(acl)) }
        guard let text = unsafe acl_to_text(acl, nil) else { throw Failure("Could not format file ACL") }
        defer { unsafe acl_free(text) }
        return unsafe String(cString: text)
    }

    private static func fixtureDirectory(_ name: String, in parent: URL) throws -> URL {
        let directory = parent.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private static func changeFixtureACL(_ arguments: [String], at directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/chmod")
        process.arguments = arguments + [directory.path]
        try process.run()
        process.waitUntilExit()
        try expect(process.terminationStatus == 0, "Could not change the fixture ACL")
    }

    private static func inTemporaryDirectory(_ test: (URL) throws -> Void) throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: directory) }
        try test(directory)
    }

    private static func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw Failure(message) }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String

        init(_ description: String) {
            self.description = description
        }
    }
}
