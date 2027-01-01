import Foundation
import TestSupport
import Testing
import VFS

private let error = VFSError.connectionLost

private func path(_ string: String) throws -> VFSPath {
    try VFSPath(components: [FileName(raw: Data(string.utf8))])
}

private let content = SeededContent(seed: 1).bytes(at: 0, count: 10_000)

/// An in-memory file system with a file "f" and a directory "d".
private func filled() async throws -> InMemoryFileSystem {
    let fs = InMemoryFileSystem()
    try await fs.writeFile(path("f"), content)
    try await fs.createDirectory(path("d"))
    return fs
}

/// Performs `operation` once.
private func perform(_ operation: FaultyFileSystem.Operation, on fs: FaultyFileSystem) async throws {
    switch operation {
    case .capabilities: _ = try await fs.capabilities(at: .root)
    case .list: for try await _ in fs.list(.root) {}
    case .stat: _ = try await fs.stat(path("f"), followSymlinks: true)
    case .makeName: _ = try await fs.makeName("n")
    case .openRead: await (try await fs.openRead(path("f"), offset: 0)).close()
    case .openWrite:
        await (try await fs.openWrite(path("w"), options: WriteOptions(mode: .truncate))).abort()
    case .createDirectory: try await fs.createDirectory(path("new-\(UUID().uuidString)"))
    case .remove: try await fs.remove(path("d"))
    case .rename: try await fs.rename(path("f"), to: path("g"), overwrite: false)
    case .setAttributes: try await fs.setAttributes(path("f"), AttributeChanges(permissions: 0o600))
    case .copyWithinFileSystem: try await fs.copyWithinFileSystem(path("f"), to: path("copy"), progress: nil)
    case .checksum: _ = try await fs.checksum(path("f"), algorithm: .sha256)
    case .freeSpace: _ = try await fs.freeSpace(at: .root)
    case .trash: _ = try await fs.trash(path("f"))
    case .removeMany: _ = try await fs.removeMany([path("f")])
    case .resumableWriteOffset: _ = try await fs.resumableWriteOffset(path("f"), uploadID: "id")
    case .createSymlink: try await fs.createSymlink(at: path("link"), target: "f")
    case .read:
        let source = try await fs.openRead(path("f"), offset: 0)
        _ = try await source.read(upTo: 1)
        await source.close()
    case .write:
        let sink = try await fs.openWrite(path("w"), options: WriteOptions(mode: .truncate))
        try await sink.write(content)
        await sink.abort()
    case .finish:
        let sink = try await fs.openWrite(path("w"), options: WriteOptions(mode: .truncate))
        try await sink.finish()
    }
}

/// Reads to the end or to the first error, and returns what each read gave.
private func chunks(_ source: any ByteSource, upTo count: Int) async -> (chunks: [Data], error: VFSError?) {
    var result: [Data] = []
    do {
        while let data = try await source.read(upTo: count) {
            result.append(data)
        }
    } catch let failure {
        return (result, failure as? VFSError)
    }
    return (result, nil)
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_FaultyFileSystem {
    /// Each operation is performed once first, so the optional ones are shown to be forwarded.
    @Test(arguments: FaultyFileSystem.Operation.allCases)
    func forwardsAndFailsTheNthCall(_ operation: FaultyFileSystem.Operation) async throws {
        try await perform(operation, on: FaultyFileSystem(filled(), faults: []))

        let fs = FaultyFileSystem(
            try await filled(), faults: [.failCall(operation, number: 2, with: .serverBusy())])
        try await perform(operation, on: fs)
        await #expect(throws: VFSError.serverBusy()) { try await perform(operation, on: fs) }
        // These change the tree, so they cannot be made a third time.
        let once: [FaultyFileSystem.Operation] = [
            .remove, .rename, .trash, .removeMany, .copyWithinFileSystem, .createSymlink,
        ]
        if !once.contains(operation) {
            try await perform(operation, on: fs)
        }
    }

    @Test func forwardsTheKindTheUploadIDAndTheNameOfASink() async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.sinkPublishesAtomically = true
        let base = InMemoryFileSystem(capabilities: capabilities, partSize: 4)
        try await base.createDirectory(path("d"))
        let fs = FaultyFileSystem(base, faults: [.failCall(.remove, number: 3, with: .serverBusy())])

        let sink = try await fs.openWrite(path("u"), options: WriteOptions(mode: .create))
        try await sink.write(Data("abcd".utf8))
        await sink.abort()
        let id = try #require(await sink.uploadID)
        #expect(try await fs.resumableWriteOffset(path("u"), uploadID: id) == 4)

        // Both forms of remove are counted as one operation.
        let directory = try path("d")
        await #expect(throws: VFSError.isADirectory(directory)) { try await fs.remove(directory, isDirectory: false) }
        try await fs.remove(directory, isDirectory: true)
        await #expect(throws: VFSError.serverBusy()) { try await fs.remove(directory) }
    }

    @Test func forwardsTheIdentifier() {
        let id = FileSystemID.connection(UUID())
        #expect(FaultyFileSystem(InMemoryFileSystem(id: id), faults: []).id == id)
    }

    @Test func countsConcurrentCalls() async throws {
        let fs = FaultyFileSystem(try await filled(), faults: [.failCall(.stat, number: 50, with: error)])
        let failures = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<100 {
                group.addTask {
                    do {
                        try await perform(.stat, on: fs)
                        return 0
                    } catch {
                        return 1
                    }
                }
            }
            return await group.reduce(0, +)
        }
        #expect(failures == 1)
    }

    @Test(arguments: [0, 1, 1_000, 2_500, 10_000])
    func failsAReadAfterAByteCount(_ limit: Int) async throws {
        let fs = FaultyFileSystem(try await filled(), faults: [.failRead(afterBytes: UInt64(limit), with: error)])
        // The count is per opened source.
        for _ in 0..<2 {
            let source = try await fs.openRead(path("f"), offset: 0)
            let result = await chunks(source, upTo: 1_000)
            await source.close()
            #expect(result.chunks.reduce(Data(), +) == content.prefix(limit))
            #expect(result.error == error)
        }
    }

    @Test(arguments: [0, 1, 1_000, 2_500])
    func failsAWriteAfterAByteCount(_ limit: Int) async throws {
        let inner = InMemoryFileSystem()
        let fs = FaultyFileSystem(inner, faults: [.failWrite(afterBytes: UInt64(limit), with: error)])
        for name in ["a", "b"] {
            let sink = try await fs.openWrite(path(name), options: WriteOptions(mode: .create))
            await #expect(throws: error) {
                for start in stride(from: 0, to: content.count, by: 1_000) {
                    try await sink.write(content[start..<start + 1_000])
                }
            }
            try await sink.finish()
            #expect(try await inner.readAll(path(name)) == content.prefix(limit))
        }
    }

    @Test func delaysACallThroughTheSleepClosure() async throws {
        let slept = Recorder<Duration>()
        let fs = FaultyFileSystem(
            try await filled(), faults: [.delay(.stat, by: .seconds(3_600)), .delay(.read, by: .seconds(1))],
            sleep: { slept.append($0) })
        try await perform(.makeName, on: fs)
        #expect(slept.values.isEmpty)
        try await perform(.stat, on: fs)
        try await perform(.read, on: fs)
        #expect(slept.values == [.seconds(3_600), .seconds(1)])
    }

    @Test func returnsShortReads() async throws {
        let fs = FaultyFileSystem(try await filled(), faults: [.shortReads(maxBytes: 300)])
        let source = try await fs.openRead(path("f"), offset: 0)
        let result = await chunks(source, upTo: 4_096)
        await source.close()
        #expect(result.chunks.allSatisfy { $0.count <= 300 })
        #expect(result.chunks.reduce(Data(), +) == content)
        #expect(result.error == nil)
    }

    @Test(arguments: [0, 2_500, 10_000])
    func runsAHookOncePerReadStream(_ count: Int) async throws {
        let calls = Recorder<Int>()
        let fs = FaultyFileSystem(
            try await filled(), faults: [.hook(.read, atBytes: UInt64(count)) { calls.append(1) }])
        for round in 1...2 {
            let source = try await fs.openRead(path("f"), offset: 0)
            var all = Data()
            while let data = try await source.read(upTo: 1_000) {
                all.append(data)
                // A read ends at the count, so the hook runs exactly there.
                #expect(all.count <= count || all.count - data.count >= count)
                #expect(calls.values.count == (all.count >= count ? round : round - 1))
            }
            await source.close()
            #expect(all == content)
            #expect(calls.values.count == round)
        }
    }

    @Test(arguments: [0, 2_500, 10_000])
    func runsAHookOncePerWriteStream(_ count: Int) async throws {
        let inner = InMemoryFileSystem()
        let calls = Recorder<Int>()
        let written = Recorder<Data>()
        let spy = FaultyFileSystem(
            inner, faults: [.hook(.write, atBytes: UInt64(count)) { calls.append(written.values.count) }])
        for name in ["a", "b"] {
            let sink = try await spy.openWrite(path(name), options: WriteOptions(mode: .create))
            try await sink.write(content)
            written.append(content)
            try await sink.write(content)
            try await sink.finish()
            #expect(try await inner.readAll(path(name)) == content + content)
        }
        // Reached during the first write of each stream.
        #expect(calls.values == [0, 1])
    }

    @Test func aWriteReachesTheHookWithExactlyThatManyBytesForwarded() async throws {
        let forwarded = Recorder<Int>()
        let recorder = FaultyFileSystem(
            InMemoryFileSystem(),
            faults: [.hook(.write, atBytes: 2_500) { forwarded.append(-1) }])
        // The inner wrapper sees the pieces the outer one forwards.
        let outer = FaultyFileSystem(recorder, faults: [.failWrite(afterBytes: 2_500, with: error)])
        let sink = try await outer.openWrite(path("a"), options: WriteOptions(mode: .create))
        await #expect(throws: error) { try await sink.write(content) }
        #expect(forwarded.values == [-1])
    }

    @Test func aFailingListDeliversItsErrorThroughTheStream() async throws {
        let fs = FaultyFileSystem(try await filled(), faults: [.failCall(.list, number: 1, with: error)])
        let stream = fs.list(.root)
        await #expect(throws: error) { for try await _ in stream {} }
    }
}
