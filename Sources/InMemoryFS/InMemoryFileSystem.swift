import Foundation
import VFS

/// The reference implementation of `FileSystem`, held in memory (`testing.md` section 4.1).
public struct InMemoryFileSystem: FileSystem {
    public let id: FileSystemID
    private let listBatchSize: Int
    private var capabilitiesAt: @Sendable (VFSPath) -> Capabilities
    private let store: InMemoryStore

    public init(
        id: FileSystemID = .local, capabilities: Capabilities = .inMemoryDefault,
        timestampPrecision: Timestamp.Precision = .nanosecond, partSize: Int = 64 * 1024, listBatchSize: Int = 500
    ) {
        self.init(
            id: id, timestampPrecision: timestampPrecision, partSize: partSize, listBatchSize: listBatchSize,
            capabilitiesAt: { _ in capabilities })
    }

    public init(
        id: FileSystemID = .local, timestampPrecision: Timestamp.Precision = .nanosecond, partSize: Int = 64 * 1024,
        listBatchSize: Int = 500, capabilitiesAt: @escaping @Sendable (VFSPath) -> Capabilities
    ) {
        self.id = id
        self.listBatchSize = listBatchSize
        self.capabilitiesAt = capabilitiesAt
        store = InMemoryStore(precision: timestampPrecision, partSize: partSize)
    }

    /// Another facade, same id and settings, over the SAME stored tree. Used to fill a tree that is then read-only.
    public func view(capabilities: Capabilities) -> InMemoryFileSystem {
        var copy = self
        copy.capabilitiesAt = { _ in capabilities }
        return copy
    }

    /// Reading, listing, writing or removing this path then fails with permissionDenied.
    public func deny(_ path: VFSPath) async {
        await store.deny(path, capabilitiesAt(path))
    }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        capabilitiesAt(path)
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        let capabilities = capabilitiesAt(directory)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let entries = try await store.list(directory, capabilities)
                    var start = 0
                    while start < entries.count, !Task.isCancelled {
                        let end = min(start + listBatchSize, entries.count)
                        continuation.yield(Array(entries[start..<end]))
                        start = end
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await store.stat(path, followSymlinks: followSymlinks, capabilitiesAt(path))
    }

    public func makeName(_ display: String) async throws -> FileName {
        let name = FileName(raw: Data(display.utf8))
        // The path initialiser holds the rules for a component.
        _ = try VFSPath(components: [name])
        return name
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        InMemorySource(data: try await store.read(path, offset: offset, capabilitiesAt(path)), offset: offset)
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        InMemorySink(store: store, handle: try await store.openSink(path, options, capabilitiesAt(path)))
    }

    public func createDirectory(_ path: VFSPath) async throws {
        try await store.createDirectory(path, capabilitiesAt(path))
    }

    public func remove(_ path: VFSPath) async throws {
        try await store.remove(path, capabilitiesAt(path))
    }

    /// Strict, so that a test catches a caller that gives the wrong kind.
    public func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await store.remove(path, isDirectory: isDirectory, capabilitiesAt(path))
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await store.rename(from, to: to, overwrite: overwrite, capabilitiesAt(from), capabilitiesAt(to))
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await store.setAttributes(path, changes, capabilitiesAt(path))
    }

    public func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await store.copy(from, to: to, progress: progress, capabilitiesAt(from), capabilitiesAt(to))
    }

    public func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await store.checksum(path, algorithm: algorithm, capabilitiesAt(path))
    }

    public func freeSpace(at path: VFSPath) async throws -> UInt64 {
        guard capabilitiesAt(path).freeSpace else { throw VFSError.unsupported(operation: "freeSpace") }
        return 1 << 40
    }

    public func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await store.trash(path, capabilitiesAt(path))
    }

    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        let targets = paths.map { ($0, capabilitiesAt($0)) }
        // Without a path, the root says whether the operation exists.
        let capabilities = targets.isEmpty ? [capabilitiesAt(.root)] : targets.map(\.1)
        if capabilities.contains(where: \.readOnly) { throw VFSError.readOnly }
        if capabilities.contains(where: { !$0.bulkRemove }) { throw VFSError.unsupported(operation: "removeMany") }
        var failures: [VFSPath: VFSError] = [:]
        for (path, capabilities) in targets {
            do {
                try await store.remove(path, capabilities)
            } catch let error as VFSError {
                failures[path] = error
            }
        }
        return failures
    }

    /// Not part of `FileSystem`, for tests only: the length of the newest interrupted write of `path`, whoever started
    /// it.
    public func resumableWriteOffset(_ path: VFSPath) async throws -> UInt64? {
        await store.resumableOffset(path, capabilitiesAt(path))
    }

    public func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        await store.resumableOffset(path, uploadID: uploadID, capabilitiesAt(path))
    }

    public func createSymlink(at path: VFSPath, target: String) async throws {
        try await store.createSymlink(path, target: target, capabilitiesAt(path))
    }
}

extension Capabilities {
    public static let inMemoryDefault = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: true, sinkPublishesAtomically: false,
        bulkRemove: true, copyWithinFileSystem: true, checksums: [.crc32, .crc32c, .md5, .sha1, .sha256],
        setModifiedOnWrite: true, setModified: true, posixPermissions: true, symlinks: true, trash: true,
        freeSpace: true, maxConcurrentOperations: 8, readOnly: false, limited: false)
}

/// Reads the content as it was when it was opened.
private actor InMemorySource: ByteSource {
    private var data: Data
    private var offset: Int

    init(data: Data, offset: UInt64) {
        self.data = data
        self.offset = Int(min(offset, UInt64(data.count)))
    }

    func read(upTo count: Int) async throws -> Data? {
        if Task.isCancelled { throw VFSError.cancelled }
        guard offset < data.count else { return nil }
        let end = offset + min(count, data.count - offset)
        defer { offset = end }
        return data.subdata(in: offset..<end)
    }

    func close() async {
        data = Data()
        offset = 0
    }
}

private struct InMemorySink: ByteSink {
    let store: InMemoryStore
    let handle: Int

    func write(_ data: Data) async throws {
        if Task.isCancelled { throw VFSError.cancelled }
        try await store.write(handle, data)
    }

    func finish() async throws {
        try await store.finish(handle)
    }

    func abort() async {
        await store.abort(handle)
    }

    var uploadID: String? { get async { await store.uploadID(handle) } }
}
