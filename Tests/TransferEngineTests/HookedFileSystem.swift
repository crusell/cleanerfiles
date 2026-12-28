import TestSupport
import VFS

/// Calls hooks before it passes a call on to a file system in memory.
struct HookedFileSystem: FileSystem {
    let wrapped: InMemoryFileSystem
    var beforeStat: @Sendable (VFSPath) async throws -> Void = { _ in }
    var beforeCapabilities: @Sendable (VFSPath) async throws -> Void = { _ in }
    /// Before the batch with this number, counted from 0, or before the end of the listing.
    var beforeBatch: @Sendable (VFSPath, Int) async throws -> Void = { _, _ in }
    /// What a listing says instead of the entry.
    var listed: @Sendable (Entry) -> Entry = { $0 }

    var id: FileSystemID { wrapped.id }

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
        try await wrapped.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws { try await wrapped.createDirectory(path) }
    func remove(_ path: VFSPath) async throws { try await wrapped.remove(path) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await wrapped.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await wrapped.setAttributes(path, changes)
    }
}
