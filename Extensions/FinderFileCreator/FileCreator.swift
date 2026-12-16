import Darwin
import Foundation

enum FileCreator {
    enum TextDocumentOutcome {
        case created(URL)
        case createdWithCleanupError(URL)
        case failed(any Error)
    }

    static func createTextDocument(in directory: URL, expectedDirectory: FinderDirectoryIdentity? = nil,
                                   closeDescriptor: (Int32) -> Int32 = { close($0) }) -> TextDocumentOutcome {
        let destination: Int32
        do {
            destination = try openDirectory(directory)
        } catch {
            return .failed(error)
        }

        do {
            try verifyOpenedDirectory(destination, expected: expectedDirectory)
            let (file, descriptor) = try publishTextDocument(in: directory, destination: destination,
                                                             expected: expectedDirectory)
            let fileClosed = closeDescriptor(descriptor) == 0
            let directoryClosed = closeDescriptor(destination) == 0
            guard fileClosed && directoryClosed else { return .createdWithCleanupError(file) }
            return .created(file)
        } catch {
            _ = closeDescriptor(destination)
            return .failed(error)
        }
    }

    private static func openDirectory(_ directory: URL) throws -> Int32 {
        unsafe try directory.withUnsafeFileSystemRepresentation { path in
            guard let path = unsafe path else { throw CocoaError(.fileWriteInvalidFileName) }
            let descriptor = unsafe open(path, O_SEARCH | O_CLOEXEC)
            guard descriptor >= 0 else { throw fileError() }
            return descriptor
        }
    }

    private static func verifyOpenedDirectory(_ descriptor: Int32, expected: FinderDirectoryIdentity?) throws {
        var info = stat()
        guard unsafe fstat(descriptor, &info) == 0 else { throw fileError() }
        if let expected, FinderDirectoryIdentity(info) != expected { throw POSIXError(.ESTALE) }
    }

    private static func verifyDestination(_ directory: URL, expected: FinderDirectoryIdentity?) throws {
        if let expected, FinderDirectoryIdentity.capture(at: directory) != expected { throw POSIXError(.ESTALE) }
    }

    private static func publishTextDocument(in directory: URL, destination: Int32,
                                            expected: FinderDirectoryIdentity?) throws -> (URL, Int32) {
        var number = 1

        while true {
            let suffix = number == 1 ? "" : " (\(number))"
            let name = "\(FinderTextDocument.title)\(suffix).txt"
            try verifyDestination(directory, expected: expected)

            let descriptor = unsafe openat(destination, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            if descriptor >= 0 {
                return (directory.appending(path: name, directoryHint: .notDirectory), descriptor)
            }

            let error = fileError()
            guard error.code == .EEXIST else { throw error }
            number += 1
        }
    }

    private static func fileError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
