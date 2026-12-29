import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// As the file system in memory gives it back.
private func date(_ seconds: Int64, nanoseconds: Int32 = 0) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: nanoseconds, precision: .nanosecond, zoneKnown: true)
}

/// Chunks and parts are small, so that a small file has several of both.
private let chunk = 16
private let content = bytes(5 * chunk + 7, seed: 1)
/// Another version of the source, as long as the first.
private let changed = bytes(content.count, seed: 2)
private let old = bytes(2 * chunk + 9, seed: 3)
/// What belongs to somebody else. A whole part, so that the store keeps it.
private let foreign = bytes(chunk, seed: 4)
private let (longAgo, later) = (date(981_173_106), date(981_173_107))
private let aMomentLater = date(longAgo.seconds, nanoseconds: 1)

/// Where the data of an unfinished copy is kept.
private enum Partial: Sendable, CaseIterable {
    case temporaryFile
    /// The parts of an upload to a sink that publishes on finish.
    case upload

    var capabilities: Capabilities {
        TransferEngineTests.capabilities { $0.sinkPublishesAtomically = self == .upload }
    }
}

private enum Side: Sendable, CaseIterable {
    case source, destination
}

extension InMemoryFileSystem {
    /// The content of `/from/file`, with a date that does not depend on the clock.
    fileprivate func setSource(_ data: Data, _ modified: Timestamp) async throws {
        try await put(data, at: "from/file")
        try await setAttributes(path("from/file"), AttributeChanges(modified: modified))
    }
}

/// A copy of `/from/file` to `/to/file` that a first run has left unfinished, and what a second run does with it.
private struct Case {
    let partial: Partial
    /// What the final name has before the copy.
    let existing: Data?
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    /// The length of the data that the first run has left.
    let held: UInt64
    /// Of the second run.
    var recordedSource: RecordingFileSystem { didSet { setup.source = recordedSource } }
    var recordedDestination: RecordingFileSystem { didSet { setup.destination = recordedDestination } }
    var setup: ItemCopySetup

    /// The first run ends with `fault`, or inside its third chunk.
    init(
        _ partial: Partial, replaces: Bool = false, moves: Bool = false, content: Data = content,
        capabilities: Capabilities? = nil, fault: FaultyFileSystem.Fault? = nil
    ) async throws {
        self.partial = partial
        existing = replaces ? old : nil
        source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        destination = try await fromAndTo(far, capabilities ?? partial.capabilities, partSize: chunk)
        if replaces { try await destination.put(old, at: "to/file") }

        let fault = fault ?? .failWrite(afterBytes: UInt64(2 * chunk + 3), with: .connectionLost)
        var first = ItemCopySetup(
            source: source, try path("from/file"), destination: FaultyFileSystem(destination, faults: [fault]),
            try path("to/file"))
        first.policy = replaces ? .overwrite : .ask
        first.removesSource = moves
        await #expect(throws: VFSError.connectionLost) { _ = try await first.run(chunkSize: chunk) }

        recordedSource = RecordingFileSystem(source)
        recordedDestination = RecordingFileSystem(destination)
        setup = first.again()
        setup.source = recordedSource
        setup.destination = recordedDestination
        held = try await Self.length(of: partial, on: destination) ?? 0
        #expect(held > 0)
        #expect((setup.details.tempName != nil) == (partial == .temporaryFile))
        #expect(setup.details.isDirectPartial == (partial == .upload))
        #expect(try await destination.content("to/file") == existing)
    }

    private static func length(of partial: Partial, on destination: InMemoryFileSystem) async throws -> UInt64? {
        switch partial {
        case .temporaryFile: try await destination.content("to/.file.cfmpart").map { UInt64($0.count) }
        case .upload: try await destination.resumableWriteOffset(path("to/file"))
        }
    }

    var length: UInt64? { get async throws { try await Self.length(of: partial, on: destination) } }

    func run() async throws -> ItemDetails { try await setup.run(chunkSize: chunk) }

    var readOffsets: [UInt64?] { recordedSource.calls(.openRead).map(\.offset) }
    var modes: [WriteOptions.Mode?] { recordedDestination.calls(.openWrite).map(\.mode) }

    /// How a copy opens its destination when it starts from the first byte.
    var fresh: WriteOptions.Mode { partial == .upload && existing != nil ? .truncate : .create }
    /// The same after the item has dropped its own data. Parts are dropped by starting over.
    var startsOver: [WriteOptions.Mode?] { partial == .upload ? [.truncate, fresh] : [fresh] }

    /// `expected` is at the destination, and nothing else.
    func checkResult(_ details: ItemDetails, _ expected: Data = content) async throws {
        #expect(try await destination.content("to/file") == expected)
        #expect(try await destination.names(in: "to") == ["file"])
        #expect(try await destination.resumableWriteOffset(setup.to) == nil)
        #expect(try await source.content("from/file") == (setup.removesSource ? nil : expected))
        #expect(details.tempName == nil)
        #expect(!details.isDirectPartial)
        #expect(setup.control.bytesDone == UInt64(expected.count))
        checkStreams()
    }

    func checkStreams() {
        #expect(recordedSource.openStreams == 0)
        #expect(recordedDestination.openStreams == 0)
    }

    /// The decision was to start over: the partial data was not tried.
    func checkStartedOver(size: Int = content.count, modes expected: [WriteOptions.Mode?]? = nil) throws {
        #expect(readOffsets == [0])
        #expect(modes == expected ?? startsOver)
        #expect(recordedDestination.bytesWritten == UInt64(size))
        guard partial == .temporaryFile else { return }
        let part = try path("to/.file.cfmpart")
        let calls = recordedDestination.calls
        let removal = try #require(calls.firstIndex { $0.operation == .remove && $0.paths == [part] })
        let opening = try #require(calls.firstIndex { $0.operation == .openWrite })
        #expect(removal < opening)
    }

    /// The partial data and the claim on it are as the first run left them, and the next run finishes the copy.
    func checkPartialDataIsKept() async throws {
        #expect(try await length == held)
        #expect(try await destination.content("to/file") == existing)
        checkStreams()
        var next = self
        next.setup = setup.again()
        next.recordedSource = RecordingFileSystem(source)
        next.recordedDestination = RecordingFileSystem(destination)
        try await next.checkResult(try await next.run())
        #expect(next.modes == [.resume(at: held)])
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Resume {
    // MARK: Going on

    /// The first run was stopped inside a chunk, so the temporary file is longer than the bytes that were counted, and
    /// the sink that keeps whole parts has less than was sent.
    @Test(arguments: Partial.allCases, [(false, false), (false, true), (true, false), (true, true)])
    fileprivate func continuesFromWhatIsThere(_ partial: Partial, way: (replaces: Bool, moves: Bool)) async throws {
        var copy = try await Case(partial, replaces: way.replaces, moves: way.moves)
        let openWhenAsked = Recorder<Int>()
        copy.recordedSource.before = { [recorded = copy.recordedSource, from = copy.setup.from] call in
            if call.operation == .stat, call.paths == [from] { openWhenAsked.append(recorded.openStreams) }
        }
        #expect(copy.held == UInt64(partial == .upload ? 2 * chunk : 2 * chunk + 3))
        let details = try await copy.run()
        try await copy.checkResult(details)
        #expect(copy.readOffsets == [copy.held])
        #expect(copy.modes == [.resume(at: copy.held)])
        #expect(copy.recordedDestination.bytesWritten == UInt64(content.count) - copy.held)
        // Before and after the bytes. A connection that does one thing at a time cannot answer in between.
        #expect(openWhenAsked.values == Array(repeating: 0, count: way.moves ? 3 : 2))
        #expect(copy.setup.saved.values.first?.sourceSnapshot == Snapshot(size: 87, modified: longAgo, etag: nil))
    }

    /// Everything was written, and only the last step failed.
    @Test(arguments: Partial.allCases, [false, true])
    fileprivate func completeDataIsOnlyPublished(_ partial: Partial, replaces: Bool) async throws {
        let whole = bytes(5 * chunk, seed: 5)
        let copy = try await Case(
            partial, replaces: replaces, content: whole,
            fault: .failCall(partial == .upload ? .finish : .rename, number: 1, with: .connectionLost))
        #expect(copy.held == UInt64(whole.count))
        try await copy.checkResult(try await copy.run(), whole)
        #expect(copy.readOffsets == [copy.held])
        #expect(copy.recordedDestination.bytesWritten == 0)
    }

    /// The old file has stepped aside and is put back. The new one is complete.
    @Test func anInterruptedReplacementPublishesTheCompleteFile() async throws {
        let copy = try await Case(
            .temporaryFile, replaces: true, capabilities: capabilities { $0.atomicRename = false },
            fault: .failCall(.rename, number: 1, with: .connectionLost))
        #expect(copy.setup.details.step == .replacing)
        try await copy.checkResult(try await copy.run())
        #expect(copy.recordedDestination.bytesWritten == 0)
    }

    /// Only what is missing needs space.
    @Test(arguments: [false, true])
    func theFreeSpaceIsComparedWithTheRest(isEnough: Bool) async throws {
        let rest: UInt64 = 64 << 20
        let source = SyntheticFileSystem(files: [FileName(raw: Data("big".utf8)): rest + UInt64(chunk)], seed: 1)
        let destination = try await fromAndTo(far)
        try await destination.put(foreign, at: "to/.big.cfmpart")
        var dated = RecordingFileSystem(source)
        dated.stated = { _, entry in
            Entry(
                name: entry.name, kind: .file, size: entry.size, modified: longAgo, isHidden: false,
                backendSpecific: [:])
        }
        var recorded = RecordingFileSystem(destination)
        recorded.freeSpace = isEnough ? rest : rest - 1
        recorded.before = { if $0.operation == .openWrite { throw VFSError.connectionLost } }
        var setup = ItemCopySetup(source: dated, try path("big"), destination: recorded, try path("to/big"))
        setup.details.tempName = setup.to.components.last?.partName
        setup.details.sourceSnapshot = Snapshot(size: rest + UInt64(chunk), modified: longAgo, etag: nil)
        await #expect(throws: isEnough ? VFSError.connectionLost : .insufficientSpace) { _ = try await setup.run() }
        #expect(recorded.calls(.openWrite).map(\.mode) == (isEnough ? [.resume(at: UInt64(chunk))] : []))
        #expect(try await destination.content("to/.big.cfmpart") == foreign)
        #expect(setup.item.tempName != nil)
    }

    // MARK: Starting over

    /// The partial data was made while the server could still do it. The calls tell, because the store would refuse to
    /// go on, and then the copy starts over too.
    @Test(arguments: Partial.allCases, Side.allCases)
    fileprivate func startsOverWithoutTheCapability(_ partial: Partial, _ side: Side) async throws {
        var copy = try await Case(partial)
        switch side {
        case .source:
            copy.recordedSource = RecordingFileSystem(
                copy.source.view(capabilities: capabilities { $0.resumeRead = false }))
        case .destination:
            var less = partial.capabilities
            less.resumeWrite = false
            copy.recordedDestination = RecordingFileSystem(copy.destination.view(capabilities: less))
        }
        let details = try await copy.run()
        try await copy.checkResult(details)
        // Without the capability no parts are kept, so there is nothing to drop.
        try copy.checkStartedOver(modes: side == .destination ? [.create] : nil)
    }

    /// The whole content, each time from the first byte.
    @Test(
        arguments: Partial.allCases,
        [
            (changed, later), (changed, aMomentLater), (content, later), (content + foreign, longAgo),
            (content.prefix(50), longAgo),
        ])
    fileprivate func startsOverWhenTheSourceHasChanged(
        _ partial: Partial, source: (data: Data, modified: Timestamp)
    ) async throws {
        let copy = try await Case(partial, replaces: true)
        try await copy.source.setSource(source.data, source.modified)
        try await copy.checkResult(try await copy.run(), source.data)
        try copy.checkStartedOver(size: source.data.count)
        #expect(copy.setup.item.sourceSnapshot?.modified == source.modified)
    }

    /// A server that does not say it any more.
    @Test(arguments: Partial.allCases, [(nil, longAgo), (87, nil)] as [(UInt64?, Timestamp?)])
    fileprivate func startsOverWhenTheSourceIsUnknown(
        _ partial: Partial, stated: (size: UInt64?, modified: Timestamp?)
    ) async throws {
        var copy = try await Case(partial)
        copy.recordedSource.stated = { _, entry in
            Entry(
                name: entry.name, kind: .file, size: stated.size, modified: stated.modified, isHidden: false,
                backendSpecific: [:])
        }
        try await copy.checkResult(try await copy.run())
        try copy.checkStartedOver()
    }

    @Test(arguments: Partial.allCases)
    fileprivate func startsOverWhenThereIsMoreThanTheSource(_ partial: Partial) async throws {
        let copy = try await Case(partial)
        let more = bytes(6 * chunk, seed: 6)
        let target = partial == .upload ? copy.setup.to : try path("to/.file.cfmpart")
        let sink = try await copy.destination.openWrite(target, options: WriteOptions(mode: .truncate))
        try await sink.write(more)
        await sink.abort()
        #expect(try await copy.length == UInt64(more.count))
        try await copy.checkResult(try await copy.run())
        try copy.checkStartedOver()
    }

    /// The temporary file is gone, or something else has its name.
    @Test func startsOverWithoutATemporaryFile() async throws {
        let copy = try await Case(.temporaryFile)
        try await copy.destination.remove(path("to/.file.cfmpart"))
        try await copy.checkResult(try await copy.run())
        #expect(copy.readOffsets == [0])
        #expect(copy.modes == [.create])
        // Nothing is asked of the source that is not needed.
        #expect(copy.recordedSource.calls(.capabilities).isEmpty)
    }

    /// The server copies the file itself, and always all of it.
    @Test func aCopyWithinTheFileSystemStartsOver() async throws {
        let memory = try await fromAndTo(partSize: chunk)
        try await memory.setSource(content, longAgo)
        let streaming = memory.view(capabilities: capabilities { $0.copyWithinFileSystem = false })
        let (from, to) = (try path("from/file"), try path("to/file"))
        let faulty = FaultyFileSystem(
            streaming, faults: [.failWrite(afterBytes: UInt64(2 * chunk), with: .connectionLost)])
        let first = ItemCopySetup(source: faulty, from, destination: faulty, to)
        await #expect(throws: VFSError.connectionLost) { _ = try await first.run(chunkSize: chunk) }
        #expect(try await memory.names(in: "to") == [".file.cfmpart"])

        let recorded = RecordingFileSystem(memory)
        var next = first.again()
        next.source = recorded
        next.destination = recorded
        let details = try await next.run(chunkSize: chunk)
        #expect(details.wasServerSide)
        #expect(recorded.calls(.openRead).isEmpty)
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(recorded.calls(.remove).map(\.paths) == [[try path("to/.file.cfmpart")]])
        #expect(try await memory.content("to/file") == content)
        #expect(try await memory.names(in: "to") == ["file"])
    }

    /// A crash between two steps leaves what the journal has and what the destination has.
    @Test(arguments: Partial.allCases)
    fileprivate func aNewSnapshotIsNeverSavedBesideOldData(_ partial: Partial) async throws {
        var copy = try await Case(partial, replaces: true)
        try await copy.source.setSource(changed, later)
        let withNew = Recorder<UInt64?>()
        copy.setup.beforeSave = { [copy] details in
            if details.sourceSnapshot?.modified == later { withNew.append(try await copy.length) }
        }
        try await copy.checkResult(try await copy.run(), changed)
        #expect(withNew.values == [nil])
    }

    /// Then nothing is known yet that would make the item start over.
    @Test(arguments: Partial.allCases)
    fileprivate func aSourceThatCannotBeAskedChangesNothing(_ partial: Partial) async throws {
        var copy = try await Case(partial)
        copy.setup.control.bytesDone = 32
        copy.recordedSource.before = { if $0.operation == .stat { throw VFSError.connectionLost } }
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.control.bytesDone == 32)
        #expect(copy.setup.saved.values.isEmpty)
        try await copy.checkPartialDataIsKept()
    }

    /// The rule by itself (transfers.md section 7.2).
    @Test func theRuleComparesExactly() {
        let known = Snapshot(size: 87, modified: longAgo, etag: nil)
        func offset(_ length: UInt64, _ earlier: Snapshot?, _ current: Snapshot) -> UInt64? {
            Resume.offset(length: length, earlier: earlier, current: current)
        }
        #expect(offset(1, known, known) == 1)
        #expect(offset(87, known, known) == 87)
        #expect(offset(0, known, known) == nil)
        #expect(offset(88, known, known) == nil)
        #expect(offset(1, nil, known) == nil)
        // Not known on both sides is not the same.
        for unknown in [
            Snapshot(size: nil, modified: longAgo, etag: nil), Snapshot(size: 87, modified: nil, etag: "a"),
        ] {
            #expect(offset(1, unknown, unknown) == nil)
            #expect(offset(1, known, unknown) == nil)
            #expect(offset(1, unknown, known) == nil)
        }
        for modified in [
            Timestamp(seconds: longAgo.seconds, nanoseconds: 0, precision: .second, zoneKnown: true),
            Timestamp(seconds: longAgo.seconds, nanoseconds: 0, precision: .nanosecond, zoneKnown: false),
            aMomentLater, later,
        ] {
            #expect(offset(1, known, Snapshot(size: 87, modified: modified, etag: nil)) == nil)
        }
        func tagged(_ etag: String?) -> Snapshot { Snapshot(size: 87, modified: longAgo, etag: etag) }
        #expect(offset(1, tagged("a"), tagged("a")) == 1)
        #expect(offset(1, tagged("a"), tagged("b")) == nil)
        #expect(offset(1, tagged("a"), tagged(nil)) == 1)
        #expect(offset(1, tagged(nil), tagged("b")) == 1)
    }

    // MARK: Refusals

    /// `side` says yes and then refuses. The same run starts over, so no attempt is lost.
    @Test(arguments: Partial.allCases, Side.allCases)
    fileprivate func aRefusalStartsOverInTheSameRun(_ partial: Partial, _ side: Side) async throws {
        var copy = try await Case(partial)
        let refuse: @Sendable (RecordingFileSystem.Call) throws -> Void = { [held = copy.held] call in
            if call.offset == held || call.mode == .resume(at: held) {
                throw VFSError.unsupported(operation: "resume")
            }
        }
        switch side {
        case .source: copy.recordedSource.before = refuse
        case .destination: copy.recordedDestination.before = refuse
        }
        try await copy.checkResult(try await copy.run())
        #expect(copy.readOffsets == [copy.held, 0])
        #expect(copy.modes == (side == .source ? [] : [.resume(at: copy.held)]) + copy.startsOver)
        #expect(copy.recordedDestination.bytesWritten == UInt64(content.count))
    }

    /// The server takes the offset, and refuses when the bytes come.
    @Test(arguments: Partial.allCases)
    fileprivate func aLateRefusalStartsOverInTheSameRun(_ partial: Partial) async throws {
        var copy = try await Case(partial)
        copy.recordedDestination = RecordingFileSystem(
            FaultyFileSystem(
                copy.destination, faults: [.failCall(.write, number: 2, with: .unsupported(operation: "resume"))]))
        try await copy.checkResult(try await copy.run())
        #expect(copy.readOffsets == [copy.held, 0])
        #expect(copy.modes == [.resume(at: copy.held)] + copy.startsOver)
    }

    @Test(arguments: Partial.allCases)
    fileprivate func aRunStartsOverOnlyOnce(_ partial: Partial) async throws {
        var copy = try await Case(partial)
        let refusal = VFSError.unsupported(operation: "write")
        copy.recordedDestination = RecordingFileSystem(
            FaultyFileSystem(copy.destination, faults: [.failWrite(afterBytes: UInt64(chunk), with: refusal)]))
        await #expect(throws: refusal) { _ = try await copy.run() }
        #expect(copy.readOffsets == [copy.held, 0])
        #expect(copy.modes == [.resume(at: copy.held)] + copy.startsOver)
        #expect(try await copy.destination.content("to/file") == nil)
        copy.checkStreams()
    }

    @Test(arguments: Partial.allCases, Side.allCases)
    fileprivate func anotherErrorKeepsThePartialData(_ partial: Partial, _ side: Side) async throws {
        var copy = try await Case(partial, replaces: true)
        let fail: @Sendable (RecordingFileSystem.Call) throws -> Void = { call in
            if [.openRead, .openWrite].contains(call.operation) { throw VFSError.connectionLost }
        }
        switch side {
        case .source: copy.recordedSource.before = fail
        case .destination: copy.recordedDestination.before = fail
        }
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.control.bytesDone == copy.held)
        try await copy.checkPartialDataIsKept()
    }

    /// The queue refuses to save for an item that has ended.
    @Test(arguments: Partial.allCases)
    fileprivate func nothingIsOpenedIfTheDetailsCannotBeSaved(_ partial: Partial) async throws {
        var copy = try await Case(partial)
        copy.setup.beforeSave = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { _ = try await copy.run() }
        #expect(copy.readOffsets.isEmpty)
        #expect(copy.modes.isEmpty)
        #expect(try await copy.length == copy.held)
    }

    // MARK: Before the last step

    /// The source is changed after it was compared.
    @Test(arguments: Partial.allCases, [false, true])
    fileprivate func aSourceThatChangesMeanwhileIsNotPublished(_ partial: Partial, replaces: Bool) async throws {
        var copy = try await Case(partial, replaces: replaces)
        let change = FaultyFileSystem.Fault.hook(.read, atBytes: UInt64(chunk)) { [source = copy.source] in
            try? await source.setSource(changed, later)
        }
        copy.recordedSource = RecordingFileSystem(FaultyFileSystem(copy.source, faults: [change]))
        await #expect(throws: VFSError.sourceChanged) { _ = try await copy.run() }
        #expect(copy.modes == [.resume(at: copy.held)])
        #expect(copy.recordedDestination.calls(.finish).isEmpty)
        #expect(try await copy.destination.content("to/file") == copy.existing)
        copy.checkStreams()

        copy.setup = copy.setup.again()
        copy.recordedSource = RecordingFileSystem(copy.source)
        copy.recordedDestination = RecordingFileSystem(copy.destination)
        try await copy.checkResult(try await copy.run(), changed)
        try copy.checkStartedOver()
    }

    /// The source has fewer bytes than it says. What was written goes, because the next run would find the same source
    /// and the same length, and fail in the same way each time.
    @Test(arguments: Partial.allCases, [false, true])
    fileprivate func aShortSourceIsNotPublished(_ partial: Partial, replaces: Bool) async throws {
        var copy = try await Case(partial, replaces: replaces)
        copy.recordedSource.stated = { _, entry in
            Entry(
                name: entry.name, kind: .file, size: 90, modified: entry.modified, isHidden: false,
                backendSpecific: [:])
        }
        copy.setup.details.sourceSnapshot?.size = 90
        await #expect(throws: VFSError.copyHasWrongSize) { _ = try await copy.run() }
        #expect(copy.recordedDestination.calls(.finish).isEmpty)
        #expect(try await copy.destination.content("to/file") == copy.existing)
        #expect(try await copy.length == nil)
        #expect(copy.setup.control.bytesDone == 0)
        copy.checkStreams()

        copy.setup = copy.setup.again()
        #expect(copy.setup.details.tempName == nil)
        #expect(!copy.setup.details.isDirectPartial)
        copy.recordedDestination = RecordingFileSystem(copy.destination)
        try await copy.checkResult(try await copy.run())
        #expect(copy.modes == [copy.fresh])
    }

    /// Such as a server that ignores the offset and starts a new file.
    @Test func aResumedFileOfAnotherSizeIsNotPublished() async throws {
        var copy = try await Case(.temporaryFile, replaces: true)
        copy.recordedDestination.stated = { [recorded = copy.recordedDestination] _, entry in
            guard !recorded.calls(.finish).isEmpty else { return entry }
            return Entry(name: entry.name, kind: .file, size: 52, isHidden: false, backendSpecific: [:])
        }
        await #expect(throws: VFSError.copyHasWrongSize) { _ = try await copy.run() }
        #expect(try await copy.destination.content("to/file") == old)
        #expect(try await copy.destination.names(in: "to") == ["file"])
        #expect(copy.setup.item.tempName == nil)
    }

    /// To open an upload again does not fail if the name exists, as to create it does.
    @Test func aFinalNameThatAppearsDuringAnUploadIsNotReplaced() async throws {
        var copy = try await Case(.upload)
        let appear = FaultyFileSystem.Fault.hook(.read, atBytes: UInt64(chunk)) { [destination = copy.destination] in
            try? await destination.put(foreign, at: "to/file")
        }
        copy.recordedSource = RecordingFileSystem(FaultyFileSystem(copy.source, faults: [appear]))
        let conflict = try await raised { [copy] in try await copy.run() }
        #expect(conflict.askedKind == .fileExists)
        // The second one drops the item's own upload.
        #expect(copy.modes == [.resume(at: copy.held), .truncate])
        #expect(try await copy.destination.content("to/file") == foreign)
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/file") == foreign)
        #expect(try await copy.destination.resumableWriteOffset(copy.setup.to) == nil)
    }

    // MARK: Whose data it is

    /// An item has a snapshot from its discovery, so that alone does not say that it has started.
    @Test func aForeignTemporaryFileIsNotContinued() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        let destination = try await fromAndTo(far, partSize: chunk)
        try await destination.put(foreign, at: "to/.file.cfmpart")
        let recorded = RecordingFileSystem(destination)
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: longAgo, etag: nil)
        let conflict = try await raised { [setup] in try await setup.run(chunkSize: chunk) }
        #expect(conflict.askedKind == .partialExists)
        try await setup.discard()
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(try await destination.content("to/.file.cfmpart") == foreign)
        #expect(try await destination.names(in: "to") == [".file.cfmpart"])
    }

    /// Also if the item is cancelled while it looks: the queue then takes the details that it is given, and discards
    /// the item with them.
    @Test(arguments: [false, true], [false, true])
    func aForeignUploadIsLeftAlone(replaces: Bool, isCancelled: Bool) async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        let destination = try await fromAndTo(far, Partial.upload.capabilities, partSize: chunk)
        if replaces { try await destination.put(old, at: "to/file") }
        let sink = try await destination.openWrite(
            path("to/file"), options: WriteOptions(mode: replaces ? .truncate : .create))
        try await sink.write(foreign)
        await sink.abort()

        let recorded = RecordingFileSystem(destination)
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.policy = replaces ? .overwrite : .ask
        // As from its discovery.
        setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: longAgo, etag: nil)
        if isCancelled {
            setup.beforeSave = { [saved = setup.saved] details in
                saved.append(details)
                throw CancellationError()
            }
        }
        let conflict = try await raised { [setup] in try await setup.run(chunkSize: chunk) }
        #expect(conflict.askedKind == .partialExists)
        #expect(setup.saved.values.allSatisfy { !$0.isDirectPartial })
        try await setup.discard()
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(try await destination.resumableWriteOffset(setup.to) == UInt64(foreign.count))
        #expect(try await destination.content("to/file") == (replaces ? old : nil))

        guard !isCancelled else { return }
        var next = setup.again()
        next.details.conflict = JobItem.ItemConflict(kind: .partialExists, decision: .startOver)
        let details = try await next.run(chunkSize: chunk)
        #expect(details.conflict == nil)
        #expect(try await destination.content("to/file") == content)
        #expect(try await destination.resumableWriteOffset(setup.to) == nil)
    }

    /// An empty file is written through the same name, and would drop the parts.
    @Test func aNewFileLeavesAForeignUploadAlone() async throws {
        let files = try await fromAndTo(far, Partial.upload.capabilities, partSize: chunk)
        let sink = try await files.openWrite(path("to/file"), options: WriteOptions(mode: .create))
        try await sink.write(foreign)
        await sink.abort()
        let new = try Performing(.createFile, to: (files, "to/file"))
        await #expect(throws: VFSError.alreadyExists(try path("to/file"))) { try await new.run() }
        #expect(try await files.resumableWriteOffset(path("to/file")) == UInt64(foreign.count))
    }

    /// The partial file of the first run shows on both sides, so it does not tell that they are one folder.
    @Test(arguments: [false, true])
    func anInterruptedCopyOfAFileOntoItselfIsStillFound(moves: Bool) async throws {
        let store = try await fromAndTo(partSize: chunk)
        try await store.setSource(content, longAgo)
        let (one, other) = (AliasedFileSystem.connection(to: store), AliasedFileSystem.connection(to: store))
        let file = try path("from/file")
        let fault = FaultyFileSystem.Fault.failWrite(afterBytes: UInt64(2 * chunk + 3), with: .connectionLost)
        var first = ItemCopySetup(
            source: one, file, destination: FaultyFileSystem(other, faults: [fault]), file)
        first.policy = .overwrite
        first.removesSource = moves
        await #expect(throws: VFSError.connectionLost) { _ = try await first.run(chunkSize: chunk) }
        #expect(try await store.names(in: "from").count == 2)
        var next = first.again()
        next.destination = other
        let conflict = try await raised { [next] in try await next.run(chunkSize: chunk) }
        #expect(conflict == .skip(warning: "sameFile"))
        #expect(try await store.content("from/file") == content)
        #expect(try await store.names(in: "from") == ["file"])
    }

    @Test(arguments: [false, true])
    func theItemsOwnUploadIsDiscarded(replaces: Bool) async throws {
        let copy = try await Case(.upload, replaces: replaces)
        try await copy.setup.discard()
        #expect(try await copy.length == nil)
        #expect(try await copy.destination.content("to/file") == copy.existing)
    }

    /// The journal has the claim before there is anything, and gives it up if the upload was not started.
    @Test(arguments: [false, true])
    func anUploadIsClaimedBeforeItIsStarted(isRefused: Bool) async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        let destination = try await fromAndTo(far, Partial.upload.capabilities, partSize: chunk)
        let atOpening = Recorder<Bool?>()
        var recorded = RecordingFileSystem(destination)
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        recorded.before = { [saved = setup.saved] call in
            guard call.operation == .openWrite else { return }
            atOpening.append(saved.values.last?.isDirectPartial)
            if isRefused { throw VFSError.connectionLost }
        }
        setup.destination = recorded
        if isRefused {
            await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
            #expect(setup.saved.values.map(\.isDirectPartial) == [true, false])
        } else {
            #expect(try await !setup.run(chunkSize: chunk).isDirectPartial)
        }
        #expect(atOpening.values == [true])
    }

    /// The upload is finished, and the next one for the name is not the item's.
    @Test func aPublishedMoveGivesUpItsClaim() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        let destination = try await fromAndTo(far, Partial.upload.capabilities, partSize: chunk)
        var recorded = RecordingFileSystem(destination)
        recorded.before = { [recorded] call in
            // The check of the copy.
            if call.operation == .stat, !recorded.calls(.finish).isEmpty { throw VFSError.connectionLost }
        }
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.removesSource = true
        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(!setup.item.isDirectPartial)
        #expect(try await source.content("from/file") == content)
    }

    /// The flag can be set although the destination does not publish on finish. To open the final name there would
    /// empty the user's file.
    @Test func aClaimedFinalNameThatIsAFileIsNeverOpened() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.setSource(content, longAgo)
        let destination = try await fromAndTo(far, partSize: chunk)
        try await destination.put(old, at: "to/file")
        let recorded = RecordingFileSystem(
            FaultyFileSystem(destination, faults: [.failWrite(afterBytes: UInt64(chunk), with: .connectionLost)]))
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.policy = .overwrite
        setup.details.isDirectPartial = true
        setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: longAgo, etag: nil)

        // Cancelled before the next run.
        try await setup.discard()
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(try await destination.content("to/file") == old)

        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(recorded.calls(.openWrite).map(\.paths) == [[try path("to/.file.cfmpart")]])
        #expect(try await destination.content("to/file") == old)
        #expect(!setup.item.isDirectPartial)
        try await setup.discard()
        #expect(try await destination.content("to/file") == old)
        #expect(try await destination.names(in: "to") == ["file"])
    }

    /// The move has started to copy, so it does not try the rename again.
    @Test func aMoveGoesOnWithItsUpload() async throws {
        let memory = try await fromAndTo(
            .local,
            capabilities {
                $0.sinkPublishesAtomically = true
                $0.copyWithinFileSystem = false
            }, partSize: chunk)
        try await memory.setSource(content, longAgo)
        let recorded = RecordingFileSystem(memory)
        var item = runningItem(
            .moveByRename, from: Location(fileSystem: .local, path: try path("from/file")),
            to: Location(fileSystem: .local, path: try path("to/file")))
        item.isDirectPartial = true
        let work = ItemWork(
            item: item, phase: .start,
            spec: JobSpec(
                operation: .move(sources: [], destinationDirectory: Location(fileSystem: .local, path: .root))),
            source: recorded, destination: recorded, control: RunControl(speedLimit: nil), save: { _ in })
        _ = try await DataPath(chunkSize: chunk).perform(work)
        #expect(recorded.calls(.rename).isEmpty)
        #expect(try await memory.content("to/file") == content)
        #expect(try await memory.content("from/file") == nil)
    }
}
