import Foundation
import Synchronization
import VFS

/// The mounted volumes as one file system. The operations that change it are in extensions, and open what they change
/// without following a symlink (`OpenItem`).
public struct LocalFS: FileSystem {
    let listing: ListingMethod
    let coordination: FileCoordination
    let willBlock: @Sendable (VFSPath) -> Void
    /// Somebody that this works for has the access to it and to what is below it.
    private(set) var heldPlace: VFSPath?
    let queue = BlockingQueue()

    public init() {
        self.init(listing: .bulk)
    }

    /// For tests: `willBlock` is called on the worker thread just before each system call that a privacy prompt can
    /// block, which are the opening of a directory or a file and each read. An operation on a name calls it for the
    /// parent before that is opened, and for the item once it is open.
    init(
        listing: ListingMethod, coordination: FileCoordination = .platform,
        willBlock: @escaping @Sendable (VFSPath) -> Void = { _ in }
    ) {
        self.listing = listing
        self.coordination = coordination
        self.willBlock = willBlock
    }

    public var id: FileSystemID { .local }

    public func withAccessHeld(at path: VFSPath) -> any FileSystem {
        var copy = self
        copy.heldPlace = path
        return copy
    }

    /// The user's home folder, as the system spells it.
    public static let homeFolder =
        (try? vfsPath(FileManager.default.homeDirectoryForCurrentUser.path.utf8)) ?? .root

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        #if canImport(Darwin)
            // Asking a network volume for its Trash takes round trips, so only this function does.
            let (volume, trash) = try await queue.run {
                let volume = try VolumeFacts(path: path)
                return (volume, volume.hasTrash(findsTrashDirectory: findsTrashDirectory(path)))
            }
            let copies = true
            let checksums: Set<ChecksumAlgorithm> = [.crc32, .crc32c, .md5, .sha1, .sha256]
        #else
            let (volume, trash) = (try await queue.run { try VolumeFacts(path: path) }, false)
            let copies = false
            let checksums: Set<ChecksumAlgorithm> = []
        #endif
        return Capabilities(
            caseSensitive: volume.caseSensitive, resumeRead: true, resumeWrite: true, atomicRename: true,
            sinkPublishesAtomically: false, bulkRemove: false, copyWithinFileSystem: copies, checksums: checksums,
            setModifiedOnWrite: true, setModified: true, posixPermissions: volume.posixPermissions,
            symlinks: volume.symlinks, trash: trash, freeSpace: true, maxConcurrentOperations: 8,
            readOnly: volume.readOnly, limited: false)
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let stop = StopFlag()
            continuation.onTermination = { _ in stop.isSet.store(true, ordering: .relaxed) }
            queue.submit {
                do {
                    try listing.list(
                        directory, willBlock: willBlock, isStopped: { stop.isSet.load(ordering: .relaxed) },
                        deliver: { continuation.yield($0) })
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await queue.run { try entry(at: path, followSymlinks: followSymlinks) }
    }

    /// The bytes are the UTF-8 of the text as typed, not normalised.
    public func makeName(_ display: String) async throws -> FileName {
        let name = FileName(raw: Data(display.utf8))
        guard name.raw.count <= 255 else { throw VFSError.nameInvalid(display) }
        _ = try VFSPath.root.appending(name)  // refuses what no path can hold
        return name
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await queue.run {
            try holdingAccess(.read(path)) { path, access in
                willBlock(path)
                return FileSource(
                    descriptor: try openFile(path), offset: offset, path: path, queue: queue, willBlock: willBlock,
                    access: access)
            }
        }
    }
}

/// How a directory is enumerated. `bulk` uses `getattrlistbulk` on macOS where the volume supports it, and otherwise
/// the portable lister. The changing operations use it too: `portable` opens a parent directory step by step.
enum ListingMethod: Sendable, CaseIterable {
    case bulk, portable

    fileprivate func list(
        _ directory: VFSPath, willBlock: (VFSPath) -> Void, isStopped: () -> Bool, deliver: ([Entry]) -> Void
    ) throws {
        #if canImport(Darwin)
            if self == .bulk,
                try listInBulk(directory, willBlock: willBlock, isStopped: isStopped, deliver: deliver)
            {
                return
            }
        #endif
        try listPortably(directory, willBlock: willBlock, isStopped: isStopped, deliver: deliver)
    }
}

final class StopFlag: Sendable {
    let isSet = Atomic(false)
}
