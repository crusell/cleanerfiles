import Foundation
import TestSupport
import VFS

/// Calls hooks before or after it passes a call on to a file system in memory.
struct HookedFileSystem: FileSystem {
    let wrapped: InMemoryFileSystem
    var beforeStat: @Sendable (VFSPath) async throws -> Void = { _ in }
    var beforeCapabilities: @Sendable (VFSPath) async throws -> Void = { _ in }
    /// Before the batch with this number, counted from 0, or before the end of the listing.
    var beforeBatch: @Sendable (VFSPath, Int) async throws -> Void = { _, _ in }
    /// What a listing says instead of the entry.
    var listed: @Sendable (Entry) -> Entry = { $0 }
    /// Before a sink writes. It is told how many bytes that sink has written.
    var beforeWrite: @Sendable (Int) async throws -> Void = { _ in }
    /// What a sink says of the data that it has left, if the wrapped one does not say it.
    var leavesGap: @Sendable () -> Bool = { false }
    /// When a `rename`, `openWrite`, `finish`, `createDirectory`, `createSymlink` or `trash` has been done. The caller
    /// sees its error, as when the answer of a server is lost. The path of a `rename` is the new one.
    var after: @Sendable (FaultyFileSystem.Operation, VFSPath) async throws -> Void = { _, _ in }

    /// What `withAccessHeld` is asked for.
    var holdsAccess: @Sendable (VFSPath) -> Void = { _ in }

    var id: FileSystemID { wrapped.id }

    func withAccessHeld(at path: VFSPath) -> any FileSystem {
        holdsAccess(path)
        return self
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await beforeCapabilities(path)
        return try await wrapped.capabilities(at: path)
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var number = 0
                    try await beforeBatch(directory, number)
                    for try await batch in wrapped.list(directory) {
                        continuation.yield(batch.map(listed))
                        number += 1
                        try await beforeBatch(directory, number)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await beforeStat(path)
        return try await wrapped.stat(path, followSymlinks: followSymlinks)
    }

    func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await wrapped.openRead(path, offset: offset)
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        let sink = try await wrapped.openWrite(path, options: options)
        do { try await after(.openWrite, path) } catch {
            await sink.abort()
            throw error
        }
        return Sink(wrapped: sink, path: path, fileSystem: self)
    }
    func createDirectory(_ path: VFSPath) async throws {
        try await wrapped.createDirectory(path)
        try await after(.createDirectory, path)
    }
    func createSymlink(at path: VFSPath, target: String) async throws {
        try await wrapped.createSymlink(at: path, target: target)
        try await after(.createSymlink, path)
    }
    func trash(_ path: VFSPath) async throws -> VFSPath? {
        let result = try await wrapped.trash(path)
        try await after(.trash, path)
        return result
    }
    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await wrapped.resumableWriteOffset(path, uploadID: uploadID)
    }
    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await wrapped.checksum(path, algorithm: algorithm)
    }
    func remove(_ path: VFSPath) async throws { try await wrapped.remove(path) }
    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await wrapped.remove(path, isDirectory: isDirectory)
    }
    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] { try await wrapped.removeMany(paths) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await wrapped.rename(from, to: to, overwrite: overwrite)
        try await after(.rename, to)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await wrapped.setAttributes(path, changes)
    }

    private actor Sink: ByteSink {
        private let wrapped: any ByteSink
        private let path: VFSPath
        private let fileSystem: HookedFileSystem
        private var written = 0

        init(wrapped: any ByteSink, path: VFSPath, fileSystem: HookedFileSystem) {
            self.wrapped = wrapped
            self.path = path
            self.fileSystem = fileSystem
        }

        func write(_ data: Data) async throws {
            try await fileSystem.beforeWrite(written)
            try await wrapped.write(data)
            written += data.count
        }

        func finish() async throws {
            try await wrapped.finish()
            try await fileSystem.after(.finish, path)
        }

        func abort() async { await wrapped.abort() }

        var uploadID: String? { get async { await wrapped.uploadID } }

        var leavesGap: Bool {
            get async {
                let isGap = await wrapped.leavesGap
                return isGap || fileSystem.leavesGap()
            }
        }
    }
}
