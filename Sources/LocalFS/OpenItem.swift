import Foundation
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The directory that holds an item, opened without following a symlink, and the item's name in it. Calls relative to
/// the directory stay in it when somebody replaces a part of the path meanwhile (`security.md` section 4.2). For the
/// root the directory is `/` and the name is `.`.
struct OpenItem: ~Copyable {
    let directory: Int32  // closed by deinit
    let path: VFSPath  // of the item, for errors

    init(_ path: VFSPath, method: ListingMethod) throws {
        directory = try openWithoutFollowing(path.parent ?? .root, method: method)
        self.path = path
    }

    deinit { close(directory) }

    borrowing func withName<T>(_ body: (UnsafePointer<CChar>) throws -> T) rethrows -> T {
        try ((path.components.last?.raw ?? Data(".".utf8)) + [0]).withUnsafeBytes {
            try body($0.baseAddress!.assumingMemoryBound(to: CChar.self))
        }
    }

    /// Makes a call relative to the directory that returns -1 and sets `errno` when it fails.
    @discardableResult
    borrowing func call<Result: FixedWidthInteger>(_ body: (Int32, UnsafePointer<CChar>) -> Result) throws -> Result {
        let (result, code) = withName { name in
            let result = body(directory, name)
            return (result, errno)
        }
        guard result != -1 else { throw posixError(code, path) }
        return result
    }

    /// Of the item itself, also when it is a symlink.
    borrowing func status() throws -> stat {
        var status = stat()
        try call { fstatat($0, $1, &status, AT_SYMLINK_NOFOLLOW) }
        return status
    }

    /// Runs `body` with a descriptor on the volume of the item, which for a mount point is not that of the directory.
    borrowing func withVolume<T>(_ body: (Int32) throws -> T) throws -> T {
        let item = try status()
        var parent = stat()
        try check(fstat(directory, &parent), path)
        guard item.st_dev != parent.st_dev, item.st_mode & S_IFMT == S_IFDIR else { return try body(directory) }
        let descriptor = try call { openat($0, $1, searchOnly) }
        defer { close(descriptor) }
        return try body(descriptor)
    }
}

extension LocalFS {
    /// Asks for the access, opens the item and runs `body`, all on a worker thread.
    @discardableResult
    func withItem<T: Sendable>(
        _ access: FileCoordination.Access, _ body: @escaping @Sendable (borrowing OpenItem) throws -> T
    ) async throws -> T {
        try await queue.run {
            try coordinated(access) { try body(openItem($0.paths[0])) }
        }
    }

    /// `withItem` for an access to two items, neither of them the root. Both parents are open before anything is done
    /// with either item.
    func withItems(
        _ access: FileCoordination.Access,
        _ body: @escaping @Sendable (borrowing OpenItem, borrowing OpenItem) throws -> Void
    ) async throws {
        guard !access.paths.contains(.root) else { throw VFSError.permissionDenied(.root) }
        try await queue.run {
            try coordinated(access) { granted in
                let (first, second) = (granted.paths[0], granted.paths[1])
                willBlock(first.parent ?? .root)
                willBlock(second.parent ?? .root)
                let firstItem = try OpenItem(first, method: listing)
                let secondItem = try OpenItem(second, method: listing)
                willBlock(first)
                willBlock(second)
                try body(firstItem, secondItem)
            }
        }
    }

    /// `willBlock` is called for the parent before it is opened, and then for the item.
    func openItem(_ path: VFSPath) throws -> OpenItem {
        willBlock(path.parent ?? .root)
        let item = try OpenItem(path, method: listing)
        willBlock(path)
        return item
    }
}

/// Opens a directory for calls relative to it, and refuses a symlink anywhere in the path. Only a link in `/` itself is
/// resolved, such as `/tmp` and `/var` on macOS, because only the system can change one.
private func openWithoutFollowing(_ directory: VFSPath, method: ListingMethod) throws -> Int32 {
    var location = directory
    if let first = directory.components.first {
        let top = try VFSPath(components: [first])
        var status = stat()
        if withFilePath(top, { lstat($0, &status) }) == 0, status.st_mode & S_IFMT == S_IFLNK {
            location = try VFSPath(components: resolved(top).components + directory.components.dropFirst())
        }
    }
    let (descriptor, code) = openPlainly(location, method: method)
    if descriptor != -1 { return descriptor }
    // Which of the two a symlink gives depends on the system and on the way of opening.
    if code == ELOOP || code == ENOTDIR { throw VFSError.notADirectory(directory) }
    throw posixError(code, directory)
}

/// The directories need to allow searching only, not reading.
#if canImport(Darwin)
    private let searchOnly = O_SEARCH | O_NOFOLLOW | O_CLOEXEC
#else
    // The number is O_PATH, which Glibc does not export to Swift.
    private let searchOnly = 0o10_000_000 | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
#endif

/// Returns -1 and the error when the path cannot be opened.
private func openPlainly(_ directory: VFSPath, method: ListingMethod) -> (descriptor: Int32, code: Int32) {
    #if canImport(Darwin)
        if method == .bulk {
            return withFilePath(directory) {
                let descriptor = open($0, O_SEARCH | O_NOFOLLOW_ANY | O_CLOEXEC)
                return (descriptor, errno)
            }
        }
    #endif
    var descriptor = open("/", searchOnly)
    var code = errno
    for name in directory.components where descriptor != -1 {
        let parent = descriptor
        (descriptor, code) = (name.raw + [0]).withUnsafeBytes {
            let next = openat(parent, $0.baseAddress!.assumingMemoryBound(to: CChar.self), searchOnly)
            return (next, errno)
        }
        close(parent)
    }
    return (descriptor, code)
}

/// The path without symlinks and in the letter case that is stored, or as given when it cannot be resolved.
package func resolved(_ path: VFSPath) -> VFSPath {
    guard let resolved = withFilePath(path, { realpath($0, nil) }) else { return path }
    defer { free(resolved) }
    return (try? vfsPath(Data(bytes: resolved, count: strlen(resolved)))) ?? path
}
