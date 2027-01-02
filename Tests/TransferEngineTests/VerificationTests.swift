import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = 16
private let new = bytes(52, seed: 1)
private let old = bytes(20, seed: 2)

/// What is checked of a copy (transfers.md section 10).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Verification {
    /// `/from/file` to `/to/file` on another file system.
    private struct Case {
        let source: InMemoryFileSystem
        let destination: InMemoryFileSystem
        var recordedSource: RecordingFileSystem
        var recorded: RecordingFileSystem
        var level: VerificationLevel?
        var moves = false
        var replaces = false
        var setup: ItemCopySetup

        init(
            _ level: VerificationLevel? = nil, from: Capabilities = .inMemoryDefault,
            to: Capabilities = .inMemoryDefault
        ) async throws {
            source = try await fromAndTo(.local, from)
            try await source.put(new, at: "from/file")
            destination = try await fromAndTo(far, to)
            recordedSource = RecordingFileSystem(source)
            recorded = RecordingFileSystem(destination)
            self.level = level
            setup = ItemCopySetup(
                source: recordedSource, try path("from/file"), destination: recorded, try path("to/file"))
        }

        mutating func run() async throws -> ItemDetails {
            setup.source = recordedSource
            setup.destination = recorded
            setup.removesSource = moves
            setup.policy = replaces ? .overwrite : .ask
            if let level { setup.asks = { $0.verification = level } }
            return try await setup.run(chunkSize: chunk)
        }

        /// The first `times` that the copy is looked at with `operation`, it holds other bytes, as many as before.
        mutating func damage(before operation: FaultyFileSystem.Operation, times: Int) {
            let count = Watched(0)
            recorded.before = { [destination] call in
                guard call.operation == operation, count.value < times else { return }
                count.update { $0 += 1 }
                try await destination.writeFile(
                    call.paths[0], bytes(new.count, seed: 9), options: WriteOptions(mode: .truncate))
            }
        }
    }

    private static let publishing = capabilities {
        $0.sinkPublishesAtomically = true
        $0.atomicRename = false
    }

    // MARK: Size

    @Test func theSizeIsCheckedByDefaultBeforeTheFileHasItsName() async throws {
        var copy = try await Case()
        #expect(try await copy.run().verification == .passed)
        let part = try path("to/.file.cfmpart")
        let calls = copy.recorded.calls
        let finish = try #require(calls.firstIndex { $0.operation == .finish })
        let look = try #require(calls[finish...].firstIndex { $0.operation == .stat && $0.paths == [part] })
        #expect(look < (try #require(calls.firstIndex { $0.operation == .rename })))
        #expect(copy.recorded.calls(.checksum).isEmpty)
        #expect(copy.recorded.calls(.openRead).isEmpty)
    }

    /// Without verification a move still knows the size before it removes the source.
    @Test(arguments: [false, true])
    func nothingIsCheckedIfNothingIsAskedFor(moves: Bool) async throws {
        var copy = try await Case(VerificationLevel.none)
        copy.moves = moves
        #expect(try await copy.run().verification == (moves ? .passed : .notRun))
        #expect(try await copy.source.content("from/file") == (moves ? nil : new))
    }

    @Test(arguments: [VerificationLevel.size, .checksum, .readBack], [false, true])
    func aDestinationThatDoesNotSayTheSize(_ level: VerificationLevel, moves: Bool) async throws {
        var copy = try await Case(level, to: capabilities { $0.checksums = [] })
        copy.moves = moves
        copy.recorded.stated = { _, entry in
            Entry(name: entry.name, kind: entry.kind, isHidden: false, backendSpecific: [:])
        }
        if moves {
            await #expect(throws: VFSError.copySizeUnknown) { _ = try await copy.run() }
            #expect(try await copy.source.content("from/file") == new)
            #expect(try await copy.destination.content("to/file") == nil)
        } else {
            let details = try await copy.run()
            #expect(details.verification == (level == .readBack ? .passed : .downgraded(reason: "sizeUnknown")))
            #expect(try await copy.destination.content("to/file") == new)
        }
    }

    // MARK: Checksums

    @Test(
        arguments: [
            ([.crc32, .md5, .sha1, .sha256], [.sha256, .crc32], .sha256), ([.sha1, .md5], [.md5, .sha1], .sha1),
            ([.md5, .crc32c], [.crc32, .crc32c, .md5], .md5), ([.crc32, .crc32c], [.crc32, .crc32c], .crc32c),
            ([.sha256, .crc32], [.sha1, .crc32], .crc32), ([.sha256], [.md5], nil), ([.sha256], [], nil),
        ] as [(Set<ChecksumAlgorithm>, Set<ChecksumAlgorithm>, ChecksumAlgorithm?)])
    func theStrongestCommonChecksumIsUsed(
        source: Set<ChecksumAlgorithm>, destination: Set<ChecksumAlgorithm>, expected: ChecksumAlgorithm?
    ) async throws {
        var copy = try await Case(
            .checksum, from: capabilities { $0.checksums = source }, to: capabilities { $0.checksums = destination })
        let details = try await copy.run()
        #expect(details.verification == (expected == nil ? .downgraded(reason: "noCommonChecksum") : .passed))
        #expect(copy.recordedSource.algorithms == (expected.map { [$0] } ?? []))
        #expect(copy.recorded.algorithms == (expected.map { [$0] } ?? []))
    }

    @Test(arguments: [false, true])
    func aChecksumThatOneSideCannotGive(isSource: Bool) async throws {
        var copy = try await Case(.checksum)
        if isSource { copy.recordedSource.unsupported = [.checksum] } else { copy.recorded.unsupported = [.checksum] }
        #expect(try await copy.run().verification == .downgraded(reason: "noCommonChecksum"))
        #expect(try await copy.destination.content("to/file") == new)
    }

    @Test(arguments: [VerificationLevel.size, .checksum, .readBack])
    func aCopyThatTheServerMakesIsCheckedBySize(_ level: VerificationLevel) async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/file")
        let recorded = RecordingFileSystem(memory)
        var setup = ItemCopySetup(
            source: recorded, try path("from/file"), destination: recorded, try path("to/file"))
        setup.asks = { $0.verification = level }
        let details = try await setup.run()
        #expect(details.wasServerSide)
        #expect(details.verification == (level == .size ? .passed : .downgraded(reason: "serverSideCopy")))
        #expect(recorded.algorithms.isEmpty)
        #expect(recorded.calls(.openRead).isEmpty)
    }

    // MARK: Reading back

    /// The two sides give their bytes in different portions.
    @Test func whatIsReadBackIsCompared() async throws {
        var copy = try await Case(.readBack)
        copy.recorded = RecordingFileSystem(
            FaultyFileSystem(copy.destination, faults: [.shortReads(maxBytes: 7)]))
        #expect(try await copy.run().verification == .passed)
        #expect(copy.recordedSource.calls(.openRead).count == 2)
        #expect(copy.recorded.calls(.openRead).count == 1)
        #expect(copy.recordedSource.openStreams == 0)
        #expect(copy.recorded.openStreams == 0)
        #expect(copy.setup.control.bytesDone == UInt64(new.count))
    }

    @Test func aCancelledComparisonPublishesNothing() async throws {
        var copy = try await Case(.readBack)
        let control = copy.setup.control
        copy.recorded.before = { if $0.operation == .openRead { control.request(.cancel) } }
        await #expect(throws: CancellationError.self) { _ = try await copy.run() }
        #expect(try await copy.destination.content("to/file") == nil)
        #expect(copy.recordedSource.openStreams == 0)
        #expect(copy.recorded.openStreams == 0)
    }

    /// A log that is written to all the time.
    @Test(arguments: [false, true])
    func aSourceThatGrowsWhileTheSystemCopiesIt(moves: Bool) async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/file")
        var recorded = RecordingFileSystem(memory)
        recorded.before = {
            guard $0.operation == .copyWithinFileSystem else { return }
            let length = try await memory.stat($0.paths[0], followSymlinks: false).size ?? 0
            try await memory.put(bytes(Int(length) + 5, seed: 1), at: "from/file")
        }
        var setup = ItemCopySetup(
            source: recorded, try path("from/file"), destination: recorded, try path("to/file"))
        setup.removesSource = moves
        if moves {
            await #expect(throws: VFSError.copyHasWrongSize) { _ = try await setup.run() }
            #expect(try await memory.names(in: "from") == ["file"])
        } else {
            #expect(try await setup.run().verification == .downgraded(reason: "sourceChanged"))
            #expect(try await memory.content("to/file") == bytes(new.count + 5, seed: 1))
        }
    }

    // MARK: After an interruption

    /// What another program does with the object before the next run.
    private enum Meanwhile: CaseIterable, Sendable { case nothing, removed, replaced, replacedAfterDecision }

    @Test(arguments: Meanwhile.allCases)
    private func aPublishedCopyIsVerifiedInTheNextRun(_ meanwhile: Meanwhile) async throws {
        var copy = try await Case(.readBack, to: Self.publishing)
        copy.recorded.before = { if $0.operation == .openRead { throw VFSError.connectionLost } }
        if meanwhile == .replacedAfterDecision {
            // About this file, and not about the one that follows the copy.
            try await copy.destination.put(old, at: "to/file")
            copy.setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        }
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.item.step == .published)

        var next = copy.setup.again()
        next.source = copy.source
        let recorded = RecordingFileSystem(copy.destination)
        next.destination = recorded
        if meanwhile != .nothing { try await copy.destination.remove(path("to/file")) }
        if meanwhile == .replaced || meanwhile == .replacedAfterDecision {
            // Not ours any more, so it is asked about and stays.
            try await copy.destination.put(old, at: "to/file")
            await #expect(throws: ConflictOutcome.self) { _ = try await next.run(chunkSize: chunk) }
            #expect(try await copy.destination.content("to/file") == old)
            return
        }
        let details = try await next.run(chunkSize: chunk)
        #expect(details.verification == .passed)
        #expect(details.step == .none)
        #expect(recorded.calls(.openWrite).count == (meanwhile == .nothing ? 0 : 1))
        #expect(try await copy.destination.content("to/file") == new)
        #expect(next.control.bytesDone == UInt64(new.count))
    }

    /// It removes its source only for its own content.
    @Test(arguments: [false, true])
    func aPublishedMoveIsComparedInTheNextRun(isReplaced: Bool) async throws {
        var copy = try await Case(.readBack, to: Self.publishing)
        copy.moves = true
        copy.recorded.before = { if $0.operation == .openRead { throw VFSError.connectionLost } }
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.item.step == .published)
        var next = copy.setup.again()
        next.destination = copy.destination
        if isReplaced {
            try await copy.destination.put(Data(repeating: 0, count: new.count), at: "to/file")
            let conflict = try await raised { [next] in try await next.run(chunkSize: chunk) }
            #expect(conflict.askedKind == .fileExists)
        } else {
            #expect(try await next.run(chunkSize: chunk).verification == .passed)
        }
        #expect(try await copy.source.content("from/file") == (isReplaced ? new : nil))
    }

    // MARK: Mismatch

    /// How the wrong bytes are found.
    private static let looks: [(VerificationLevel, FaultyFileSystem.Operation)] = [
        (.checksum, .checksum), (.readBack, .openRead),
    ]

    @Test(arguments: looks, [false, true])
    private func aMismatchIsCopiedOnceMoreFromZero(
        _ look: (VerificationLevel, FaultyFileSystem.Operation), publishes: Bool
    ) async throws {
        for moves in [false, true] {
            var copy = try await Case(look.0, to: publishes ? Self.publishing : .inMemoryDefault)
            copy.moves = moves
            copy.damage(before: look.1, times: 1)
            let details = try await copy.run()
            #expect(details.verification == .passed)
            #expect(copy.recorded.options.map(\.mode) == [.create, .create])
            #expect(try await copy.destination.content("to/file") == new)
            #expect(try await copy.destination.names(in: "to") == ["file"])
            #expect(try await copy.source.content("from/file") == (moves ? nil : new))
            #expect(copy.setup.control.bytesDone == UInt64(new.count))
        }
    }

    @Test(arguments: looks, [false, true])
    private func aSecondMismatchIsAFailureThatLeavesNothing(
        _ look: (VerificationLevel, FaultyFileSystem.Operation), publishes: Bool
    ) async throws {
        for moves in [false, true] {
            var copy = try await Case(look.0, to: publishes ? Self.publishing : .inMemoryDefault)
            copy.moves = moves
            copy.damage(before: look.1, times: 2)
            await #expect(throws: VFSError.copyDiffers) { _ = try await copy.run() }
            #expect(copy.recorded.calls(.openWrite).count == 2)
            #expect(try await copy.destination.names(in: "to") == [])
            #expect(try await copy.source.content("from/file") == new)
            #expect(copy.setup.item.item.verification == .failed)
            #expect(copy.setup.item.tempName == nil)
            #expect(copy.setup.control.bytesDone == 0)
        }
    }

    @Test(arguments: [1, 2])
    func aWrongSizeIsAMismatchToo(times: Int) async throws {
        var copy = try await Case()
        copy.replaces = true
        try await copy.destination.put(old, at: "to/file")
        let left = Watched(times)
        copy.recorded.stated = { path, entry in
            guard path.components.last?.display == ".file.cfmpart", left.value > 0 else { return entry }
            left.update { $0 -= 1 }
            return Entry(name: entry.name, kind: .file, size: 7, isHidden: false, backendSpecific: [:])
        }
        if times == 1 {
            #expect(try await copy.run().verification == .passed)
        } else {
            await #expect(throws: VFSError.copyHasWrongSize) { _ = try await copy.run() }
        }
        #expect(try await copy.destination.content("to/file") == (times == 1 ? new : old))
        #expect(try await copy.destination.names(in: "to") == ["file"])
    }

    // MARK: The size that the source reports

    /// By how much the reported size differs from the bytes that can be read, and whether the item fails.
    @Test(arguments: [
        (VerificationLevel.size, 1 as Int?, false, true), (.none, 1, true, true), (.none, 1, false, false),
        (.size, -1, false, false), (.size, nil, false, false),
    ])
    func aSourceThatEndsEarlyFails(
        level: VerificationLevel, more: Int?, moves: Bool, fails: Bool
    ) async throws {
        var copy = try await Case(level)
        copy.moves = moves
        copy.replaces = true
        try await copy.destination.put(old, at: "to/file")
        copy.recordedSource.stated = { _, entry in
            Entry(
                name: entry.name, kind: entry.kind, size: more.map { UInt64(new.count + $0) },
                modified: entry.modified, isHidden: entry.isHidden, backendSpecific: entry.backendSpecific)
        }
        if fails {
            await #expect(throws: VFSError.copyHasWrongSize) { _ = try await copy.run() }
            #expect(copy.setup.item.item.verification == .failed)
        } else {
            _ = try await copy.run()
        }
        #expect(try await copy.destination.content("to/file") == (fails ? old : new))
        #expect(try await copy.destination.names(in: "to") == ["file"])
        #expect(try await copy.source.content("from/file") == new)
    }

    // MARK: What the run shows

    @Test(arguments: looks, [false, true])
    private func theRunSaysThatItVerifies(
        _ look: (VerificationLevel, FaultyFileSystem.Operation), fails: Bool
    ) async throws {
        var copy = try await Case(look.0)
        let control = copy.setup.control
        let seen = Watched<[Bool]>([])
        copy.recorded.before = { call in
            guard call.operation == look.1 else { return }
            seen.update { $0.append(control.isVerifying) }
            if fails { throw VFSError.connectionLost }
        }
        if fails {
            await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        } else {
            _ = try await copy.run()
        }
        #expect(seen.value == [true])
        #expect(!control.isVerifying)
        #expect(!control.isStreaming)
    }

    /// Reads `/to/file` back against `/from/file`; `answering` runs when the copy has given `after` bytes.
    private static func readBack(
        _ content: Data, control: RunControl, after: [Int], answering: @escaping @Sendable () async -> Void
    ) async throws -> JobItem.Verification {
        let source = try await fromAndTo()
        try await source.put(content, at: "from/file")
        let destination = try await fromAndTo(far)
        try await destination.put(content, at: "to/file")
        let slow = FaultyFileSystem(
            destination, faults: after.map { .hook(.read, atBytes: UInt64($0), answering) })
        return try await Verification(
            source: source, from: try path("from/file"), destination: slow, target: try path("to/file"),
            targetChecksums: [], chunkSize: chunk, control: control
        ).check(.readBack, copied: UInt64(content.count), isServerSide: false, needsSize: false)
    }

    @Test func aLongReadBackIsNeverIdleForLongerThanAChunk() async throws {
        let time = ManualClock()
        let control = RunControl(speedLimit: nil, now: time.engineClock.now)
        control.begin(bytesDone: 0, reached: 0)
        control.didWrite(5)
        let idle = Watched<[Duration]>([])
        // One chunk a second.
        let result = try await Self.readBack(
            bytes(600 * chunk, seed: 3), control: control, after: (1...600).map { $0 * chunk }
        ) {
            time.advance(by: .seconds(1))
            let since = control.idleSince
            idle.update { $0.append(since.map { time.engineClock.now() - $0 } ?? .seconds(-1)) }
        }
        #expect(result == .passed)
        #expect(time.engineClock.now() == .seconds(600))
        #expect(idle.value == Array(repeating: .seconds(1), count: 600))
        #expect(control.streamedBytes == 5)
        #expect(control.bytesDone == 5)
        #expect(!control.isStreaming)
    }

    @Test func aSourceThatStopsAnsweringIsIdleForLongerAndLonger() async throws {
        let time = ManualClock()
        let control = RunControl(speedLimit: nil, now: time.engineClock.now)
        let idle = Watched<[Duration]>([])
        _ = try await Self.readBack(new, control: control, after: [2 * chunk]) {
            for _ in 0..<3 {
                time.advance(by: .seconds(60))
                let since = control.idleSince
                idle.update { $0.append(since.map { time.engineClock.now() - $0 } ?? .zero) }
            }
        }
        #expect(idle.value == [.seconds(60), .seconds(120), .seconds(180)])
    }

    // MARK: In the queue

    @Test(arguments: [VerificationLevel.checksum, .size])
    func theItemRecordsTheResult(_ level: VerificationLevel) async throws {
        let source = try await fromAndTo()
        try await source.put(new, at: "from/file")
        let destination = try await fromAndTo(far, capabilities { $0.checksums = [] })
        try await withDataPath(source, destination) { test in
            let sources = [SourceRef(location: try .at("from/file"))]
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(sources: sources, destinationDirectory: .at("to", on: far)),
                    verification: level))
            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(
                ended.items.map(\.item.verification)
                    == [level == .size ? .passed : .downgraded(reason: "noCommonChecksum")])
        }
    }
}
