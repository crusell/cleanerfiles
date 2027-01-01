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
        try await context.fileSystem.writeSized(path, content)
        try await requireFile(context, path, content)
        try await context.expect("create on an existing path", \.isAlreadyExists) {
            try await context.fileSystem.writeSized(path, bytes(2, 10))
        }
        try await requireFile(context, path, content)
    }

    @Sendable private static func c16(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        try await context.fileSystem.writeSized(path, bytes(1, 100_000))
        let shorter = bytes(2, 10)
        try await context.fileSystem.writeSized(path, shorter, options: WriteOptions(mode: .truncate))
        try await requireFile(context, path, shorter)
    }

    /// A sink that publishes atomically continues an interrupted write only (C44), never a finished file, also not
    /// when another interrupted write of the path is named.
    @Sendable private static func c17(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        let content = bytes(1, 150_000)
        let head = content.prefix(100_000)
        try await context.fileSystem.writeSized(path, Data(head))
        let resume = { @Sendable (offset: Int, data: Data) in
            try await context.fileSystem.writeSized(
                path, data, options: WriteOptions(mode: .resume(at: UInt64(offset))))
        }
        guard context.capabilities.resumeWrite, !context.capabilities.sinkPublishesAtomically else {
            try await context.expectUnsupported("openWrite with mode resume") {
                try await resume(head.count, Data(content.dropFirst(head.count)))
            }
            try await requireFile(context, path, Data(head))
            guard context.capabilities.resumeWrite else { return }
            return try await c17BesideAnUpload(context, path, Data(head))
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

    /// An interrupted write of one part beside the finished file: the length of the file must not continue it.
    private static func c17BesideAnUpload(_ context: ConformanceContext, _ path: VFSPath, _ file: Data) async throws {
        try context.require(context.subject.partSize != nil, "the subject has no partSize")
        let partSize = context.subject.partSize ?? chunkSize
        let id = try await interruptedUpload(
            context, path, bytes(3, partSize), mode: .truncate, expectedSize: 2 * partSize)
        let options = WriteOptions(mode: .resume(at: UInt64(file.count)), uploadID: id)
        try await context.expectUnsupported("resume of an upload at the length of the finished file") {
            try await context.fileSystem.writeSized(path, bytes(2, 10), options: options)
        }
        try await requireFile(context, path, file)
        try await requireOffset(context, path, id, partSize, "after a resume at another offset")
        try await giveUp(context, path, id)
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
            try await fileSystem.writeSized(path, content)
        } catch VFSError.alreadyExists {
            // The backend kept what it had, so it must be able to continue it.
            try context.require(context.capabilities.resumeWrite, "abort left a file that cannot be resumed")
            let offset = partial ?? 0
            try await fileSystem.writeSized(
                path, Data(content.dropFirst(Int(offset))), options: WriteOptions(mode: .resume(at: offset)))
        }
        try await requireFile(context, path, content)
    }

    @Sendable private static func c19(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("empty")
        try await context.fileSystem.writeSized(path, Data())
        try await requireFile(context, path, Data())
    }

    @Sendable private static func c20(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        // 2001-02-03 04:05:06 UTC: far from now, and not on a whole minute.
        let modified = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
        let content = bytes(1, 10)
        try await context.fileSystem.writeSized(path, content, options: WriteOptions(mode: .create, modified: modified))
        try await requireFile(context, path, content)
        guard context.capabilities.setModifiedOnWrite else { return }

        try context.requireModified(
            await context.fileSystem.stat(path, followSymlinks: false).modified, modified)
    }

    @Sendable private static func c21(_ context: ConformanceContext) async throws {
        let path = try await context.directory().appending("file")
        let mode: UInt16 = 0o751
        let content = bytes(1, 10)
        try await context.fileSystem.writeSized(path, content, options: WriteOptions(mode: .create, permissions: mode))
        try await requireFile(context, path, content)
        guard context.capabilities.posixPermissions else { return }

        try context.requireMode(
            await context.fileSystem.stat(path, followSymlinks: false).permissions?.mode, mode)
    }

    @Sendable private static func c22(_ context: ConformanceContext) async throws {
        let directory = try await context.directory()
        let file = try directory.appending("missing").appending("file")
        if context.subject.hasImpliedFolders {
            try await context.fileSystem.writeSized(file, bytes(1, 10))
            try await context.requireContent(file, bytes(1, 10))
        } else {
            try await context.expect("openWrite into a missing directory", \.isNotFound) {
                try await context.fileSystem.writeSized(file, bytes(1, 10))
            }
        }
        for mode in [WriteOptions.Mode.create, .truncate] {
            try await context.expect("openWrite onto a directory with mode \(mode)", \.isADirectory) {
                try await context.fileSystem.writeSized(directory, bytes(1, 10), options: WriteOptions(mode: mode))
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
            // The size of one round, for a backend that needs it (legacy SCP); the round is given up before its end.
            let options = WriteOptions(mode: mode, expectedSize: UInt64(256 * chunkSize))
            let sink = try await context.fileSystem.openWrite(path, options: options)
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

    /// Where the sink publishes and resumes, the steps are in this order, because some servers (Garage) drop the other
    /// uploads of a key when one is completed.
    @Sendable private static func c44(_ context: ConformanceContext) async throws {
        let fileSystem = context.fileSystem
        let directory = try await context.directory()
        let path = try directory.appending("file")
        let continues = context.capabilities.sinkPublishesAtomically && context.capabilities.resumeWrite
        try context.require(!continues || context.subject.partSize != nil, "the subject has no partSize")
        let partSize = context.subject.partSize ?? chunkSize
        guard continues else { return try await c44WithoutUploads(context, path, partSize) }

        // Three interrupted uploads of one key, newest last: two parts and a half of another content each.
        let contents = (1...3).map { bytes(UInt64($0), 3 * partSize) }
        let held = 2 * partSize
        var ids: [String] = []
        for content in contents {
            ids.append(
                try await interruptedUpload(
                    context, path, content.prefix(held + partSize / 2), mode: .create, expectedSize: content.count))
        }
        let (a, b, c) = (ids[0], ids[1], ids[2])
        try context.require(Set(ids).count == 3, "three uploads do not have three ids")

        for (id, name) in zip(ids, ["the first", "the second", "the third"]) {
            try await requireOffset(context, path, id, held, "for \(name) of three uploads")
        }
        try await requireOffset(context, path, UUID().uuidString, nil, "for an unknown upload")
        try await requireOffset(context, directory.appending("other"), a, nil, "for the upload of another path")

        // Without an id nothing is continued and nothing is dropped.
        try await context.expectUnsupported("resume without an uploadID") {
            let unnamed = WriteOptions(mode: .resume(at: UInt64(held)), expectedSize: UInt64(contents[0].count))
            await (try await fileSystem.openWrite(path, options: unnamed)).abort()
        }
        await (try await fileSystem.openWrite(path, options: WriteOptions(mode: .truncate))).abort()
        for id in ids {
            try await requireOffset(context, path, id, held, "after truncate without an uploadID")
        }

        try await giveUp(context, path, c)
        try await requireOffset(context, path, c, nil, "for an upload that was given up")
        try await requireOffset(context, path, a, held, "after another upload was given up")
        try await requireOffset(context, path, b, held, "after another upload was given up")

        // B is still there and newer.
        let options = WriteOptions(
            mode: .resume(at: UInt64(held)), expectedSize: UInt64(contents[0].count), uploadID: a)
        let sink = try await fileSystem.openWrite(path, options: options)
        do {
            let resumed = await sink.uploadID
            try context.require(resumed == a, "a resumed sink does not have the upload that it was given")
            try await sink.write(Data(contents[0].dropFirst(held)))
            try await sink.finish()
        } catch {
            await sink.abort()
            throw error
        }
        try await requireFile(context, path, contents[0])
        // Nothing is expected of B now. This only cleans up.
        try? await giveUp(context, path, b)
    }

    /// A sink that does not both publish and resume names nothing.
    private static func c44WithoutUploads(_ context: ConformanceContext, _ path: VFSPath, _ partSize: Int) async throws
    {
        let content = bytes(1, 3 * partSize)
        let options = WriteOptions(mode: .create, expectedSize: UInt64(content.count))
        let sink = try await context.fileSystem.openWrite(path, options: options)
        let written: String?
        do {
            try await sink.write(Data(content.prefix(2 * partSize + partSize / 2)))
            written = await sink.uploadID
        } catch {
            await sink.abort()
            throw error
        }
        await sink.abort()
        let aborted = await sink.uploadID
        try context.require(written == nil && aborted == nil, "the sink has an uploadID")
        do {
            let offset = try await context.fileSystem.resumableWriteOffset(path, uploadID: UUID().uuidString)
            try context.require(offset == nil, "resumableWriteOffset is \(offset ?? 0), not nil")
        } catch VFSError.unsupported {
        }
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

        try await fileSystem.writeSized(path, content)
        try await requireFile(context, path, content)
        let listed = try await isListed()
        try context.require(listed, "the target is not listed after finish")
    }

    // MARK: - Helpers

    /// Returns the `uploadID` of the sink after the write and after `abort`.
    @discardableResult
    private static func abortedWrite(
        _ context: ConformanceContext, _ path: VFSPath, _ data: Data, mode: WriteOptions.Mode = .create,
        expectedSize: Int
    ) async throws -> (written: String?, aborted: String?) {
        let options = WriteOptions(mode: mode, expectedSize: UInt64(expectedSize))
        let sink = try await context.fileSystem.openWrite(path, options: options)
        let written: String?
        do {
            try await sink.write(Data(data))
            written = await sink.uploadID
        } catch {
            await sink.abort()
            throw error
        }
        await sink.abort()
        return (written, await sink.uploadID)
    }

    /// Writes `data`, aborts and returns the id of the upload, which the sink has once a part is stored.
    private static func interruptedUpload(
        _ context: ConformanceContext, _ path: VFSPath, _ data: Data, mode: WriteOptions.Mode, expectedSize: Int
    ) async throws -> String {
        let (written, aborted) = try await abortedWrite(context, path, data, mode: mode, expectedSize: expectedSize)
        try context.require(written != nil, "a sink that has stored a part has no uploadID")
        try context.require(aborted == written, "abort changed the uploadID of a sink that keeps parts")
        return written ?? ""
    }

    /// Drops the upload, as `TransferEngine` does before it starts again.
    private static func giveUp(_ context: ConformanceContext, _ path: VFSPath, _ id: String) async throws {
        let options = WriteOptions(mode: .truncate, uploadID: id)
        await (try await context.fileSystem.openWrite(path, options: options)).abort()
    }

    /// The id is not put into the message.
    private static func requireOffset(
        _ context: ConformanceContext, _ path: VFSPath, _ id: String, _ expected: Int?, _ when: String
    ) async throws {
        let offset = try await context.fileSystem.resumableWriteOffset(path, uploadID: id)
        let says = offset.map { "\($0)" } ?? "nil"
        let should = expected.map { "\($0)" } ?? "nil"
        try context.require(
            offset == expected.map(UInt64.init), "resumableWriteOffset \(when) is \(says), not \(should)")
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
