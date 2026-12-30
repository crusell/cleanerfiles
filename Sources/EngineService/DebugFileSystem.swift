#if DEBUG
    import EngineProtocol
    import Foundation
    import Synchronization
    import VFS

    /// The file system of a debug connection: it paces the listings and counts their batches, which shows a test
    /// whether a listing has stopped (`DebugConnection.batchCounterName`).
    final class DebugFileSystem: FileSystem {
        private let base: any FileSystem
        private let batchDelay: Duration
        private let batchCount = Mutex<UInt64>(0)

        init(_ base: any FileSystem, batchDelay: Duration) {
            self.base = base
            self.batchDelay = batchDelay
        }

        var id: FileSystemID { base.id }

        func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
            AsyncThrowingStream { continuation in
                let task = Task { [self] in
                    do {
                        for try await batch in base.list(directory) {
                            try await Task.sleep(for: batchDelay)
                            try Task.checkCancellation()
                            batchCount.withLock { $0 += 1 }
                            continuation.yield(batch)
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
            if path.components.map(\.raw) == [Data(DebugConnection.batchCounterName.utf8)] {
                return Entry(
                    name: path.components[0], kind: .file, size: batchCount.withLock { $0 }, isHidden: false,
                    backendSpecific: [:])
            }
            return try await base.stat(path, followSymlinks: followSymlinks)
        }

        func capabilities(at path: VFSPath) async throws -> Capabilities {
            try await base.capabilities(at: path)
        }

        func makeName(_ display: String) async throws -> FileName {
            try await base.makeName(display)
        }

        func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
            try await base.openRead(path, offset: offset)
        }

        func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
            try await base.openWrite(path, options: options)
        }

        func createDirectory(_ path: VFSPath) async throws {
            try await base.createDirectory(path)
        }

        func remove(_ path: VFSPath) async throws {
            try await base.remove(path)
        }

        func remove(_ path: VFSPath, isDirectory: Bool) async throws {
            try await base.remove(path, isDirectory: isDirectory)
        }

        func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
            try await base.rename(from, to: to, overwrite: overwrite)
        }

        func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
            try await base.setAttributes(path, changes)
        }

        func copyWithinFileSystem(
            _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
        ) async throws {
            try await base.copyWithinFileSystem(from, to: to, progress: progress)
        }

        func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
            try await base.checksum(path, algorithm: algorithm)
        }

        func freeSpace(at path: VFSPath) async throws -> UInt64 {
            try await base.freeSpace(at: path)
        }

        func trash(_ path: VFSPath) async throws -> VFSPath? {
            try await base.trash(path)
        }

        func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
            try await base.removeMany(paths)
        }

        func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
            try await base.resumableWriteOffset(path, uploadID: uploadID)
        }

        func createSymlink(at path: VFSPath, target: String) async throws {
            try await base.createSymlink(at: path, target: target)
        }
    }
#endif
