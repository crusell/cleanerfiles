import VFS

/// Failures of the execution that no case of `VFSError` describes. The app tells them apart by domain and code.
extension VFSError {
    package static let executionDomain = "TransferEngine"

    /// The item lacks its source or destination, or the session for it.
    static let itemIncomplete = execution(1, "The item has no source or no destination")
    /// Before a move could remove it, or before it was read.
    static let sourceChanged = execution(2, "The original has changed")
    static let copyHasWrongSize = execution(3, "The copy does not have the size of the original")
    static let copySizeUnknown = execution(4, "The size of the copy could not be read")
    static let linkTargetUnknown = execution(5, "The target of the symbolic link could not be read")
    static let copyHasWrongTarget = execution(6, "The copied symbolic link does not have the target of the original")

    private static func execution(_ code: Int, _ message: String) -> VFSError {
        .other(domain: executionDomain, code: code, message: message)
    }

    /// Says nothing about the file: a stop, or an error of the connection.
    static func isInterruption(_ error: any Error) -> Bool {
        guard let error = error as? VFSError else { return true }
        return error.isRetryable || error.concernsConnection
    }
}

/// Short codes in `JobItem.warnings`.
enum ItemWarning {
    /// The copy of a moved item is complete, but the original is still there.
    static let sourceNotRemoved = "sourceNotRemoved"
    /// The replaced file is still there under its `.cfmold` name.
    static let replacedFileNotRemoved = "replacedFileNotRemoved"
}

extension FileSystem {
    /// Does not follow a link. Nil if nothing is there.
    func entryIfPresent(at path: VFSPath) async throws -> Entry? {
        do { return try await stat(path, followSymlinks: false) } catch VFSError.notFound { return nil }
    }

    func removeIfPresent(_ path: VFSPath) async throws {
        do { try await remove(path) } catch VFSError.notFound {}
    }
}
