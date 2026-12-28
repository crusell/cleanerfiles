import Foundation
import VFS

/// Checks of `openWrite`, `ByteSink` and resumption. A read-only file system has C34 instead.
extension Conformance {
    static let writeChecks: [ConformanceCheck] = [
        ConformanceCheck(id: "C15", behaviour: "openWrite with mode create", body: c15),
        ConformanceCheck(id: "C16", behaviour: "openWrite with mode truncate", body: c16),
        ConformanceCheck(id: "C17", behaviour: "openWrite with mode resume", body: c17),
        ConformanceCheck(id: "C18", behaviour: "abort of a write", body: c18),
        ConformanceCheck(id: "C19", behaviour: "a zero-byte write", body: c19),
        ConformanceCheck(id: "C20", behaviour: "WriteOptions.modified", body: c20),
        ConformanceCheck(id: "C21", behaviour: "WriteOptions.permissions", body: c21),
        ConformanceCheck(id: "C22", behaviour: "openWrite into a missing parent or onto a directory", body: c22),
        ConformanceCheck(id: "C37", behaviour: "cancelling read and write", body: c37),
        ConformanceCheck(id: "C44", behaviour: "resumableWriteOffset", body: c44),
        ConformanceCheck(id: "C45", behaviour: "a sink that publishes atomically", body: c45),
    ]

    @Sendable private static func c15(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        let content = bytes(1, 100_000)
        try await context.fileSystem.writeFile(path, content)
        try await requireFile(context, path, content)
        try await context.expect("create on an existing path", \.isAlreadyExists) {
            try await context.fileSystem.writeFile(path, bytes(2, 10))
        }
        try await requireFile(context, path, content)
    }

    @Sendable private static func c16(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        try await context.fileSystem.writeFile(path, bytes(1, 100_000))
        let shorter = bytes(2, 10)
        try await context.fileSystem.writeFile(path, shorter, options: WriteOptions(mode: .truncate))
        try await requireFile(context, path, shorter)
    }

    /// A sink that publishes atomically continues an interrupted write only (C44), never a finished file.
    @Sendable private static func c17(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        let content = bytes(1, 150_000)
        let head = content.prefix(100_000)
        try await context.fileSystem.writeFile(path, Data(head))
        let resume = { @Sendable (offset: Int, data: Data) in
            try await context.fileSystem.writeFile(
                path, data, options: WriteOptions(mode: .resume(at: UInt64(offset))))
        }
        guard context.capabilities.resumeWrite, !context.capabilities.sinkPublishesAtomically else {
            try await context.expectUnsupported("openWrite with mode resume") {
                try await resume(head.count, Data(content.dropFirst(head.count)))
            }
            return try await requireFile(context, path, Data(head))
        }
        try await resume(head.count, Data(content.dropFirst(head.count)))
        try await requireFile(context, path, content)
        let anyError: @Sendable (VFSError) -> Bool = { _ in true }
        for offset in [content.count - 1, content.count + 1] {
            try await context.expect("resume at \(offset) of \(content.count) bytes", anyError) {
                try await resume(offset, bytes(2, 10))
            }
            try await requireFile(context, path, content)
        }
    }

    @Sendable private static func c18(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let path = try await context.directory().appending("file")
        let content = bytes(1, 300_000)
        try await abortedWrite(context, path, content.prefix(100_000), expectedSize: content.count)

        var partial: UInt64?
        do {
            partial = try await fileSystem.stat(path, followSymlinks: false).size
        } catch VFSError.notFound {
        }
        if let partial {
            try context.require(partial < content.count, "abort left a file of \(partial) bytes")
        }
        do {
            try await fileSystem.writeFile(path, content)
        } catch VFSError.alreadyExists {
            // The backend kept what it had, so it must be able to continue it.
            try context.require(context.capabilities.resumeWrite, "abort left a file that cannot be resumed")
            let offset = partial ?? 0
            try await fileSystem.writeFile(
                path, Data(content.dropFirst(Int(offset))), options: WriteOptions(mode: .resume(at: offset)))
        }
        try await requireFile(context, path, content)
    }

    @Sendable private static func c19(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("empty")
        try await context.fileSystem.writeFile(path, Data())
        try await requireFile(context, path, Data())
    }

    @Sendable private static func c20(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        // 2001-02-03 04:05:06 UTC: far from now, and not on a whole minute.
        let modified = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
        let content = bytes(1, 10)
        try await context.fileSystem.writeFile(path, content, options: WriteOptions(mode: .create, modified: modified))
        try await requireFile(context, path, content)
        guard context.capabilities.setModifiedOnWrite else { return }

        try context.requireModified(
            await context.fileSystem.stat(path, followSymlinks: false).modified, modified)
    }

    @Sendable private static func c21(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        let mode: UInt16 = 0o751
        let content = bytes(1, 10)
        try await context.fileSystem.writeFile(path, content, options: WriteOptions(mode: .create, permissions: mode))
        try await requireFile(context, path, content)
        guard context.capabilities.posixPermissions else { return }

        try context.requireMode(
            await context.fileSystem.stat(path, followSymlinks: false).permissions?.mode, mode)
    }

    @Sendable private static func c22(_ context: ConformanceContext) async throws {
        let directory = try await context.directory()
        try await context.expect("openWrite into a missing directory", \.isNotFound) {
            try await context.fileSystem.writeFile(directory.appending("missing").appending("file"), bytes(1, 10))
        }
        for mode in [WriteOptions.Mode.create, .truncate] {
            try await context.expect("openWrite onto a directory with mode \(mode)", \.isADirectory) {
                try await context.fileSystem.writeFile(directory, bytes(1, 10), options: WriteOptions(mode: mode))
            }
        }
    }

    // MARK: - Cancellation

    /// Ends a looping call that ignores cancellation. The first call may be slow, so it has a limit of its own.
    private struct LoopLimit {
        static let firstCall = Duration.seconds(10)
        private var hasStarted = false
        private var deadline = ContinuousClock.now + firstCall

        var isReached: Bool { ContinuousClock.now >= deadline }

        mutating func callSucceeded() {
            if hasStarted { return }
            hasStarted = true
            deadline = .now + .seconds(2)
        }
    }

    private static let chunkSize = 64 * 1024

    @Sendable private static func c37(_ context: ConformanceContext) async throws {
        let seedFile = try context.seed(SeedTree.largeFile.name)
        try await requireCancellable(context, "read") { signal in
            try await readRepeatedly(context, seedFile, signal)
        }
        let path = try await context.directory().appending("file")
        try await requireCancellable(context, "write") { signal in
            try await writeRepeatedly(context, path, signal)
        }
    }

    /// Cancels `loop` once it has made its first successful call, which it reports through its argument.
    private static func requireCancellable(
        _ context: ConformanceContext, _ what: String,
        _ loop: @escaping @Sendable (_ signal: @Sendable () -> Void) async throws -> Void
    ) async throws {
        let (started, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task {
            // Also ends the wait below when the first call fails.
            defer { continuation.finish() }
            try await loop { continuation.yield() }
        }
        defer { task.cancel() }
        try await context.within(LoopLimit.firstCall, "the first \(what)") {
            for await _ in started { return }
        }
        task.cancel()
        let isCancelled: @Sendable (VFSError) -> Bool = { $0 == .cancelled }
        try await context.expect("a cancelled \(what)", isCancelled) {
            try await context.within(.seconds(1), "a cancelled \(what)") { try await task.value }
        }
        let seed = context.subject.seed
        do {
            _ = try await context.within(.seconds(10), "the call after a cancelled \(what)") {
                try await context.fileSystem.stat(seed, followSymlinks: true)
            }
        } catch VFSError.connectionLost {
        }
    }

    /// Returns only by throwing.
    private static func readRepeatedly(
        _ context: ConformanceContext, _ path: VFSPath, _ signal: @Sendable () -> Void
    ) async throws {
        var limit = LoopLimit()
        while true {
            try await context.withSource(path) { source in
                while try await source.read(upTo: chunkSize) != nil {
                    signal()
                    limit.callSucceeded()
                    try context.require(!limit.isReached, "read ignored cancellation")
                }
            }
            try context.require(!limit.isReached, "read ignored cancellation")
        }
    }

    /// Returns only by throwing.
    private static func writeRepeatedly(
        _ context: ConformanceContext, _ path: VFSPath, _ signal: @Sendable () -> Void
    ) async throws {
        var limit = LoopLimit()
        let chunk = bytes(1, chunkSize)
        var mode = WriteOptions.Mode.create
        while true {
            let sink = try await context.fileSystem.openWrite(path, options: WriteOptions(mode: mode))
            do {
                // 16 MiB, then start again, so that the file does not grow for as long as the loop runs.
                for _ in 0..<256 {
                    try await sink.write(chunk)
                    signal()
                    limit.callSucceeded()
                    try context.require(!limit.isReached, "write ignored cancellation")
                }
            } catch {
                await sink.abort()
                throw error
            }
            await sink.abort()
            mode = .truncate
        }
    }

    // MARK: - Resumption and publishing

    @Sendable private static func c44(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let path = try directory.appending("file")
        let continues = context.capabilities.sinkPublishesAtomically && context.capabilities.resumeWrite
        try context.require(!continues || context.subject.partSize != nil, "the subject has no partSize")
        let partSize = context.subject.partSize ?? chunkSize
        let content = bytes(1, 3 * partSize)
        try await abortedWrite(context, path, content.prefix(2 * partSize + partSize / 2), expectedSize: content.count)

        guard continues else {
            do {
                let offset = try await fileSystem.resumableWriteOffset(path)
                try context.require(offset == nil, "resumableWriteOffset is \(offset ?? 0), not nil")
            } catch VFSError.unsupported {
            }
            return
        }
        let other = try await fileSystem.resumableWriteOffset(directory.appending("other"))
        try context.require(other == nil, "a path without an interrupted write has offset \(other ?? 0)")
        let offset = try await fileSystem.resumableWriteOffset(path)
        try context.require(
            offset == UInt64(2 * partSize),
            "resumableWriteOffset is \(String(describing: offset)) after two parts of \(partSize) bytes")
        try await fileSystem.writeFile(
            path, Data(content.dropFirst(2 * partSize)),
            options: WriteOptions(mode: .resume(at: UInt64(2 * partSize))))
        try await requireFile(context, path, content)
    }

    @Sendable private static func c45(_ context: ConformanceContext) async throws {
        guard context.capabilities.sinkPublishesAtomically else {
            try context.skip("the sink does not publish atomically, so C18 applies")
        }
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let path = try directory.appending("file")
        let content = bytes(1, (context.subject.partSize ?? chunkSize) + 1)
        let isListed = { @Sendable in
            try await fileSystem.entries(directory).contains { $0.name == path.components.last }
        }
        let requireHidden = { @Sendable (when: String) in
            try await context.expect("stat \(when)", \.isNotFound) {
                _ = try await fileSystem.stat(path, followSymlinks: false)
            }
            let listed = try await isListed()
            try context.require(!listed, "the target is listed \(when)")
        }

        let sink = try await fileSystem.openWrite(path, options: WriteOptions(mode: .create))
        do {
            try await sink.write(content)
            try await requireHidden("while the sink is open")
        } catch {
            await sink.abort()
            throw error
        }
        await sink.abort()
        try await requireHidden("after abort")

        try await fileSystem.writeFile(path, content)
        try await requireFile(context, path, content)
        let listed = try await isListed()
        try context.require(listed, "the target is not listed after finish")
    }

    // MARK: - Helpers

    private static func abortedWrite(
        _ context: ConformanceContext, _ path: VFSPath, _ data: Data, expectedSize: Int
    ) async throws {
        let options = WriteOptions(mode: .create, expectedSize: UInt64(expectedSize))
        let sink = try await context.fileSystem.openWrite(path, options: options)
        do {
            try await sink.write(Data(data))
        } catch {
            await sink.abort()
            throw error
        }
        await sink.abort()
    }

    /// `stat` and `openRead` show a file with exactly this content.
    private static func requireFile(_ context: ConformanceContext, _ path: VFSPath, _ content: Data) async throws {
        let entry = try await context.fileSystem.stat(path, followSymlinks: false)
        try context.require(
            entry.kind == .file && entry.size == UInt64(content.count),
            "stat shows a \(entry.kind) of \(entry.size ?? 0) bytes, not a file of \(content.count)")
        try await context.requireContent(path, content)
    }
}
