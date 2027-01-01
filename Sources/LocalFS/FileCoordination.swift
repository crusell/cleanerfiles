import Foundation
import Synchronization
import VFS

/// Access to items that a File Provider such as iCloud Drive manages, agreed with the provider and with other
/// programs (`local-files.md` section 5.1). Tests replace it by a double.
struct FileCoordination: Sendable {
    enum Access: Sendable, Equatable {
        case read(VFSPath)
        /// `replacing` when the whole content goes, as opposed to an update or a new item.
        case write(VFSPath, replacing: Bool)
        /// Of attributes that do not belong to the content. The modification date does.
        case writeMetadata(VFSPath)
        case delete(VFSPath)
        case move(VFSPath, to: VFSPath)
        /// Reads the first item and writes a new second one.
        case copy(VFSPath, to: VFSPath)

        /// The item, and for a move or a copy then the target.
        var paths: [VFSPath] {
            switch self {
            case .read(let path), .write(let path, _), .writeMetadata(let path), .delete(let path): [path]
            case .move(let source, let target), .copy(let source, let target): [source, target]
            }
        }

        /// The same access to the item at another path.
        func moved(to path: VFSPath) -> Access {
            switch self {
            case .read: .read(path)
            case .write(_, let replacing): .write(path, replacing: replacing)
            case .writeMetadata: .writeMetadata(path)
            case .delete: .delete(path)
            case .move(_, let target): .move(path, to: target)
            case .copy(_, let target): .copy(path, to: target)
            }
        }
    }

    /// Whether a File Provider manages the place of any of the paths.
    var isNeeded: @Sendable ([VFSPath]) -> Bool
    /// Waits on the calling thread until access is granted, and calls the accessor once with the paths to use. They
    /// differ from the requested ones when an item was moved during the wait. Throws the accessor's error unchanged.
    var coordinate: @Sendable (Access, (Access) throws -> Void) throws -> Void

    static let none = FileCoordination(isNeeded: { _ in false }, coordinate: { try $1($0) })

    static var platform: FileCoordination {
        #if canImport(Darwin)
            system
        #else
            none
        #endif
    }
}

extension LocalFS {
    /// Also a move to or from the held place waits for nothing: its other end is the temporary file beside it.
    private func needsCoordination(_ access: FileCoordination.Access) -> Bool {
        if let held = heldPlace?.components, access.paths.contains(where: { $0.components.starts(with: held) }) {
            return false
        }
        return coordination.isNeeded(access.paths)
    }

    /// For a change that is complete when `body` returns. Call on a worker thread, which waits for the access.
    func coordinated<T>(
        _ access: FileCoordination.Access, _ body: (FileCoordination.Access) throws -> T
    ) throws -> T {
        guard needsCoordination(access) else { return try body(access) }
        var result: T?
        try coordination.coordinate(access) { result = try body($0) }
        return result!  // `coordinate` has called the accessor, or has thrown
    }

    /// For opening a file, whose access lasts until the result of `open` releases it. When `open` throws, the access is
    /// released here. Call on a worker thread, which waits for the access and then runs `open`.
    func holdingAccess<T>(
        _ access: FileCoordination.Access, _ open: (VFSPath, HeldAccess?) throws -> T
    ) throws -> T {
        guard needsCoordination(access) else { return try open(access.paths[0], nil) }
        let held = HeldAccess()
        let granted = try held.wait(for: access, from: coordination)
        do {
            return try open(granted.paths[0], held)
        } catch {
            held.release()
            throw error
        }
    }
}

/// An access that outlasts the call which asked for it. A coordinator grants access only while its block runs, so a
/// thread of its own stays in that block until the release. It does nothing else: the file is used on `LocalFS.queue`.
final class HeldAccess: Sendable {
    private let answer = Mutex<Result<FileCoordination.Access, any Error>?>(nil)
    private let answered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    /// Throws the error of the coordinator, and then nothing is held.
    fileprivate func wait(
        for access: FileCoordination.Access, from coordination: FileCoordination
    ) throws -> FileCoordination.Access {
        Thread.detachNewThread { [self] in
            do {
                try coordination.coordinate(access) { granted in
                    give(.success(granted))
                    released.wait()
                }
            } catch {
                give(.failure(error))
            }
        }
        answered.wait()
        return try answer.withLock { $0! }.get()
    }

    private func give(_ result: Result<FileCoordination.Access, any Error>) {
        answer.withLock { $0 = result }
        answered.signal()
    }

    /// Call when the file is closed. Only the first call has an effect.
    func release() { released.signal() }
}

#if canImport(Darwin)
    extension FileCoordination {
        static let system = FileCoordination(
            isNeeded: { isManagedByFileProvider($0, home: home) }, coordinate: coordinateWithSystem)
    }

    /// A provider manages whole folders, so the folder of an item answers for it, also when the item does not exist yet.
    /// A directory can be such a folder itself, and a symlink that is read leads to another one. Few questions, because
    /// this is asked for every operation on a plain path too, and each lookup takes about 50 microseconds: each folder
    /// is asked once, also when the paths share it.
    func isManagedByFileProvider(_ paths: [VFSPath], home: VFSPath) -> Bool {
        var folders = Set(Set(paths.map { $0.parent ?? .root }).map(resolved))
        for path in paths {
            let item = resolved(path)
            folders.insert(item.parent ?? .root)
            var status = stat()
            if withFilePath(item, { lstat($0, &status) }) == 0, status.st_mode & S_IFMT == S_IFDIR {
                folders.insert(item)
            }
        }
        return folders.contains { isInCloudFolder($0, home: home) || isUbiquitous($0) }
    }

    private let home = resolved(LocalFS.homeFolder)

    /// Below one of the folders in which macOS keeps the files of File Providers. Both paths are resolved.
    func isInCloudFolder(_ path: VFSPath, home: VFSPath) -> Bool {
        ["CloudStorage", "Mobile Documents"].contains { folder in
            path.components.starts(with: home.components + ["Library", folder].map { FileName(raw: Data($0.utf8)) })
        }
    }

    private func isUbiquitous(_ path: VFSPath) -> Bool {
        (try? fileURL(path)?.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem ?? false
    }

    private func coordinateWithSystem(
        _ access: FileCoordination.Access, _ accessor: (FileCoordination.Access) throws -> Void
    ) throws {
        let coordinator = NSFileCoordinator()
        // Accesses with the same purpose never wait for each other, so `LocalFS` never waits for a file it has open.
        coordinator.purposeIdentifier = "org.crusell.cleanerfiles.localfs"
        var failure: NSError?
        var result: Result<Void, any Error>?

        switch access {
        case .read(let path):
            // Opening for reading follows a symlink, so the access is for its target.
            coordinator.coordinate(
                readingItemAt: try coordinatedURL(path), options: .resolvesSymbolicLink, error: &failure
            ) { url in
                result = Result { try accessor(.read(vfsPath(url))) }
            }
        case .move(let source, let target):
            coordinator.coordinate(
                writingItemAt: try coordinatedURL(source), options: .forMoving,
                writingItemAt: try coordinatedURL(target), options: .forReplacing, error: &failure
            ) { from, to in
                result = Result {
                    try accessor(.move(vfsPath(from), to: vfsPath(to)))
                    coordinator.item(at: from, didMoveTo: to)
                }
            }
        case .copy(let source, let target):
            coordinator.coordinate(
                readingItemAt: try coordinatedURL(source), options: [],
                writingItemAt: try coordinatedURL(target), options: [], error: &failure
            ) { from, to in
                result = Result { try accessor(.copy(vfsPath(from), to: vfsPath(to))) }
            }
        case .write(let path, _), .writeMetadata(let path), .delete(let path):
            let options: NSFileCoordinator.WritingOptions =
                switch access {
                case .write(_, replacing: true): .forReplacing
                case .writeMetadata: .contentIndependentMetadataOnly
                case .delete: .forDeleting
                default: []
                }
            coordinator.coordinate(writingItemAt: try coordinatedURL(path), options: options, error: &failure) { url in
                result = Result { try accessor(access.moved(to: vfsPath(url))) }
            }
        }
        // Without a result the accessor was not called, and nothing was done.
        guard let result else {
            throw vfsError(failure ?? CocoaError(.userCancelled) as NSError, access.paths[0], "file coordination")
        }
        try result.get()
    }

    private func coordinatedURL(_ path: VFSPath) throws -> URL {
        guard let url = fileURL(path) else { throw VFSError.nameInvalid(path.components.last?.display ?? "") }
        return url
    }

    /// The raw bytes of the names, also when they are not UTF-8.
    func vfsPath(_ url: URL) throws -> VFSPath {
        try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw VFSError.nameInvalid(url.lastPathComponent) }
            return try vfsPath(Data(bytes: path, count: strlen(path)))
        }
    }
#endif
