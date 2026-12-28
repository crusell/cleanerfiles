import Foundation
import Synchronization
import VFS

/// The mounted volumes as one file system. Changing operations come with roadmap task `M2-T06`.
public struct LocalFS: FileSystem {
    private let listing: ListingMethod
    let willBlock: @Sendable (VFSPath) -> Void
    let queue = BlockingQueue()

    public init() {
        self.init(listing: .bulk)
    }

    /// For tests: `willBlock` is called on the worker thread just before each system call that a privacy prompt can
    /// block, which are the opening of a directory or a file and each read.
    init(listing: ListingMethod, willBlock: @escaping @Sendable (VFSPath) -> Void = { _ in }) {
        self.listing = listing
        self.willBlock = willBlock
    }

    public var id: FileSystemID { .local }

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
            willBlock(path)
            return FileSource(
                descriptor: try openFile(path), offset: offset, path: path, queue: queue, willBlock: willBlock)
        }
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        throw VFSError.unsupported(operation: "openWrite")
    }

    public func createDirectory(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "createDirectory")
    }

    public func remove(_ path: VFSPath) async throws {
        throw VFSError.unsupported(operation: "remove")
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        throw VFSError.unsupported(operation: "rename")
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        throw VFSError.unsupported(operation: "setAttributes")
    }
}

/// How a directory is enumerated. `bulk` uses `getattrlistbulk` on macOS where the volume supports it, and otherwise
/// the portable lister.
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

private final class StopFlag: Sendable {
    let isSet = Atomic(false)
}
