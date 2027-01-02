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
    /// Replace Folder would remove what is to be copied.
    static let replacedHoldsSource = execution(7, "The folder to be replaced contains the original")
    /// Replace Folder would remove what another item is writing.
    static let replacedIsInUse = execution(8, "Another transfer is writing to the folder to be replaced")

    /// The checksums or the bytes differ.
    static let copyDiffers = execution(9, "The copy failed verification")
    /// A journal says only that some have no item, not why.
    static let sourcesNotListed = execution(10, "Not every source was listed")

    /// The item that holds the new name has failed.
    static let blockedByEarlierFailure = execution(11, "Another item of the batch could not leave the name")
    /// Nothing of the batch is renamed.
    static let newNamesCollide = execution(12, "Two new names of the batch are one name here")

    /// The performer does not know sync, so it cannot tell what is excluded.
    static let syncUnknown = VFSError.unsupported(operation: "syncExecution")

    /// The written data is not what was read. It is written once more.
    var isMismatch: Bool { self == .copyHasWrongSize || self == .copyDiffers }

    /// Of the check before a move removes its source: the source has changed, or its copy is gone or has another size.
    var meansNoCopy: Bool {
        if case .notFound = self { return true }
        return self == .sourceChanged || self == .copyHasWrongSize
    }

    private static func execution(_ code: Int, _ message: String) -> VFSError {
        .other(domain: executionDomain, code: code, message: message)
    }

    /// An error of another type is a stop, or one of the queue.
    static func isInterruption(_ error: any Error) -> Bool { (error as? VFSError)?.isInterruption ?? true }
}

/// Short codes in `JobItem.warnings`.
enum ItemWarning {
    /// The copy of a moved item is complete, but the original is still there.
    static let sourceNotRemoved = "sourceNotRemoved"
    /// The replaced file is still there under its `.cfmold` name.
    static let replacedFileNotRemoved = "replacedFileNotRemoved"
    /// Skipped by "replace if newer", because the dates do not say which file is newer.
    static let dateUnclear = "dateUnclear"
    /// Skipped, because the source and the destination are one file.
    static let sameFile = "sameFile"
    /// Skipped, because the destination has no symbolic links.
    static let symlinkSkipped = "symlinkSkipped"
    /// The date, the permissions or the lock of the source could not be kept.
    static let attributesDropped = "attributesDropped"
    /// The file could get neither its new nor its old name, and has one that begins with `FileName.renamePrefix`.
    static let keptTemporaryName = "keptTemporaryName"
}

extension FileSystem {
    /// Nil if nothing is there.
    package func entryIfPresent(at path: VFSPath, followSymlinks: Bool = false) async throws -> Entry? {
        do { return try await stat(path, followSymlinks: followSymlinks) } catch VFSError.notFound { return nil }
    }

    /// Only what `isDirectory` says is removed: in S3 a file and a folder can have one name.
    package func removeIfPresent(_ path: VFSPath, isDirectory: Bool) async throws {
        do { try await remove(path, isDirectory: isDirectory) } catch VFSError.notFound {}
    }

    /// Only the failures: what is not there needs no removal.
    package func removeManyIfPresent(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await removeMany(paths).filter { if case .notFound = $0.value { false } else { true } }
    }
}
