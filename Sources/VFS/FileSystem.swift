import Foundation

public protocol FileSystem: Sendable {
    var id: FileSystemID { get }
    /// Capabilities can differ inside one file system (local volumes differ in case
    /// sensitivity, cloning and Trash), so they are asked for a path. Remote backends
    /// return the same value for every path, except `readOnly`, which can be true for a
    /// folder that can take no new entries and lose none while the folders in it are
    /// writable (the root of S3, whose entries are buckets). So callers must not keep
    /// `readOnly` per connection; the other fields they may.
    func capabilities(at path: VFSPath) async throws -> Capabilities

    /// Streams the directory in batches so large folders render progressively.
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error>
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry

    /// Encodes a name the user typed (new folder, rename) into this backend's byte form.
    /// Throws VFSError.nameInvalid if it cannot be represented or contains forbidden characters.
    func makeName(_ display: String) async throws -> FileName

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink

    func createDirectory(_ path: VFSPath) async throws
    func remove(_ path: VFSPath) async throws  // file or empty directory
    /// Removes a file or link, or an empty directory: only what `isDirectory` says. Matters where a file and a folder
    /// can have one name (S3); another backend may ignore it.
    func remove(_ path: VFSPath, isDirectory: Bool) async throws
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws

    // Optional operations; throw VFSError.unsupported unless the capability says otherwise.
    // clone, cross-volume copyfile, S3 CopyObject, WebDAV COPY
    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath,
        progress: (@Sendable (_ bytesDone: UInt64) -> Void)?) async throws
    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data
    func freeSpace(at path: VFSPath) async throws -> UInt64
    // local only in v1; returns the path in the Trash when known (needed for undo)
    func trash(_ path: VFSPath) async throws -> VFSPath?
    // gated by Capabilities.bulkRemove (S3 DeleteObjects); returns per-path failures.
    // A missing path is either among them as notFound or counts as removed.
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError]
    /// Bytes that the interrupted write `uploadID` holds and that can be continued when stat cannot show them
    /// (S3 multipart); nil if there is none.
    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64?
    func createSymlink(at path: VFSPath, target: String) async throws  // gated by Capabilities.symlinks
    /// The same file system for a caller that works for somebody who has the coordinated access to `path` already: it
    /// waits for no access to `path` and what is below it. Only for local files.
    func withAccessHeld(at path: VFSPath) -> any FileSystem
}

/// The optional operations of a backend that does not have them, and `remove` for one that has one kind per name.
extension FileSystem {
    public func withAccessHeld(at path: VFSPath) -> any FileSystem { self }

    public func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await remove(path)
    }

    public func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        throw VFSError.unsupported(operation: "copyWithinFileSystem")
    }

    public func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        throw VFSError.unsupported(operation: "checksum")
    }

    public func freeSpace(at path: VFSPath) async throws -> UInt64 {
        throw VFSError.unsupported(operation: "freeSpace")
    }

    public func trash(_ path: VFSPath) async throws -> VFSPath? {
        throw VFSError.unsupported(operation: "trash")
    }

    /// On a read-only file system this fails with `readOnly`, like every other change. The folder of the first path
    /// decides, and one that cannot be asked counts as writable.
    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        if let first = paths.first, (try? await capabilities(at: first.parent ?? .root))?.readOnly == true {
            throw VFSError.readOnly
        }
        throw VFSError.unsupported(operation: "removeMany")
    }

    public func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        throw VFSError.unsupported(operation: "resumableWriteOffset")
    }

    public func createSymlink(at path: VFSPath, target: String) async throws {
        throw VFSError.unsupported(operation: "createSymlink")
    }
}

public protocol ByteSource: Sendable {  // pull model, engine controls chunk size
    func read(upTo count: Int) async throws -> Data?  // nil at end
    func close() async
}

/// What it leaves for `.resume(at:)` has no gap, also after a write that failed: the engine takes its length as proof
/// that every byte before it is there.
public protocol ByteSink: Sendable {
    func write(_ data: Data) async throws
    func finish() async throws  // commits; for S3 completes the multipart upload
    func abort() async  // discards; leaves resumable state if the backend can
    /// Asked after `abort`. True if what was left must not be continued, although its length looks right.
    ///
    /// A sink that wraps another must pass its answer on: the default would hide it.
    var leavesGap: Bool { get async }
    /// Names what the sink would leave for `.resume(at:)`, where the backend needs a name for it (S3). Nil while there
    /// is nothing. Ask after opening, after a write and after `abort`; save it before relying on it. Never log it. A
    /// sink that wraps another must pass it on.
    var uploadID: String? { get async }
}

extension ByteSink {
    public var leavesGap: Bool { get async { false } }
    public var uploadID: String? { get async { nil } }
}
