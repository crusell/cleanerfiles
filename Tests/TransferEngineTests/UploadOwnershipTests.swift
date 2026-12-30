import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = 4
/// Three parts of an upload.
private let content = Data("aaaabbbbcccc".utf8)
private let twoParts = content.prefix(2 * chunk)
/// The same length, so that a size proves nothing.
private let foreign = Data("zzzzzzzzzzzz".utf8)
private let old = Data("old".utf8)
private let longAgo = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)

/// As S3: an object appears when its upload is finished, with the date of that moment, and the parts of an unfinished one
/// stay under their id.
private func publishing(_ change: (inout Capabilities) -> Void = { _ in }) -> Capabilities {
    capabilities {
        $0.sinkPublishesAtomically = true
        $0.setModifiedOnWrite = false
        $0.setModified = false
        change(&$0)
    }
}

extension InMemoryFileSystem {
    fileprivate func length(of upload: String?) async throws -> UInt64? {
        guard let upload else { return nil }
        return try await resumableWriteOffset(path("to/file"), uploadID: upload)
    }
}

/// How a file gets to `/to/file`.
private struct Way: Sendable, CustomTestStringConvertible {
    var moves = false
    /// The user has decided to replace the file that is there.
    var replaces = false
    var hasParts = true

    static let all = [false, true].flatMap { moves in
        [false, true].flatMap { replaces in
            [false, true].map { Way(moves: moves, replaces: replaces, hasParts: $0) }
        }
    }

    var testDescription: String {
        "\(moves ? "move" : "copy")\(replaces ? ", replaces" : "")\(hasParts ? ", parts" : ", one request")"
    }
}

private struct Case {
    let way: Way
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    var recorded: RecordingFileSystem { didSet { setup.destination = recorded } }
    var setup: ItemCopySetup

    init(_ way: Way = Way(), hidesSize: Bool = false) async throws {
        self.way = way
        let partSize = way.hasParts ? chunk : 64
        source = try await fromAndTo()
        try await source.put(content, at: "from/file", longAgo)
        destination = try await fromAndTo(far, publishing(), partSize: partSize)
        recorded = RecordingFileSystem(destination)
        var from = RecordingFileSystem(source)
        if hidesSize {
            from.stated = { _, entry in
                Entry(
                    name: entry.name, kind: entry.kind, size: nil, modified: entry.modified, isHidden: false,
                    backendSpecific: [:])
            }
        }
        setup = ItemCopySetup(source: from, try path("from/file"), destination: recorded, try path("to/file"))
        setup.removesSource = way.moves
        if way.replaces {
            try await destination.put(old, at: "to/file")
            setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        }
    }

    /// The copy ends inside its third part.
    func interrupt() async throws {
        var first = setup
        first.destination = FaultyFileSystem(
            recorded, faults: [.failWrite(afterBytes: UInt64(2 * chunk + 1), with: .connectionLost)])
        await #expect(throws: VFSError.connectionLost) { _ = try await first.run(chunkSize: chunk) }
    }

    /// The item in its next run, without what went wrong.
    func again() -> Case {
        var next = self
        next.setup = setup.again()
        next.setup.source = source
        next.recorded = RecordingFileSystem(destination)
        return next
    }

    func run() async throws -> ItemDetails { try await setup.run(chunkSize: chunk) }

    func checkIsDone(_ details: ItemDetails, _ expected: Data = content) async throws {
        #expect(try await destination.content("to/file") == expected)
        #expect(try await destination.names(in: "to") == ["file"])
        #expect(try await source.content("from/file") == (way.moves ? nil : content))
        #expect(!details.isDirectPartial)
        #expect(details.uploadID == nil)
        #expect(details.step == (way.moves ? .copied : .none))
        #expect(setup.control.bytesDone == UInt64(content.count))
        #expect(recorded.openStreams == 0)
    }
}

/// Which upload an item goes on with and gives up: only the one whose id is in its journal (transfers.md section 7.2).
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_UploadOwnership {
    /// Another client uploads the same parts for the same name while the item waits.
    @Test(arguments: [false, true], [false, true])
    func theUploadOfAnotherClientIsNeitherContinuedNorDropped(isOwnGone: Bool, moves: Bool) async throws {
        let first = try await Case(Way(moves: moves))
        try await first.interrupt()
        let own = try #require(first.setup.item.uploadID)
        #expect(try await first.destination.length(of: own) == UInt64(2 * chunk))
        let other = try await first.destination.leaveUpload(twoParts, at: "to/file")
        if isOwnGone {
            let options = WriteOptions(mode: .truncate, uploadID: own)
            await (try await first.destination.openWrite(path("to/file"), options: options)).abort()
        }
        #expect(try await first.source.content("from/file") == content)

        let next = first.again()
        try await next.checkIsDone(try await next.run())
        #expect(next.recorded.options.first?.uploadID == own)
        #expect(next.recorded.bytesWritten == UInt64(isOwnGone ? content.count : chunk))
        #expect(try await next.destination.length(of: own) == nil)
        #expect(try await next.destination.length(of: other) == UInt64(2 * chunk))
    }

    /// Nobody is asked about it either, also where a file is replaced.
    @Test(arguments: [false, true])
    func anUploadThatWasThereBeforeIsLeftAlone(replaces: Bool) async throws {
        let copy = try await Case(Way(replaces: replaces))
        let other = try await copy.destination.leaveUpload(twoParts, at: "to/file")
        try await copy.checkIsDone(try await copy.run())
        #expect(copy.recorded.calls(.resumableWriteOffset) == [])
        #expect(try await copy.destination.length(of: other) == UInt64(2 * chunk))
    }

    @Test func theIDIsSavedBeforeTheFirstByte() async throws {
        var copy = try await Case()
        let writes = Recorder<Int>()
        copy.setup.beforeSave = { [recorded = copy.recorded] details in
            if details.uploadID != nil { writes.append(recorded.writes) }
        }
        try await copy.interrupt()
        #expect(writes.values.first == 0)
        // The claim is older than the upload.
        let claim = try #require(copy.setup.saved.values.first)
        #expect(claim.isDirectPartial && claim.uploadID == nil)
    }

    /// The upload begins with its first whole part if the size is not known.
    @Test func anIDThatComesLateIsSavedBeforeTheNextByte() async throws {
        var copy = try await Case(hidesSize: true)
        let writes = Recorder<Int>()
        copy.setup.beforeSave = { [recorded = copy.recorded] details in
            if details.uploadID != nil { writes.append(recorded.writes) }
        }
        try await copy.interrupt()
        #expect(writes.values.first == 1)
        #expect(copy.setup.item.uploadID != nil)
    }

    /// Without a whole part nothing is kept, and the journal forgets the id.
    @Test func anUploadThatWasNotKeptIsForgotten() async throws {
        var copy = try await Case()
        let recorded = copy.recorded
        copy.setup.destination = FaultyFileSystem(recorded, faults: [.failWrite(afterBytes: 1, with: .connectionLost)])
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.saved.values.contains { $0.uploadID != nil })
        #expect(copy.setup.item.isDirectPartial && copy.setup.item.uploadID == nil)
        let next = copy.again()
        try await next.checkIsDone(try await next.run())
    }

    @Test func aCancelledItemDropsOnlyItsOwnUpload() async throws {
        let copy = try await Case(Way(replaces: true))
        let before = try await copy.destination.leaveUpload(twoParts, at: "to/file")
        try await copy.interrupt()
        let own = try #require(copy.setup.item.uploadID)
        let after = try await copy.destination.leaveUpload(twoParts, at: "to/file")
        try await copy.setup.discard()
        #expect(try await copy.destination.length(of: own) == nil)
        for other in [before, after] {
            #expect(try await copy.destination.length(of: other) == UInt64(2 * chunk))
        }
        #expect(try await copy.destination.content("to/file") == old)
    }

    /// Another client makes a folder of the name while the item waits.
    @Test(arguments: [false, true])
    func anUploadWhoseNameAFolderHasTakenIsDropped(isDiscarded: Bool) async throws {
        let copy = try await Case()
        try await copy.interrupt()
        let own = try #require(copy.setup.item.uploadID)
        try await copy.destination.createDirectory(path("to/file"))
        if isDiscarded {
            try await copy.setup.discard()
        } else {
            let next = copy.again()
            _ = try await raised { try await next.run() }
            #expect(next.setup.item.uploadID == nil)
        }
        #expect(try await copy.destination.length(of: own) == nil)
        #expect(try await copy.destination.stat(path("to/file"), followSymlinks: false).kind == .directory)
    }

    /// From a journal of version 2, or after a crash between the opening and the save.
    @Test(arguments: [false, true])
    func aClaimWithoutAnIDTouchesNoUpload(isDiscarded: Bool) async throws {
        var copy = try await Case()
        copy.setup.details.isDirectPartial = true
        copy.setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: longAgo, etag: nil)
        let other = try await copy.destination.leaveUpload(twoParts, at: "to/file")
        if isDiscarded {
            try await copy.setup.discard()
            #expect(copy.recorded.calls(.openWrite) == [])
        } else {
            try await copy.checkIsDone(try await copy.run())
            #expect(copy.recorded.options.map(\.mode) == [.create])
        }
        #expect(try await copy.destination.length(of: other) == UInt64(2 * chunk))
    }
}

/// An object that `finish` or a copy by the server has made without an answer is known in the next run (transfers.md
/// section 14.3).
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_UnansweredPublication {
    enum Fate: CaseIterable, Sendable {
        /// The store has done it, and the connection was lost.
        case answerLost
        /// The store has done it, and the item was paused.
        case paused
        case notDone
    }

    /// The error that a paused run ends with. The task is cancelled, as by the queue.
    private static func pause() throws {
        withUnsafeCurrentTask { $0?.cancel() }
        try Task.checkCancellation()
    }

    /// Runs the item in a task of its own, which `pause` can cancel. It ends with an error.
    private func end(_ setup: ItemCopySetup) async {
        let result = await Task { try await setup.run(chunkSize: chunk) }.result
        if case .success = result { Issue.record("The run did not end with an error.") }
    }

    /// The first run, which never hears what became of its `finish`.
    private func publish(_ copy: Case, _ fate: Fate) async throws {
        var first = copy
        let steps = Recorder<TransferItem.Step?>()
        var recorded = copy.recorded
        recorded.before = { [saved = copy.setup.saved] call in
            guard call.operation == .finish else { return }
            steps.append(saved.values.last?.step)
            if fate == .notDone { throw VFSError.connectionLost }
        }
        recorded.afterFinish = { if fate == .paused { try Self.pause() } else { throw VFSError.connectionLost } }
        first.recorded = recorded
        await end(first.setup)
        #expect(steps.values == [.published])
        #expect(copy.setup.item.step == .published)
        #expect(try await copy.source.content("from/file") == content)
        let expected = fate == .notDone ? (copy.way.replaces ? old : nil) : content
        #expect(try await copy.destination.content("to/file") == expected)
    }

    @Test(arguments: Way.all, Fate.allCases)
    fileprivate func theItemEndsWithoutAQuestion(_ way: Way, _ fate: Fate) async throws {
        let copy = try await Case(way)
        try await publish(copy, fate)
        let own = copy.setup.item.uploadID
        #expect((own != nil) == way.hasParts)
        // Only what `finish` has not taken is there to go on from.
        #expect(try await (copy.destination.length(of: own) != nil) == (fate == .notDone && way.hasParts))
        let next = copy.again()
        try await next.checkIsDone(try await next.run())
        switch (fate, way.hasParts) {
        case (.notDone, true):
            #expect(next.recorded.options.map(\.mode) == [.resume(at: UInt64(content.count))])
            #expect(next.recorded.bytesWritten == 0)
        case (.notDone, false): #expect(next.recorded.bytesWritten == UInt64(content.count))
        default: #expect(next.recorded.calls(.openWrite) == [])
        }
        #expect(try await copy.destination.length(of: own) == nil)
    }

    /// Somebody else has put an object of the same size there since.
    @Test(arguments: Way.all, Fate.allCases)
    fileprivate func anObjectOfSomebodyElseIsNotTakenForOurs(_ way: Way, _ fate: Fate) async throws {
        let copy = try await Case(way)
        try await publish(copy, fate)
        try await copy.destination.put(foreign, at: "to/file")
        let next = copy.again()
        // An upload that is still there was not finished, and one PutObject leaves nothing that would tell. An upload that
        // is gone was finished, or dropped by the store for that of somebody else: the decision was about another file.
        if way.replaces, fate == .notDone || !way.hasParts {
            try await next.checkIsDone(try await next.run())
        } else if way.replaces || way.moves || fate == .notDone && way.hasParts {
            #expect(try await raised { try await next.run() }.askedKind == .fileExists)
            #expect(try await copy.destination.content("to/file") == foreign)
            #expect(try await copy.source.content("from/file") == content)
        } else {
            // A copy goes by the size, because it removes nothing.
            try await next.checkIsDone(try await next.run(), foreign)
        }
    }

    /// `finish` has answered, so the decision is used up: it was about the file that is gone.
    @Test(arguments: [false, true])
    func aDecisionCountsOnlyOnce(moves: Bool) async throws {
        var copy = try await Case(Way(moves: moves, replaces: true))
        copy.setup.asks = { $0.verification = .readBack }
        copy.recorded.before = { if $0.operation == .openRead { throw VFSError.connectionLost } }
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.run() }
        #expect(copy.setup.item.step == .published)
        try await copy.destination.put(foreign, at: "to/file")
        let next = copy.again()
        #expect(try await raised { try await next.run() }.askedKind == .fileExists)
        #expect(try await copy.destination.content("to/file") == foreign)
        #expect(try await copy.source.content("from/file") == content)
    }

    /// The old file has the size of the source, and a policy replaces it: neither says that the copy was made.
    @Test(arguments: [false, true], Fate.allCases)
    func anOldFileOfTheSameSizeIsReplaced(moves: Bool, _ fate: Fate) async throws {
        var copy = try await Case(Way(moves: moves, hasParts: false))
        try await copy.destination.put(foreign, at: "to/file")
        copy.setup.policy = .overwrite
        var recorded = copy.recorded
        recorded.before = { if fate == .notDone, $0.operation == .finish { throw VFSError.connectionLost } }
        recorded.afterFinish = { if fate == .paused { try Self.pause() } else { throw VFSError.connectionLost } }
        copy.recorded = recorded
        await end(copy.setup)
        let next = copy.again()
        try await next.checkIsDone(try await next.run())
        #expect(next.recorded.calls(.openWrite).count == (fate == .notDone ? 1 : 0))
    }

    /// The date of what a move replaces stays new, and the next run hears of that from the journal.
    @Test(arguments: [false, true])
    func aReplacingMoveLeavesTheNewDateAlsoInTheNextRun(isInterrupted: Bool) async throws {
        let source = try await fromAndTo()
        try await source.put(content, at: "from/file", longAgo)
        let destination = try await fromAndTo(far, publishing { $0.setModified = true }, partSize: chunk)
        try await destination.put(old, at: "to/file")
        var recorded = RecordingFileSystem(destination)
        if isInterrupted { recorded.afterFinish = { throw VFSError.connectionLost } }
        var setup = ItemCopySetup(source: source, try path("from/file"), destination: recorded, try path("to/file"))
        setup.removesSource = true
        setup.policy = .overwrite
        if isInterrupted {
            await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
            setup = setup.again()
            setup.destination = destination
        }
        #expect(try await setup.run(chunkSize: chunk).warnings == ["attributesDropped"])
        #expect(try await destination.stat(path("to/file"), followSymlinks: false).modified != longAgo)
        #expect(try await source.content("from/file") == nil)
    }

    // MARK: A copy by the server

    enum ServerFate: CaseIterable, Sendable { case answerLost, paused, notDone }

    /// One file system that publishes and cannot rename.
    private func serverSide(moves: Bool) async throws -> (memory: InMemoryFileSystem, setup: ItemCopySetup) {
        let memory = try await fromAndTo(far, publishing(), partSize: chunk)
        try await memory.put(content, at: "from/file")
        var setup = ItemCopySetup(source: memory, try path("from/file"), destination: memory, try path("to/file"))
        setup.removesSource = moves
        return (memory, setup)
    }

    private func again(_ setup: ItemCopySetup, on memory: InMemoryFileSystem) -> (RecordingFileSystem, ItemCopySetup) {
        let recorded = RecordingFileSystem(memory)
        var next = setup.again()
        (next.source, next.destination) = (recorded, recorded)
        return (recorded, next)
    }

    /// The first run, which never hears what became of its copy.
    private func copyWithin(_ memory: InMemoryFileSystem, _ setup: ItemCopySetup, _ fate: ServerFate) async throws {
        let before = Recorder<ItemDetails?>()
        var recorded = RecordingFileSystem(memory)
        recorded.before = { [saved = setup.saved] call in
            guard call.operation == .copyWithinFileSystem else { return }
            before.append(saved.values.last)
            if fate != .notDone {
                try await memory.copyWithinFileSystem(call.paths[0], to: call.paths[1], progress: nil)
            }
            if fate == .paused { try Self.pause() } else { throw VFSError.connectionLost }
        }
        var first = setup
        (first.source, first.destination) = (recorded, recorded)
        await end(first)
        #expect(before.values.map { $0?.step } == [.published])
        #expect(before.values.first??.wasServerSide == true)
        #expect(setup.item.step == .published)
        #expect(try await memory.content("from/file") == content)
    }

    @Test(arguments: [false, true], ServerFate.allCases)
    func aCopyByTheServerEndsWithoutAQuestion(moves: Bool, _ fate: ServerFate) async throws {
        let (memory, setup) = try await serverSide(moves: moves)
        try await copyWithin(memory, setup, fate)
        let (recorded, next) = again(setup, on: memory)
        let details = try await next.run(chunkSize: chunk)
        #expect(details.wasServerSide)
        #expect(details.step == (moves ? .copied : .none))
        #expect(recorded.calls(.copyWithinFileSystem).count == (fate == .notDone ? 1 : 0))
        #expect(recorded.calls(.openWrite) == [])
        #expect(try await memory.content("to/file") == content)
        #expect(try await memory.names(in: "to") == ["file"])
        #expect(try await memory.content("from/file") == (moves ? nil : content))
        #expect(next.control.bytesDone == UInt64(content.count))
    }

    @Test(arguments: [false, true], ServerFate.allCases)
    func whatSomebodyElseHasPutThereIsNotTakenForTheCopy(moves: Bool, _ fate: ServerFate) async throws {
        let (memory, setup) = try await serverSide(moves: moves)
        try await copyWithin(memory, setup, fate)
        try await memory.put(foreign, at: "to/file")
        let next = again(setup, on: memory).1
        if moves {
            #expect(try await raised { try await next.run(chunkSize: chunk) }.askedKind == .fileExists)
        } else {
            _ = try await next.run(chunkSize: chunk)
        }
        #expect(try await memory.content("to/file") == foreign)
        #expect(try await memory.content("from/file") == content)
    }

    /// Between the look at the name and the copy.
    @Test(arguments: [false, true])
    func anObjectThatAppearsMeanwhileIsAskedAbout(moves: Bool) async throws {
        let (memory, setup) = try await serverSide(moves: moves)
        var (recorded, first) = again(setup, on: memory)
        recorded.before = { call in
            if call.operation == .copyWithinFileSystem { try await memory.put(foreign, at: "to/file") }
        }
        (first.source, first.destination) = (recorded, recorded)
        let conflict = try await raised { [first] in try await first.run(chunkSize: chunk) }
        #expect(conflict.askedKind == .fileExists)
        #expect(first.item.step == .none)
        #expect(try await memory.content("to/file") == foreign)
        #expect(try await memory.content("from/file") == content)
    }

    @Test(arguments: [false, true])
    func aRefusedCopyByTheServerIsStreamed(moves: Bool) async throws {
        let (memory, setup) = try await serverSide(moves: moves)
        var (recorded, first) = again(setup, on: memory)
        let atOpening = Recorder<ItemDetails?>()
        recorded.unsupported = [.copyWithinFileSystem]
        recorded.before = { [saved = first.saved] call in
            if call.operation == .openWrite { atOpening.append(saved.values.last) }
        }
        (first.source, first.destination) = (recorded, recorded)
        let details = try await first.run(chunkSize: chunk)
        #expect(atOpening.values.map { $0?.step } == [TransferItem.Step.none])
        #expect(atOpening.values.first??.wasServerSide == false)
        #expect(!details.wasServerSide)
        #expect(try await memory.content("to/file") == content)
        #expect(try await memory.content("from/file") == (moves ? nil : content))
    }

    /// A rename that is not possible becomes such a copy.
    @Test func aMoveWithoutARenameIsDoneInTheNextRun() async throws {
        let memory = try await fromAndTo(far, publishing(), partSize: chunk)
        try await memory.put(content, at: "from/file")
        var recorded = RecordingFileSystem(memory)
        recorded.unsupported = [.rename]
        recorded.before = { call in
            guard call.operation == .copyWithinFileSystem else { return }
            try await memory.copyWithinFileSystem(call.paths[0], to: call.paths[1], progress: nil)
            throw VFSError.connectionLost
        }
        let first = try Performing(.moveByRename, from: (recorded, "from/file"), to: (recorded, "to/file"))
        await #expect(throws: VFSError.connectionLost) { try await first.run(chunkSize: chunk) }
        #expect(first.savedItem.step == .published)
        #expect(try await memory.content("from/file") == content)
        var next = first.again(after: .connectionLost)
        (next.source, next.destination) = (memory, memory)
        try await next.run(chunkSize: chunk)
        #expect(try await memory.content("from/file") == nil)
        #expect(try await memory.content("to/file") == content)
    }
}
