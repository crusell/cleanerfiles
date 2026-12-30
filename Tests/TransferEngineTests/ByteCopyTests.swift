import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

private func name(_ byte: Character, _ count: Int) -> FileName {
    FileName(raw: Data(String(repeating: byte, count: count).utf8))
}

private let chunkSize = 4096

/// A source and a sink in one: it notes a read that starts while a write is in progress.
private actor OneAtATime: ByteSource, ByteSink {
    private var chunks: Int
    private var isWriting = false
    private(set) var reads = 0
    private(set) var writes = 0
    private(set) var overlaps = 0

    init(chunks: Int) {
        self.chunks = chunks
    }

    func read(upTo count: Int) async -> Data? {
        if isWriting { overlaps += 1 }
        reads += 1
        guard chunks > 0 else { return nil }
        chunks -= 1
        return Data(count: count)
    }

    func write(_ data: Data) async {
        isWriting = true
        // Gives a read that does not wait for this write the chance to start.
        for _ in 0..<100 { await Task.yield() }
        isWriting = false
        writes += 1
    }

    func close() async {}
    func finish() async {}
    func abort() async {}
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_DataPathPrimitives {
    // MARK: Temporary names

    @Test func aShortNameKeepsItsBytes() {
        let name = FileName(raw: Data("report.pdf".utf8))
        #expect(name.partName == FileName(raw: Data(".report.pdf.cfmpart".utf8)))
        #expect(name.oldName == FileName(raw: Data(".report.pdf.cfmold".utf8)))
    }

    @Test func aNameIsHashedOnlyAbove255Bytes() {
        #expect(name("a", 246).partName.raw == Data((".\(String(repeating: "a", count: 246)).cfmpart").utf8))
        #expect(name("a", 246).partName.raw.count == 255)
        #expect(name("a", 247).partName.raw.count == 29)
        #expect(name("a", 247).oldName.raw == Data((".\(String(repeating: "a", count: 247)).cfmold").utf8))
        #expect(name("a", 247).oldName.raw.count == 255)
        #expect(name("a", 255).oldName.raw.count == 28)
    }

    /// 64-bit FNV-1a, computed outside this package: the same in every process.
    @Test func theHashIsFNV1a() {
        #expect(name("a", 247).partName.raw == Data(".cfm-1d4db4a3fed17e6e.cfmpart".utf8))
        #expect(name("a", 255).partName.raw == Data(".cfm-7b04934eeef462a6.cfmpart".utf8))
        #expect(name("a", 255).oldName.raw == Data(".cfm-7b04934eeef462a6.cfmold".utf8))
    }

    @Test func theHashAlwaysHasSixteenDigits() {
        let long = FileName(raw: name("a", 250).raw + Data("0".utf8))
        #expect(long.partName.raw == Data(".cfm-0330213375874fcd.cfmpart".utf8))
    }

    @Test func aNameNeedNotBeUTF8() {
        let short = FileName(raw: Data([0xFF, 0x61, 0xFE]))
        #expect(short.partName.raw == Data(".".utf8) + Data([0xFF, 0x61, 0xFE]) + Data(".cfmpart".utf8))
        let long = FileName(raw: Data(repeating: 0xFF, count: 255))
        #expect(long.partName.raw == Data(".cfm-26ffaebb43e11a38.cfmpart".utf8))
    }

    // MARK: The copy loop

    @Test(arguments: [0, 1, chunkSize - 1, chunkSize, chunkSize + 1], [Int.max, 1000])
    func theCopyIsExact(size: Int, readLimit: Int) async throws {
        var generator = SeededGenerator(seed: 1)
        let content = Data((0..<size).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
        let fileSystem = InMemoryFileSystem()
        let from = try VFSPath.root.appending("from")
        let to = try VFSPath.root.appending("to")
        try await fileSystem.writeFile(from, content)
        let short = FaultyFileSystem(fileSystem, faults: [.shortReads(maxBytes: readLimit)])
        let source = try await short.openRead(from, offset: 0)
        let sink = try await fileSystem.openWrite(to, options: WriteOptions(mode: .create))
        let control = RunControl(speedLimit: nil)

        let count = try await copyBytes(from: source, to: sink, chunkSize: chunkSize, control: control)

        try await sink.finish()
        #expect(count == UInt64(size))
        #expect(control.bytesDone == UInt64(size))
        #expect(control.streamedBytes == UInt64(size))
        #expect(control.furthestByte == UInt64(size))
        #expect(try await fileSystem.readAll(to) == content)
    }

    @Test func aStopBetweenTwoChunksEndsTheCopy() async throws {
        let fileSystem = InMemoryFileSystem()
        let from = try VFSPath.root.appending("from")
        let to = try VFSPath.root.appending("to")
        try await fileSystem.writeFile(from, Data(count: 3 * chunkSize))
        let control = RunControl(speedLimit: nil)
        let stopping = FaultyFileSystem(
            fileSystem, faults: [.hook(.write, atBytes: UInt64(chunkSize)) { control.request(.pause) }])
        let source = try await fileSystem.openRead(from, offset: 0)
        let sink = try await stopping.openWrite(to, options: WriteOptions(mode: .create))

        await #expect(throws: CancellationError.self) {
            _ = try await copyBytes(from: source, to: sink, chunkSize: chunkSize, control: control)
        }

        #expect(control.bytesDone == UInt64(chunkSize))
        #expect(try await fileSystem.stat(to, followSymlinks: false).size == UInt64(chunkSize))
    }

    @Test func aReadNeverStartsWhileAWriteIsInProgress() async throws {
        let ends = OneAtATime(chunks: 8)

        let count = try await copyBytes(
            from: ends, to: ends, chunkSize: chunkSize, control: RunControl(speedLimit: nil))

        #expect(count == UInt64(8 * chunkSize))
        #expect(await ends.reads == 9)
        #expect(await ends.writes == 8)
        #expect(await ends.overlaps == 0)
    }

    /// Whether the stall watchdog watches the writes, and that it watches again after one, also one that failed.
    @Test(arguments: [false, true], [false, true])
    func aSinkWithItsOwnLimitsIsNotWatchedWhileItWrites(hasOwnLimits: Bool, fails: Bool) async throws {
        let time = ManualClock()
        let control = RunControl(speedLimit: nil, now: time.engineClock.now)
        control.isStreaming = true
        let sink = TakesAMinute(time, control, fails: fails)

        let copy = { () async throws -> UInt64 in
            try await copyBytes(
                from: OneAtATime(chunks: 1), to: sink, chunkSize: chunkSize, control: control,
                sinkHasOwnLimits: hasOwnLimits)
        }
        if fails {
            await #expect(throws: VFSError.connectionLost) { _ = try await copy() }
        } else {
            _ = try await copy()
        }

        #expect(await sink.idleWhileWriting == (hasOwnLimits ? nil : .zero))
        // After a write that was not watched, the time starts anew.
        #expect(control.idleSince == (hasOwnLimits || !fails ? .seconds(60) : .zero))
    }
}

/// A sink whose write takes a minute of `time`.
private actor TakesAMinute: ByteSink {
    private let time: ManualClock
    private let control: RunControl
    private let fails: Bool
    private(set) var idleWhileWriting: Duration?

    init(_ time: ManualClock, _ control: RunControl, fails: Bool) {
        self.time = time
        self.control = control
        self.fails = fails
    }

    func write(_ data: Data) throws {
        idleWhileWriting = control.idleSince
        time.advance(by: .seconds(60))
        if fails { throw VFSError.connectionLost }
    }

    func finish() {}
    func abort() {}
}
