import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_PooledFileSystem {
    /// "begin", "failed <error>" and "end", in order.
    private let events = Recorder<String>()

    private func pooled(_ base: any FileSystem) -> PooledFileSystem {
        PooledFileSystem(
            base,
            begin: { [events] in
                events.append("begin")
                return Token { events.append("end") }
            },
            failed: { [events] in events.append("failed \($0)") })
    }

    private func failed(_ error: VFSError) -> [String] { ["begin", "failed \(error)", "end"] }

    private func path(_ name: String) throws -> VFSPath { try VFSPath.root.appending(name) }

    /// A tree with three empty files.
    private func tree() async throws -> InMemoryFileSystem {
        let fileSystem = InMemoryFileSystem(listBatchSize: 1)
        for name in ["a", "b", "c"] {
            try await fileSystem.openWrite(path(name), options: WriteOptions(mode: .create)).finish()
        }
        return fileSystem
    }

    @Test func everyMemberReachesTheBase() async throws {
        let spy = Spy()
        let fileSystem = pooled(spy)
        let from = try path("a")
        let to = try path("b")

        #expect(fileSystem.id == spy.id)
        _ = try await fileSystem.capabilities(at: from)
        for try await _ in fileSystem.list(.root) {}
        _ = try await fileSystem.stat(from, followSymlinks: true)
        _ = try await fileSystem.makeName("a")
        let source = try await fileSystem.openRead(from, offset: 0)
        _ = try await source.read(upTo: 1)
        await source.close()
        let sink = try await fileSystem.openWrite(to, options: WriteOptions(mode: .create))
        try await sink.write(Data([1]))
        try await sink.finish()
        await sink.abort()
        #expect(await sink.leavesGap)
        #expect(await sink.uploadID == "upload")
        try await fileSystem.createDirectory(from)
        try await fileSystem.remove(from)
        try await fileSystem.remove(from, isDirectory: true)
        try await fileSystem.rename(from, to: to, overwrite: true)
        try await fileSystem.setAttributes(from, AttributeChanges())
        try await fileSystem.copyWithinFileSystem(from, to: to, progress: nil)
        _ = try await fileSystem.checksum(from, algorithm: .sha1)
        _ = try await fileSystem.freeSpace(at: from)
        _ = try await fileSystem.trash(from)
        _ = try await fileSystem.removeMany([from])
        _ = try await fileSystem.resumableWriteOffset(from, uploadID: "upload")
        try await fileSystem.createSymlink(at: from, target: "b")

        #expect(
            spy.calls.values == [
                "capabilities", "list", "stat", "makeName", "openRead", "read", "close", "openWrite", "write",
                "finish", "abort", "leavesGap", "uploadID", "createDirectory", "remove", "remove(isDirectory:)",
                "rename", "setAttributes", "copyWithinFileSystem", "checksum", "freeSpace", "trash", "removeMany",
                "resumableWriteOffset", "createSymlink",
            ])
        // Every activity that began has ended, and nothing failed.
        #expect(events.values.filter { $0 == "begin" }.count == events.values.filter { $0 == "end" }.count)
        #expect(!events.values.contains { $0.hasPrefix("failed") })
    }

    @Test(arguments: [VFSError.connectionLost, .timedOut, .cancelled])
    func aFailureIsReportedBeforeTheActivityEnds(error: VFSError) async throws {
        let fileSystem = pooled(
            FaultyFileSystem(try await tree(), faults: [.failCall(.stat, number: 1, with: error)]))
        await #expect(throws: error) { try await fileSystem.stat(path("a"), followSymlinks: true) }
        #expect(events.values == failed(error))
    }

    @Test func aCancellationErrorIsReportedAsCancelledAndThrownUnchanged() async throws {
        let fileSystem = pooled(Spy(failure: CancellationError()))
        await #expect(throws: CancellationError.self) { try await fileSystem.createDirectory(path("a")) }
        #expect(events.values == failed(.cancelled))
    }

    @Test func aListingIsActiveUntilItEnds() async throws {
        let fileSystem = pooled(try await tree())
        var names = 0
        for try await batch in fileSystem.list(.root) {
            names += batch.count
            #expect(events.values == ["begin"])
        }
        #expect(names == 3)
        #expect(events.values == ["begin", "end"])
    }

    @Test func aListingThatFails() async throws {
        let fileSystem = pooled(
            FaultyFileSystem(try await tree(), faults: [.failCall(.list, number: 1, with: .connectionLost)]))
        await #expect(throws: VFSError.connectionLost) { for try await _ in fileSystem.list(.root) {} }
        #expect(events.values == failed(.connectionLost))
    }

    @Test func aCancelledListing() async throws {
        let (started, startedSink) = AsyncStream.makeStream(of: Void.self)
        let fileSystem = pooled(
            FaultyFileSystem(
                try await tree(), faults: [.delay(.list, by: .zero)],
                sleep: { _ in
                    startedSink.yield()
                    try await Task.sleep(for: .seconds(600))
                }))
        let task = Task { for try await _ in fileSystem.list(.root) {} }
        _ = await started.first { _ in true }
        task.cancel()
        _ = await task.result
        #expect(events.values == failed(.cancelled))
    }

    @Test func aListingThatIsDroppedHalfRead() async throws {
        let fileSystem = pooled(try await tree())
        try await readOneBatch(fileSystem)
        #expect(events.values == failed(.cancelled))
    }

    @Test func aListingPullsOnlyWhatIsAskedFor() async throws {
        let spy = Spy()
        let fileSystem = pooled(spy)
        try await readOneBatch(fileSystem)
        #expect(spy.pulls.values.count == 1)
    }

    private func readOneBatch(_ fileSystem: PooledFileSystem) async throws {
        for try await _ in fileSystem.list(.root) { break }
    }

    @Test func aSourceIsActiveUntilItIsClosed() async throws {
        let fileSystem = pooled(try await tree())
        let source = try await fileSystem.openRead(path("a"), offset: 0)
        #expect(events.values == ["begin"])
        #expect(try await source.read(upTo: 1) == nil)
        await source.close()
        #expect(events.values == ["begin", "end"])
    }

    @Test func aSourceAndASinkThatAreReleased() async throws {
        let fileSystem = pooled(try await tree())
        _ = try await fileSystem.openRead(path("a"), offset: 0)
        _ = try await fileSystem.openWrite(path("d"), options: WriteOptions(mode: .create))
        #expect(events.values == ["begin", "end", "begin", "end"])
    }

    @Test func aFailedReadAndWrite() async throws {
        let fileSystem = pooled(
            FaultyFileSystem(
                try await tree(),
                faults: [.failRead(afterBytes: 0, with: .timedOut), .failWrite(afterBytes: 0, with: .connectionLost)]))
        let source = try await fileSystem.openRead(path("a"), offset: 0)
        await #expect(throws: VFSError.timedOut) { try await source.read(upTo: 1) }
        await source.close()
        #expect(events.values == failed(.timedOut))
        let sink = try await fileSystem.openWrite(path("d"), options: WriteOptions(mode: .create))
        await #expect(throws: VFSError.connectionLost) { try await sink.write(Data([1])) }
        await sink.abort()
        #expect(Array(events.values.suffix(3)) == failed(.connectionLost))
    }
}

private final class Token: Sendable {
    private let end: @Sendable () -> Void
    init(_ end: @escaping @Sendable () -> Void) { self.end = end }
    deinit { end() }
}

/// Records which member was called. Every call succeeds, unless there is a `failure`.
private struct Spy: FileSystem {
    let calls = Recorder<String>()
    let pulls = Recorder<Void>()
    var failure: (any Error)?

    var id: FileSystemID { .local }

    private func call(_ name: String) throws {
        calls.append(name)
        if let failure { throw failure }
    }

    private var entry: Entry {
        get throws {
            Entry(name: FileName(raw: Data("a".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
        }
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try call("capabilities")
        return .inMemoryDefault
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> {
        calls.append("list")
        return AsyncThrowingStream { [pulls] in
            pulls.append(())
            return pulls.values.count > 2 ? nil : []
        }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try call("stat")
        return try entry
    }

    func makeName(_ display: String) async throws -> FileName {
        try call("makeName")
        return FileName(raw: Data(display.utf8))
    }

    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try call("openRead")
        return Source(calls: calls)
    }

    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try call("openWrite")
        return Sink(calls: calls)
    }

    func createDirectory(_ path: VFSPath) async throws { try call("createDirectory") }
    func remove(_ path: VFSPath) async throws { try call("remove") }
    func remove(_ path: VFSPath, isDirectory: Bool) async throws { try call("remove(isDirectory:)") }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws { try call("rename") }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws { try call("setAttributes") }

    func copyWithinFileSystem(
        _ from: VFSPath, to: VFSPath, progress: (@Sendable (_ bytesDone: UInt64) -> Void)?
    ) async throws {
        try call("copyWithinFileSystem")
    }

    func checksum(_ path: VFSPath, algorithm: ChecksumAlgorithm) async throws -> Data {
        try call("checksum")
        return Data()
    }

    func freeSpace(at path: VFSPath) async throws -> UInt64 {
        try call("freeSpace")
        return 0
    }

    func trash(_ path: VFSPath) async throws -> VFSPath? {
        try call("trash")
        return nil
    }

    func removeMany(_ paths: [VFSPath]) async throws -> [VFSPath: VFSError] {
        try call("removeMany")
        return [:]
    }

    func resumableWriteOffset(_ path: VFSPath, uploadID: String) async throws -> UInt64? {
        try call("resumableWriteOffset")
        return nil
    }

    func createSymlink(at path: VFSPath, target: String) async throws { try call("createSymlink") }

    private struct Source: ByteSource {
        let calls: Recorder<String>
        func read(upTo count: Int) async throws -> Data? {
            calls.append("read")
            return nil
        }
        func close() async { calls.append("close") }
    }

    private struct Sink: ByteSink {
        let calls: Recorder<String>
        func write(_ data: Data) async throws { calls.append("write") }
        func finish() async throws { calls.append("finish") }
        func abort() async { calls.append("abort") }
        var leavesGap: Bool {
            get async {
                calls.append("leavesGap")
                return true
            }
        }
        var uploadID: String? {
            get async {
                calls.append("uploadID")
                return "upload"
            }
        }
    }
}
