import Foundation
import Synchronization
import VFS

/// Lists the calls it receives and passes them on. Copies share one list.
package struct RecordingFileSystem: FileSystem {
    package typealias Operation = FaultyFileSystem.Operation

    /// Reads and writes of a stream are not listed, but `finish` is.
    package struct Call: Sendable, Equatable {
        package let operation: Operation
        /// Two for `rename` and `copyWithinFileSystem`: from, to.
        package let paths: [VFSPath]
        package var mode: WriteOptions.Mode?
        package var overwrite: Bool?
        /// Of `openRead`.
        package var offset: UInt64?
        /// Of `remove`; nil in the form that names no kind.
        package var isDirectory: Bool?

        package init(
            operation: Operation, paths: [VFSPath], mode: WriteOptions.Mode? = nil, overwrite: Bool? = nil,
            offset: UInt64? = nil, isDirectory: Bool? = nil
        ) {
            self.operation = operation
            self.paths = paths
            self.mode = mode
            self.overwrite = overwrite
            self.offset = offset
            self.isDirectory = isDirectory
        }
    }

    private final class Log: Sendable {
        let calls = Recorder<Call>()
        let options = Recorder<WriteOptions>()
        let changes = Recorder<AttributeChanges>()
        let algorithms = Recorder<ChecksumAlgorithm>()
        let openStreams = Mutex(0)
        let writes = Mutex(0)
        let bytesWritten = Mutex<UInt64>(0)
        let answerCapabilities = Mutex<(@Sendable (Capabilities) async throws -> Capabilities)?>(nil)
    }

    package let id: FileSystemID
    private let wrapped: any FileSystem
    private let log: Log
    /// These throw `unsupported` and are not passed on. They are listed.
    package var unsupported: Set<Operation> = []
    /// Runs after the call is listed and before it is passed on.
    package var before: @Sendable (Call) async throws -> Void = { _ in }
    /// Runs when a `rename` has been done. The caller sees its error, as when the answer of a server is lost.
    package var afterRename: @Sendable (Call) async throws -> Void = { _ in }
    /// The same of the `finish` of a sink.
    package var afterFinish: @Sendable () async throws -> Void = {}
    /// What `stat` says instead of the entry.
    package var stated: @Sendable (VFSPath, Entry) -> Entry = { $1 }
    /// What `trash` says instead of where the item is then.
    package var trashed: @Sendable (VFSPath?) -> VFSPath? = { $0 }
    /// `copyWithinFileSystem` first reports these from a thread of its own, as `copyfile` does.
    package var reports: [UInt64] = []
    /// Without it `copyWithinFileSystem` says nothing while it copies, as a clone does.
    package var reportsProgress = true
    /// What `freeSpace` says instead.
    package var freeSpace: UInt64?

    /// With another `id` it is the same folder tree through a second connection. With `other` both share one list, as
    /// for two sessions of one connection.
    package init(_ wrapped: any FileSystem, id: FileSystemID? = nil, sharingCallsOf other: Self? = nil) {
        log = other?.log ?? Log()
        self.wrapped = wrapped
        self.id = id ?? wrapped.id
    }

    package var calls: [Call] { log.calls.values }

    /// What `capabilities` answers from now on, in every copy, made from what the wrapped file system says. It may wait,
    /// to hold an answer back. nil passes the answer on.
    package func answerCapabilities(_ answer: (@Sendable (Capabilities) async throws -> Capabilities)?) {
        log.answerCapabilities.withLock { $0 = answer }
    }

    package func calls(_ operation: Operation) -> [Call] { calls.filter { $0.operation == operation } }

    /// Of each `openWrite`, `setAttributes` and `checksum`.
    package var options: [WriteOptions] { log.options.values }
    package var changes: [AttributeChanges] { log.changes.values }
    package var algorithms: [ChecksumAlgorithm] { log.algorithms.values }

    /// Sources that were not closed, and sinks that were neither finished nor aborted.
    package var openStreams: Int { log.openStreams.withLock { $0 } }

    /// How often a sink was asked to write.
    package var writes: Int { log.writes.withLock { $0 } }

    /// The bytes of the writes that the wrapped sinks have accepted.
    package var bytesWritten: UInt64 { log.bytesWritten.withLock { $0 } }

    private func enter(
        _ operation: Operation, _ paths: VFSPath..., mode: WriteOptions.Mode? = nil, overwrite: Bool? = nil
    ) async throws {
        try await enter(Call(operation: operation, paths: paths, mode: mode, overwrite: overwrite))
    }

    private func enter(_ call: Call) async throws {
        log.calls.append(call)
        try await before(call)
        if unsupported.contains(call.operation) {
            throw VFSError.unsupported(operation: call.operation.rawValue)
        }
    }

    package func capabilities(at path: VFSPath) async throws -> Capabilities {
        try await enter(.capabilities, path)
        let capabilities = try await wrapped.capabilities(at: path)
        guard let answer = log.answerCapabilities.withLock({ $0 }) else { return capabilities }
        return try await answer(capabilities)
    }

    package func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        log.calls.append(Call(operation: .list, paths: [directory]))
        return wrapped.list(directory)
    }

    package func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await enter(.stat, path)
        return stated(path, try await wrapped.stat(path, followSymlinks: followSymlinks))
    }

    package func makeName(_ display: String) async throws -> FileName {
        try await enter(.makeName)
        return try await wrapped.makeName(display)
    }

    package func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await enter(Call(operation: .openRead, paths: [path], offset: offset))
        let source = try await wrapped.openRead(path, offset: offset)
        return Stream(self, source: source)
    }

    package func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        log.options.append(options)
        try await enter(.openWrite, path, mode: options.mode)
        let sink = try await wrapped.openWrite(path, options: options)
        return Stream(self, sink: sink, path: path)
    }

    package func createDirectory(_ path: VFSPath) async throws {
        try await enter(.createDirectory, path)
        try await wrapped.createDirectory(path)
    }

    package func remove(_ path: VFSPath) async throws {
        try await enter(.remove, path)
        try await wrapped.remove(path)
    }

    package func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try await enter(Call(operation: .remove, paths: [path], isDirectory: isDirectory))
        try await wrapped.remove(path, isDirectory: isDirectory)
    }

    package func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await enter(.rename, from, to, overwrite: overwrite)
        try await wrapped.rename(from, to: to, overwrite: overwrite)
        try await afterRename(Call(operation: .rename, paths: [from, to], overwrite: overwrite))
    }

    package func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        log.changes.append(changes)
        try await enter(.setAttributes, path)
        try await wrapped.setAttributes(path, changes)
    }

    package func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try await enter(.copyWithinFileSystem, from, to)
        if !reports.isEmpty, let progress {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { [reports] in
                    for bytes in reports { progress(bytes) }
                    continuation.resume()
                }
            }
            try Task.checkCancellation()
        }
        try await wrapped.copyWithinFileSystem(from, to: to, progress: reportsProgress ? progress : nil)
    }

    package func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        log.algorithms.append(algorithm)
        try await enter(.checksum, path)
        return try await wrapped.checksum(path, algorithm: algorithm)
    }

    package func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try await enter(.freeSpace, path)
        if let freeSpace { return freeSpace }
        return try await wrapped.freeSpace(at: path)
    }

    package func trash(_ path: VFSPath) async throws -> VFSPath? {
        try await enter(.trash, path)
        return trashed(try await wrapped.trash(path))
    }

    package func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try await enter(Call(operation: .removeMany, paths: paths))
        return try await wrapped.removeMany(paths)
    }

    package func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try await enter(.resumableWriteOffset, path)
        return try await wrapped.resumableWriteOffset(path, uploadID: uploadID)
    }

    package func createSymlink(at path: VFSPath, target: String) async throws {
        try await enter(.createSymlink, path)
        try await wrapped.createSymlink(at: path, target: target)
    }

    private actor Stream: ByteSource, ByteSink {
        private let fileSystem: RecordingFileSystem
        private let source: (any ByteSource)?
        private let sink: (any ByteSink)?
        private let path: VFSPath
        private var isOpen = true

        init(
            _ fileSystem: RecordingFileSystem, source: (any ByteSource)? = nil, sink: (any ByteSink)? = nil,
            path: VFSPath = .root
        ) {
            self.fileSystem = fileSystem
            self.source = source
            self.sink = sink
            self.path = path
            fileSystem.log.openStreams.withLock { $0 += 1 }
        }

        func read(upTo count: Int) async throws -> Data? { try await source?.read(upTo: count) }

        func close() async {
            await source?.close()
            ended()
        }

        func write(_ data: Data) async throws {
            fileSystem.log.writes.withLock { $0 += 1 }
            try await sink?.write(data)
            fileSystem.log.bytesWritten.withLock { $0 += UInt64(data.count) }
        }

        func finish() async throws {
            try await fileSystem.enter(.finish, path)
            try await sink?.finish()
            ended()
            try await fileSystem.afterFinish()
        }

        func abort() async {
            await sink?.abort()
            ended()
        }

        var leavesGap: Bool { get async { await sink?.leavesGap ?? false } }
        var uploadID: String? { get async { await sink?.uploadID } }

        private func ended() {
            if isOpen { fileSystem.log.openStreams.withLock { $0 -= 1 } }
            isOpen = false
        }
    }
}
