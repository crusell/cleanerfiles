import Foundation
import Synchronization
import VFS

/// The file system of a pooled session as its users see it: every call goes to the one of the session, and the pool
/// hears how long each runs and why it failed.
struct PooledFileSystem: FileSystem {
    private let base: any FileSystem
    private let begin: @Sendable () -> any AnyObject & Sendable
    private let failed: @Sendable (VFSError) -> Void

    /// `begin` is called when a request starts; the request has ended when the last reference to what it returns is
    /// gone. `failed` gets the error of every request that failed, `cancelled` for a cancelled one and for a listing
    /// that was dropped half-read. It is called before the caller sees the error and before the request has ended.
    init(
        _ base: any FileSystem, begin: @escaping @Sendable () -> any AnyObject & Sendable,
        failed: @escaping @Sendable (VFSError) -> Void
    ) {
        self.base = base
        self.begin = begin
        self.failed = failed
    }

    var id: FileSystemID { base.id }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await request().run { try await base.capabilities(at: path) }
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        // Both now: the request runs from the call on, and the base sees its calls in their order.
        let listing = Listing(base.list(directory), request())
        // Pulled one batch at a time, so that the base keeps its back-pressure.
        return AsyncThrowingStream(unfolding: { try await listing.next() })
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await request().run { try await base.stat(path, followSymlinks: followSymlinks) }
    }

    func makeName(_ display: String) async throws -> FileName {
        try await request().run { try await base.makeName(display) }
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        let request = request()
        let source = try await request.run { try await base.openRead(path, offset: offset) }
        return Source(base: source, request: request)
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        let request = request()
        let sink = try await request.run { try await base.openWrite(path, options: options) }
        return Sink(base: sink, request: request)
    }

    func createDirectory(_ path: VFSPath) async throws {
        try await request().run { try await base.createDirectory(path) }
    }

    func remove(_ path: VFSPath) async throws {
        try await request().run { try await base.remove(path) }
    }

    func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await request().run { try await base.remove(path, isDirectory: isDirectory) }
    }

    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await request().run { try await base.rename(from, to: to, overwrite: overwrite) }
    }

    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await request().run { try await base.setAttributes(path, changes) }
    }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await request().run { try await base.copyWithinFileSystem(from, to: to, progress: progress) }
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await request().run { try await base.checksum(path, algorithm: algorithm) }
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await request().run { try await base.freeSpace(at: path) }
    }

    func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await request().run { try await base.trash(path) }
    }

    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await request().run { try await base.removeMany(paths) }
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await request().run { try await base.resumableWriteOffset(path, uploadID: uploadID) }
    }

    func createSymlink(at path: VFSPath, target: String) async throws {
        try await request().run { try await base.createSymlink(at: path, target: target) }
    }

    private func request() -> Request {
        Request(activity: begin(), failed: failed)
    }

    /// One request, which runs until `end` or until this is released.
    private final class Request: Sendable {
        private let activity: Mutex<(any AnyObject & Sendable)?>
        let failed: @Sendable (VFSError) -> Void

        init(activity: any AnyObject & Sendable, failed: @escaping @Sendable (VFSError) -> Void) {
            self.activity = Mutex(activity)
            self.failed = failed
        }

        /// Reports what `body` throws and throws it on as it is.
        func run<Result>(_ body: () async throws -> Result) async throws -> Result {
            do {
                return try await body()
            } catch {
                report(error)
                throw error
            }
        }

        func report(_ error: any Error) {
            switch error {
            case let error as VFSError: failed(error)
            case is CancellationError: failed(.cancelled)
            default: failed(.other(domain: "VFS", code: 0, message: "An error that is not a VFSError"))
            }
        }

        func end() {
            let ended = activity.withLock { activity in
                defer { activity = nil }
                return activity
            }
            // Released here, outside the lock, because this can call into the pool.
            _ = ended
        }
    }

    private actor Listing {
        private var base: AsyncThrowingStream<[Entry], any Error>.Iterator
        private let request: Request
        private var hasEnded = false

        init(_ base: AsyncThrowingStream<[Entry], any Error>, _ request: Request) {
            self.base = base.makeAsyncIterator()
            self.request = request
        }

        func next() async throws -> [Entry]? {
            guard !hasEnded else { return nil }
            // One consumer asks for one batch at a time, so the copy is the only iterator in use.
            var iterator = base
            defer { base = iterator }
            do {
                let batch = try await iterator.next(isolation: #isolation)
                if batch == nil {
                    // A cancelled stream ends like a complete one.
                    if Task.isCancelled { request.failed(.cancelled) }
                    end()
                }
                return batch
            } catch {
                request.report(error)
                end()
                throw error
            }
        }

        private func end() {
            hasEnded = true
            request.end()
        }

        deinit {
            // Dropped half-read.
            if !hasEnded {
                request.failed(.cancelled)
                request.end()
            }
        }
    }

    private struct Source: ByteSource {
        let base: any ByteSource
        let request: Request

        func read(upTo count: Int) async throws -> Data? {
            try await request.run { try await base.read(upTo: count) }
        }

        func close() async {
            await base.close()
            request.end()
        }
    }

    private struct Sink: ByteSink {
        let base: any ByteSink
        let request: Request

        func write(_ data: Data) async throws {
            try await request.run { try await base.write(data) }
        }

        /// After a failure the request goes on, because `abort` follows.
        func finish() async throws {
            try await request.run { try await base.finish() }
            request.end()
        }

        func abort() async {
            await base.abort()
            request.end()
        }

        var leavesGap: Bool { get async { await base.leavesGap } }
        var uploadID: String? { get async { await base.uploadID } }
    }
}
