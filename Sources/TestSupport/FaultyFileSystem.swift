import Foundation
import Synchronization
import VFS

/// Wraps a file system and injects failures, delays, short reads and hooks (`testing.md` section 4.4).
public struct FaultyFileSystem: FileSystem {
    public enum Operation: String, Sendable, CaseIterable {
        case capabilities, list, stat, makeName, openRead, openWrite, createDirectory, remove, rename, setAttributes
        case copyWithinFileSystem, checksum, freeSpace, trash, removeMany, resumableWriteOffset, createSymlink
        case read, write, finish
    }

    public enum Direction: Sendable {
        case read, write
    }

    public enum Fault: Sendable {
        case failCall(Operation, number: Int, with: VFSError)  // 1-based, counted per operation over the whole instance
        case failRead(afterBytes: UInt64, with: VFSError)  // per opened source
        case failWrite(afterBytes: UInt64, with: VFSError)  // per opened sink
        case delay(Operation, by: Duration)
        case shortReads(maxBytes: Int)
        case hook(Direction, atBytes: UInt64, @Sendable () async -> Void)  // runs once per stream when reached
    }

    private let wrapped: any FileSystem
    private let faults: [Fault]
    private let sleep: @Sendable (Duration) async throws -> Void
    private let calls = CallCounter()

    public init(
        _ wrapped: any FileSystem, faults: [Fault],
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.wrapped = wrapped
        self.faults = faults
        self.sleep = sleep
    }

    public var id: FileSystemID { wrapped.id }

    public func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await enter(.capabilities)
        return try await wrapped.capabilities(at: path)
    }

    public func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        // Counted here, so that the calls are numbered in the order they are made.
        let number = calls.next(.list)
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await apply(.list, number: number)
                    for try await batch in wrapped.list(directory) {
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

    public func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await enter(.stat)
        return try await wrapped.stat(path, followSymlinks: followSymlinks)
    }

    public func makeName(_ display: String) async throws -> FileName {
        try await enter(.makeName)
        return try await wrapped.makeName(display)
    }

    public func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await enter(.openRead)
        return Source(try await wrapped.openRead(path, offset: offset), self)
    }

    public func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await enter(.openWrite)
        return Sink(try await wrapped.openWrite(path, options: options), self)
    }

    public func createDirectory(_ path: VFSPath) async throws {
        try await enter(.createDirectory)
        try await wrapped.createDirectory(path)
    }

    public func remove(_ path: VFSPath) async throws {
        try await enter(.remove)
        try await wrapped.remove(path)
    }

    /// Counted as `remove`, like the other form.
    public func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await enter(.remove)
        try await wrapped.remove(path, isDirectory: isDirectory)
    }

    public func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await enter(.rename)
        try await wrapped.rename(from, to: to, overwrite: overwrite)
    }

    public func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await enter(.setAttributes)
        try await wrapped.setAttributes(path, changes)
    }

    public func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await enter(.copyWithinFileSystem)
        try await wrapped.copyWithinFileSystem(from, to: to, progress: progress)
    }

    public func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try await enter(.checksum)
        return try await wrapped.checksum(path, algorithm: algorithm)
    }

    public func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await enter(.freeSpace)
        return try await wrapped.freeSpace(at: path)
    }

    public func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await enter(.trash)
        return try await wrapped.trash(path)
    }

    public func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await enter(.removeMany)
        return try await wrapped.removeMany(paths)
    }

    public func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await enter(.resumableWriteOffset)
        return try await wrapped.resumableWriteOffset(path, uploadID: uploadID)
    }

    public func createSymlink(at path: VFSPath, target: String) async throws {
        try await enter(.createSymlink)
        try await wrapped.createSymlink(at: path, target: target)
    }

    private func enter(_ operation: Operation) async throws {
        try await apply(operation, number: calls.next(operation))
    }

    /// The delays and failures that the plan has for this call.
    private func apply(_ operation: Operation, number: Int) async throws {
        for case .delay(operation, let duration) in faults {
            try await sleep(duration)
        }
        for case .failCall(operation, number, let error) in faults {
            throw error
        }
    }

    private final class CallCounter: Sendable {
        private let counts = Mutex<[Operation: Int]>([:])

        /// The 1-based number of this call.
        func next(_ operation: Operation) -> Int {
            counts.withLock {
                $0[operation, default: 0] += 1
                return $0[operation, default: 0]
            }
        }
    }

    /// The byte count of one stream, and what the plan does at which count.
    private struct Progress {
        private(set) var passed: UInt64 = 0
        private var limit: (bytes: UInt64, error: VFSError)?
        private var hooks: [(bytes: UInt64, run: @Sendable () async -> Void)] = []

        init(_ faults: [Fault], _ direction: Direction) {
            for fault in faults {
                switch fault {
                case .failRead(let bytes, let error) where direction == .read,
                    .failWrite(let bytes, let error) where direction == .write:
                    if bytes < limit?.bytes ?? .max { limit = (bytes, error) }
                case .hook(direction, let bytes, let run):
                    hooks.append((bytes, run))
                default: break
                }
            }
        }

        /// Takes out the hooks whose count has been reached, so that each runs once.
        mutating func reachedHooks() -> [@Sendable () async -> Void] {
            let reached = hooks.filter { $0.bytes <= passed }.map(\.run)
            hooks.removeAll { $0.bytes <= passed }
            return reached
        }

        /// How many of `count` bytes may pass before the next hook or the failure.
        func allowed(_ count: Int) throws -> Int {
            var result = UInt64(count)
            if let limit {
                if passed >= limit.bytes { throw limit.error }
                result = min(result, limit.bytes - passed)
            }
            for hook in hooks where hook.bytes > passed {
                result = min(result, hook.bytes - passed)
            }
            return Int(result)
        }

        mutating func advance(_ count: Int) {
            passed += UInt64(count)
        }
    }

    private actor Source: ByteSource {
        private let wrapped: any ByteSource
        private let fileSystem: FaultyFileSystem
        private var progress: Progress

        init(_ wrapped: any ByteSource, _ fileSystem: FaultyFileSystem) {
            self.wrapped = wrapped
            self.fileSystem = fileSystem
            progress = Progress(fileSystem.faults, .read)
        }

        func read(upTo count: Int) async throws -> Data? {
            try await fileSystem.enter(.read)
            await runHooks()
            var count = try progress.allowed(count)
            for case .shortReads(let maxBytes) in fileSystem.faults {
                count = min(count, maxBytes)
            }
            let data = try await wrapped.read(upTo: count)
            progress.advance(data?.count ?? 0)
            await runHooks()
            return data
        }

        func close() async {
            await wrapped.close()
        }

        private func runHooks() async {
            for hook in progress.reachedHooks() {
                await hook()
            }
        }
    }

    private actor Sink: ByteSink {
        private let wrapped: any ByteSink
        private let fileSystem: FaultyFileSystem
        private var progress: Progress

        init(_ wrapped: any ByteSink, _ fileSystem: FaultyFileSystem) {
            self.wrapped = wrapped
            self.fileSystem = fileSystem
            progress = Progress(fileSystem.faults, .write)
        }

        func write(_ data: Data) async throws {
            try await fileSystem.enter(.write)
            var rest = data
            await runHooks()
            while !rest.isEmpty {
                let count = try progress.allowed(rest.count)
                // A copy, so that the wrapped sink gets data whose indices start at zero.
                try await wrapped.write(Data(rest.prefix(count)))
                rest = rest.dropFirst(count)
                progress.advance(count)
                await runHooks()
            }
        }

        func finish() async throws {
            try await fileSystem.enter(.finish)
            try await wrapped.finish()
        }

        func abort() async {
            await wrapped.abort()
        }

        var leavesGap: Bool { get async { await wrapped.leavesGap } }
        var uploadID: String? { get async { await wrapped.uploadID } }

        private func runHooks() async {
            for hook in progress.reachedHooks() {
                await hook()
            }
        }
    }
}
