import Darwin
import Diagnostics
import Foundation
import Synchronization
import VFS

/// Makes the index of an archive file, or takes it from the cache.
struct ArchiveIndexer: Sendable {
    let cache: IndexCache

    /// Fills `index`. `onBatch` is called on another thread each time entries have been added.
    /// The calls block for a long time, so they get a thread of their own.
    func fill(
        _ index: ArchiveIndex, from container: VFSPath, onBatch: @escaping @Sendable () -> Void = {}
    ) async throws {
        let isCancelled = Atomic(false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue(label: "org.crusell.cleanerfiles.archiveindex").async {
                    continuation.resume(
                        with: Result {
                            try fill(index, from: container, onBatch: onBatch) {
                                isCancelled.load(ordering: .relaxed)
                            }
                        })
                }
            }
        } onCancel: {
            isCancelled.store(true, ordering: .relaxed)
        }
    }

    private func fill(
        _ index: ArchiveIndex, from container: VFSPath, onBatch: @escaping () -> Void, isCancelled: @escaping () -> Bool
    ) throws {
        let file = try ArchiveFile(container)
        let key = try file.key()
        if let table = cache.load(key) {
            if isCancelled() { throw VFSError.cancelled }
            index.replace(with: table)
            onBatch()
            return
        }
        try index.build(
            from: ArchiveInput(size: key.size, read: file.read), onBatch: onBatch, isCancelled: isCancelled)
        if isCancelled() { throw VFSError.cancelled }
        // A file that changed meanwhile has an index of neither state.
        guard try file.key() == key else { return }
        do {
            try cache.save(index.snapshot, for: key)
        } catch {
            // The archive opens all the same, and is read again next time.
            Log(.archiveBackend).warning("The index of an archive could not be saved")
        }
    }
}

/// An open archive file.
final class ArchiveFile: Sendable {
    private let path: VFSPath
    private let descriptor: Int32

    init(_ path: VFSPath) throws {
        self.path = path
        // Without O_NONBLOCK a pipe would block until somebody writes to it.
        descriptor = open((Self.name(path) + [0]).map { CChar(bitPattern: $0) }, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { throw Self.error(errno, path) }
        // From here on `deinit` closes it, also after an error.
        let status = try status()
        if status.st_mode & S_IFMT == S_IFDIR { throw VFSError.isADirectory(path) }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw VFSError.unsupported(operation: "open an archive that is no regular file")
        }
    }

    deinit { close(descriptor) }

    func key() throws -> IndexCache.Key {
        let status = try status()
        return IndexCache.Key(
            path: Self.name(path), size: UInt64(status.st_size), modifiedSeconds: Int64(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(status.st_mtimespec.tv_nsec), fileNumber: status.st_ino)
    }

    func read(_ offset: UInt64, _ buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            let count = pread(descriptor, buffer.baseAddress, buffer.count, off_t(offset))
            if count >= 0 { return count }
            if errno != EINTR { throw Self.error(errno, path) }
        }
    }

    private func status() throws -> stat {
        var status = stat()
        guard fstat(descriptor, &status) == 0 else { throw Self.error(errno, path) }
        return status
    }

    /// The bytes as they are, because a name need not be UTF-8.
    static func name(_ path: VFSPath) -> [UInt8] {
        path.components.isEmpty ? [0x2F] : path.components.flatMap { [0x2F] + $0.raw }
    }

    private static func error(_ code: Int32, _ path: VFSPath) -> VFSError {
        switch code {
        case ENOENT, ENOTDIR, ELOOP: .notFound(path)
        case EACCES, EPERM: .permissionDenied(path)
        default: .other(domain: "POSIX", code: Int(code), message: String(cString: strerror(code)))
        }
    }
}
