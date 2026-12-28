import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

extension LocalFS {
    public func createDirectory(_ path: VFSPath) async throws {
        try await withItem(.write(path, replacing: false)) { item in
            try item.call { mkdirat($0, $1, 0o777) }  // less the umask
        }
    }

    /// A symlink is removed itself, never its target. A locked item stays locked.
    public func remove(_ path: VFSPath) async throws {
        guard path != .root else { throw VFSError.permissionDenied(path) }
        try await withItem(.delete(path)) { item in
            let isDirectory = try item.status().st_mode & S_IFMT == S_IFDIR
            try item.call { unlinkat($0, $1, isDirectory ? AT_REMOVEDIR : 0) }
        }
    }

    /// There is no bulk removal here, but on a read-only volume this mutation too fails with `readOnly`. The first path
    /// decides, and a volume that cannot be asked counts as writable.
    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        if let first = paths.first {
            let parent = first.parent ?? .root
            let readOnly = try? await queue.run { try VolumeFacts(path: parent).readOnly }
            if readOnly == true { throw VFSError.readOnly }
        }
        throw VFSError.unsupported(operation: "removeMany")
    }

    /// The target text is stored unchanged, and nothing checks that it leads anywhere.
    public func createSymlink(at path: VFSPath, target: String) async throws {
        try await withItem(.write(path, replacing: false)) { item in
            // exFAT on macOS would accept a link, but `capabilities(at:)` says that it has none.
            guard try VolumeFacts(descriptor: item.directory, path: path).symlinks else {
                throw VFSError.unsupported(operation: "createSymlink")
            }
            // APFS would accept an empty target, and a NUL would cut the text short.
            guard !target.isEmpty, !target.utf8.contains(0) else { throw VFSError.nameInvalid(target) }
            try item.call { directory, name in target.withCString { symlinkat($0, directory, name) } }
        }
    }

    /// Between volumes this throws `unsupported`, which tells the engine to copy, verify and delete.
    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await withItems(.move(from, to: to)) { source, target in
            try renameItem(source, to: target, overwrite: overwrite)
        }
    }

    private func renameItem(_ source: borrowing OpenItem, to target: borrowing OpenItem, overwrite: Bool) throws {
        let (from, to) = (source.path, target.path)
        // Not the root, which `withItems` refuses.
        guard let fromName = from.components.last, let toName = to.components.last else {
            throw VFSError.permissionDenied(.root)
        }

        let sourceStatus = try source.status()
        let targetStatus = try target.statusIfPresent()
        var relation = RenameRelation.distinct
        if let targetStatus, isSameItem(sourceStatus, targetStatus) {
            relation = renameRelation(
                source: sourceStatus, target: targetStatus, sameDirectory: try isSameDirectory(source, target),
                from: fromName, to: toName,
                caseSensitive: try VolumeFacts(descriptor: source.directory, path: from).caseSensitive)
        }
        if relation == .hardLinks { throw VFSError.alreadyExists(to) }

        let code =
            relation == .sameName || overwrite
            ? replace(source, target) : try renameWithoutReplacing(source, target)
        switch code {
        case 0: return
        case EXDEV: throw VFSError.unsupported(operation: "rename across volumes")
        case EACCES, EPERM: throw posixError(code, targetStatus.map(isLocked) == true ? to : from)
        case ENOENT: throw posixError(code, from)
        case EINVAL: throw VFSError.nameInvalid(toName.display)  // a directory into itself, or as `posixError` says
        default: throw posixError(code, to)
        }
    }
}

extension OpenItem {
    fileprivate borrowing func statusIfPresent() throws -> stat? {
        do {
            return try status()
        } catch VFSError.notFound {
            return nil
        }
    }
}

/// Returns 0 or the error.
private func replace(_ source: borrowing OpenItem, _ target: borrowing OpenItem) -> Int32 {
    source.withName { from in
        target.withName { to in renameat(source.directory, from, target.directory, to) == 0 ? 0 : errno }
    }
}

/// Returns 0 or the error, which is `EEXIST` when the target exists.
private func renameWithoutReplacing(
    _ source: borrowing OpenItem, _ target: borrowing OpenItem
) throws -> Int32 {
    #if canImport(Darwin)
        let code = source.withName { from in
            target.withName { to in
                renameatx_np(source.directory, from, target.directory, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
        }
        if code != ENOTSUP { return code }
    #endif
    // exFAT and Linux. An item that another process makes between these two calls is replaced: nothing closes this gap
    // where the volume has no exclusive rename.
    if try target.statusIfPresent() != nil { return EEXIST }
    return replace(source, target)
}

func isLocked(_ status: stat) -> Bool {
    #if canImport(Darwin)
        status.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
    #else
        false
    #endif
}

func isSameItem(_ first: stat, _ second: stat) -> Bool {
    first.st_dev == second.st_dev && first.st_ino == second.st_ino
}

/// The numbers alone do not prove it, because some volumes repeat them, so the paths have to agree too.
private func isSameDirectory(_ first: borrowing OpenItem, _ second: borrowing OpenItem) throws -> Bool {
    var statuses = (stat(), stat())
    try check(fstat(first.directory, &statuses.0), first.path)
    try check(fstat(second.directory, &statuses.1), second.path)
    let parents = (first.path.parent ?? .root, second.path.parent ?? .root)
    return isSameItem(statuses.0, statuses.1)
        && (parents.0 == parents.1 || resolved(parents.0) == resolved(parents.1))
}

/// How the source and the target of a rename belong together.
enum RenameRelation {
    /// Two spellings of one name, so nothing is replaced.
    case sameName
    /// Two names of one file. `rename(2)` reports success for them and changes nothing.
    case hardLinks
    case distinct
}

/// Device and inode numbers come from the volume and are not trusted: some network and FUSE volumes report zero or
/// repeated ones. Items with equal numbers are therefore distinct unless their names or link counts say otherwise.
func renameRelation(
    source: stat, target: stat?, sameDirectory: Bool, from: FileName, to: FileName, caseSensitive: Bool
) -> RenameRelation {
    guard let target, isSameItem(source, target) else { return .distinct }
    if sameDirectory, isSameName(from, to, caseSensitive: caseSensitive) { return .sameName }
    let areFiles = [source, target].allSatisfy { $0.st_mode & S_IFMT != S_IFDIR && $0.st_nlink > 1 }
    return areFiles ? .hardLinks : .distinct
}

private func isSameName(_ first: FileName, _ second: FileName, caseSensitive: Bool) -> Bool {
    if first == second { return true }
    guard let first = String(validating: first.raw, as: UTF8.self),
        let second = String(validating: second.raw, as: UTF8.self)
    else { return false }
    // Strings are equal in every Unicode normalisation.
    if first == second { return true }
    return !caseSensitive
        && first.folding(options: .caseInsensitive, locale: nil)
            == second.folding(options: .caseInsensitive, locale: nil)
}
