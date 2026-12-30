import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// Chunks and parts are small, so that a small file has several of both.
private let chunk = 16
private let content = bytes(5 * chunk + 7, seed: 1)
/// Another version of the source, as long as the first.
private let changed = bytes(content.count, seed: 2)
private let old = bytes(9, seed: 3)
private let start = Data(content.prefix(2 * chunk))
private let longAgo = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
private let later = Timestamp(seconds: 981_173_206, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
private let partName = "to/.file.cfmpart"
private let oldName = "to/.file.cfmold"

/// A copy of `/from/file` to `/to/file`.
private struct Case: Sendable {
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    let partial: Partial
    var setup: ItemCopySetup

    init(_ partial: Partial = .temporaryFile, _ capabilities: Capabilities? = nil) async throws {
        self.partial = partial
        source = try await fromAndTo(partSize: chunk)
        try await source.put(content, at: "from/file", longAgo)
        destination = try await fromAndTo(far, capabilities ?? partial.capabilities, partSize: chunk)
        setup = ItemCopySetup(
            source: source, try path("from/file"), destination: destination, try path("to/file"))
    }

    var length: UInt64? { get async throws { try await partial.length(on: destination) } }

    /// A run that loses the connection after some bytes, and the next one.
    mutating func interrupt(afterBytes count: Int = 2 * chunk) async throws {
        setup.destination = FaultyFileSystem(
            destination, faults: [.failWrite(afterBytes: UInt64(count), with: .connectionLost)])
        let first = self
        await #expect(throws: VFSError.connectionLost) { try await first.run() }
        setup = setup.again()
        setup.destination = destination
    }

    /// What a run opens at the destination, and how.
    @discardableResult
    mutating func record(
        _ before: @escaping @Sendable (RecordingFileSystem.Call) async throws -> Void = { _ in }
    ) -> RecordingFileSystem {
        var recorded = RecordingFileSystem(destination)
        recorded.before = before
        setup.destination = recorded
        return recorded
    }

    @discardableResult
    func run() async throws -> ItemDetails {
        let details = try await setup.run(chunkSize: chunk)
        #expect(details.tempName == nil)
        #expect(!details.isDirectPartial)
        return details
    }

    /// What a run ends with that finds something to ask or to skip.
    func conflict() async throws -> ConflictOutcome { try await raised { try await run() } }

    /// The next run as the queue starts it when the user has answered `outcome`.
    func answered(_ outcome: ConflictOutcome, _ decision: ConflictDecision) throws -> Case {
        let kind = try #require(outcome.askedKind)
        var next = self
        next.setup = setup.again()
        next.setup.details.conflict = JobItem.ItemConflict(
            kind: kind, decision: decision, earlier: next.setup.details.conflict?.answer(besides: kind),
            isAboutOldFile: outcome.isAboutOldFile)
        return next
    }

    func checkResult(_ expected: Data = content) async throws {
        #expect(try await destination.content("to/file") == expected)
        #expect(try await destination.names(in: "to") == ["file"])
        #expect(try await destination.resumableWriteOffset(setup.to) == nil)
    }
}

/// Partial data about which the user decides (transfers.md sections 7.2 and 9.1).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsResume: SchedulerFixtures {
    // MARK: The setting

    @Test(arguments: Partial.allCases, [ConflictDecision.resume, .startOver, .skip])
    fileprivate func anInterruptedItemAsksWithoutTheSetting(
        _ partial: Partial, _ decision: ConflictDecision
    ) async throws {
        for replaces in [false, true] {
            var copy = try await Case(partial)
            copy.setup.resumesAutomatically = false
            if replaces { try await copy.destination.put(old, at: "to/file") }
            if replaces { copy.setup.policy = .overwrite }
            try await copy.interrupt()
            let held = try #require(try await copy.length)

            // Also when it is asked again, as after a restart of the engine.
            var question = try await copy.conflict()
            #expect(copy.setup.saved.values.isEmpty)
            question = try await copy.conflict()
            #expect(question.askedKind == .partialExists)
            #expect(question.offersResume)
            #expect(question.askedName == (partial == .upload ? "file" : ".file.cfmpart"))
            #expect(try await copy.length == held)

            var next = try copy.answered(question, decision)
            let recorded = next.record()
            if decision == .skip {
                #expect(try await next.conflict() == .skip(warning: nil))
                #expect(try await copy.length == nil)
                #expect(try await copy.destination.content("to/file") == (replaces ? old : nil))
                continue
            }
            #expect(try await next.run().conflict == nil)
            try await next.checkResult()
            let kept = decision == .resume ? held : 0
            #expect(recorded.bytesWritten == UInt64(content.count) - kept)
            let mode = recorded.calls(.openWrite).first?.mode
            if decision == .resume { #expect(mode == .resume(at: held)) } else { #expect(mode != .resume(at: held)) }
        }
    }

    /// An answer is for one interruption.
    @Test(arguments: Partial.allCases, [ConflictDecision.resume, .startOver])
    fileprivate func theNextInterruptionAsksAgain(_ partial: Partial, _ decision: ConflictDecision) async throws {
        var copy = try await Case(partial)
        copy.setup.resumesAutomatically = false
        try await copy.interrupt()
        let question = try await copy.conflict()
        copy = try copy.answered(question, decision)
        try await copy.interrupt(afterBytes: chunk)
        #expect(copy.setup.details.conflict == nil)
        #expect(try await copy.conflict().offersResume)
    }

    /// With the setting, what was remembered for a question does not decide where nothing is asked.
    @Test(arguments: [ConflictDecision.startOver, .skip])
    func aRememberedChoiceDoesNotStopTheAutomaticResume(_ remembered: ConflictDecision) async throws {
        var copy = try await Case()
        copy.setup.remembered = [.partialExists: remembered]
        try await copy.interrupt()
        let recorded = copy.record()
        try await copy.run()
        try await copy.checkResult()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(2 * chunk))])
    }

    /// The answer to skip also counts if the partial data has gone meanwhile.
    @Test func skipIsKeptWithoutPartialData() async throws {
        var copy = try await Case()
        copy.setup.resumesAutomatically = false
        try await copy.interrupt()
        let question = try await copy.conflict()
        try await copy.destination.remove(path(partName))
        let next = try copy.answered(question, .skip)
        #expect(try await next.conflict() == .skip(warning: nil))
        #expect(try await copy.destination.names(in: "to") == [])
    }

    // MARK: A changed source

    @Test(arguments: Partial.allCases, [false, true])
    fileprivate func aChangedSourceIsAskedAboutUnderAsk(_ partial: Partial, isAutomatic: Bool) async throws {
        var copy = try await Case(partial)
        copy.setup.resumesAutomatically = isAutomatic
        try await copy.interrupt()
        let held = try await copy.length
        try await copy.source.put(changed, at: "from/file", later)
        // A choice to resume counts for nothing here.
        copy.setup.remembered = [.partialExists: .resume]
        let question = try await copy.conflict()
        #expect(question.askedKind == .partialExists)
        #expect(!question.offersResume)
        #expect(try await copy.length == held)
        let refused = try copy.answered(question, .resume)
        #expect(try await refused.conflict() == question)
        #expect(try await copy.length == held)

        let next = try copy.answered(question, .startOver)
        try await next.run()
        try await next.checkResult(changed)
    }

    @Test(arguments: Partial.allCases, [ConflictPolicy.skip, .overwrite, .overwriteIfNewer, .keepBoth, .resume])
    fileprivate func aChangedSourceStartsOverUnderEveryOtherPolicy(
        _ partial: Partial, _ policy: ConflictPolicy
    ) async throws {
        var copy = try await Case(partial)
        copy.setup.policy = policy
        try await copy.interrupt()
        try await copy.source.put(changed, at: "from/file", later)
        try await copy.run()
        try await copy.checkResult(changed)
    }

    // MARK: The policy `resume`

    @Test(arguments: [0, 1, 2 * chunk, content.count - 1])
    func thePolicyContinuesASmallerFile(length: Int) async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(content.prefix(length), at: "to/file")
        let recorded = copy.record()
        let details = try await copy.run()
        try await copy.checkResult()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(length))])
        #expect(recorded.bytesWritten == UInt64(content.count - length))
        #expect(details.verification == .passed)
        #expect(copy.setup.control.bytesDone == UInt64(content.count))
        #expect(try await copy.destination.stat(path("to/file"), followSymlinks: false).modified == longAgo)
    }

    /// Also where the server could copy the file by itself.
    @Test func thePolicyContinuesWithinOneFileSystem() async throws {
        let files = try await fromAndTo(partSize: chunk)
        try await files.put(content, at: "from/file", longAgo)
        try await files.put(start, at: "to/file")
        let recorded = RecordingFileSystem(files)
        var setup = ItemCopySetup(source: recorded, try path("from/file"), destination: recorded, try path("to/file"))
        setup.policy = .resume
        #expect(try await !setup.run(chunkSize: chunk).wasServerSide)
        #expect(try await files.content("to/file") == content)
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(start.count))])
    }

    /// The file stays the user's: it is longer by what has arrived, a cancel leaves it, and the next run goes on.
    @Test func anInterruptedContinuationGoesOnAtTheEnd() async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        copy.setup.resumesAutomatically = false
        try await copy.destination.put(start, at: "to/file")
        try await copy.interrupt(afterBytes: chunk)
        let longer = try #require(try await copy.destination.content("to/file"))
        #expect(longer == content.prefix(longer.count))
        #expect(longer.count > start.count)
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/file") == longer)

        let recorded = copy.record()
        var other = copy
        try await copy.run()
        try await copy.checkResult()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(longer.count))])

        // The first part would be of another version.
        try await other.destination.put(longer, at: "to/file")
        try await other.source.put(changed, at: "from/file", later)
        other.setup = other.setup.again()
        #expect(try await other.conflict().askedKind == .fileExists)
        #expect(try await other.destination.content("to/file") == longer)
    }

    /// After a crash its end can be missing or wrong. The user's file stays, and is not continued.
    @Test(arguments: [TransferItem.Step.none, .continuing])
    func aDoubtfulFileIsAskedAbout(step: TransferItem.Step) async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(start, at: "to/file")
        copy.setup.details.sourceSnapshot = Snapshot(try await copy.source.stat(copy.setup.from, followSymlinks: false))
        copy.setup.details.step = step
        copy.setup.details.distrustsPartialData = true
        let recorded = copy.record()
        let question = try await copy.conflict()
        #expect(question.askedKind == .fileExists)
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(try await copy.destination.content("to/file") == start)

        copy = try copy.answered(question, .replace)
        #expect(try await !copy.run().distrustsPartialData)
        try await copy.checkResult()
    }

    /// The run ended after the last byte, and before the file was finished.
    @Test(arguments: [false, true], [false, true])
    func aFileThatWasContinuedToTheEndIsDone(isDoubtful: Bool, hasChanged: Bool) async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(content, at: "to/file")
        copy.setup.details.sourceSnapshot = Snapshot(try await copy.source.stat(copy.setup.from, followSymlinks: false))
        copy.setup.details.step = .continuing
        copy.setup.details.distrustsPartialData = isDoubtful
        if hasChanged { try await copy.source.put(changed, at: "from/file", later) }
        let recorded = copy.record()
        if isDoubtful || hasChanged {
            #expect(try await copy.conflict().askedKind == .fileExists)
            #expect(recorded.calls(.openWrite).isEmpty)
        } else {
            #expect(try await copy.run().step == .none)
            #expect(try await copy.destination.stat(path("to/file"), followSymlinks: false).modified == longAgo)
            #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(content.count))])
            #expect(recorded.bytesWritten == 0)
        }
        #expect(try await copy.destination.content("to/file") == content)
    }

    /// The snapshot is that of the lister. Only for a first run may it be less exact than `stat`.
    @Test(arguments: [false, true])
    func theDateOfTheListerCanBeLessExact(hasCopied: Bool) async throws {
        for listed in [
            Timestamp(seconds: longAgo.seconds - 6, nanoseconds: 0, precision: .minute, zoneKnown: true), nil,
        ] {
            var copy = try await Case()
            copy.setup.policy = .resume
            copy.setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: listed, etag: nil)
            copy.setup.details.step = hasCopied ? .continuing : .none
            try await copy.destination.put(start, at: "to/file")
            if hasCopied {
                #expect(try await copy.conflict().askedKind == .fileExists)
            } else {
                try await copy.run()
                try await copy.checkResult()
            }
        }
    }

    enum Obstacle: CaseIterable, Sendable {
        case sameSize, larger, link, folder, noResumeRead, noResumeWrite, publishesOnFinish, move, collision
    }

    @Test(arguments: Obstacle.allCases)
    func thePolicyAsksWhereItCannotContinue(_ obstacle: Obstacle) async throws {
        var copy = try await Case(
            .temporaryFile,
            capabilities {
                $0.resumeWrite = obstacle != .noResumeWrite
                $0.sinkPublishesAtomically = obstacle == .publishesOnFinish
            })
        copy.setup.policy = .resume
        var kind = ConflictKind.fileExists
        switch obstacle {
        case .sameSize: try await copy.destination.put(changed, at: "to/file")
        case .larger: try await copy.destination.put(content + old, at: "to/file")
        case .link: try await copy.destination.createSymlink(at: path("to/file"), target: "x")
        case .folder:
            try await copy.destination.createDirectory(path("to/file"))
            kind = .typeMismatch
        case .noResumeRead:
            copy.setup.source = copy.source.view(capabilities: capabilities { $0.resumeRead = false })
        case .move: copy.setup.removesSource = true
        case .collision:
            copy.setup.collides = true
            kind = .caseCollision
        case .noResumeWrite, .publishesOnFinish: break
        }
        if try await copy.destination.entryIfPresent(at: path("to/file")) == nil {
            try await copy.destination.put(start, at: "to/file")
        }
        let before = try await copy.destination.tree("to")
        let recorded = copy.record()
        #expect(try await copy.conflict().askedKind == kind)
        #expect(recorded.calls(.openWrite).isEmpty)
        #expect(try await copy.destination.tree("to") == before)
    }

    /// The server says that it can and then refuses.
    @Test func aRefusalLeavesTheExistingFileAndAsks() async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(start, at: "to/file")
        let recorded = copy.record {
            if $0.operation == .openWrite { throw VFSError.unsupported(operation: "resume") }
        }
        #expect(try await copy.conflict().askedKind == .fileExists)
        #expect(recorded.calls(.openWrite).count == 1)
        #expect(try await copy.destination.content("to/file") == start)
    }

    /// The first part was not of the source. The user's file is not deleted for that.
    @Test func aContinuedFileThatDiffersIsAskedAbout() async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        copy.setup.asks = { $0.verification = .readBack }
        try await copy.destination.put(old, at: "to/file")
        #expect(try await copy.conflict().askedKind == .fileExists)
        #expect(try await copy.destination.content("to/file") == old + content.dropFirst(old.count))
        // With `published` the next run would check the file again and drop the answer.
        #expect(copy.setup.item.step == .continuing)
    }

    // MARK: A partial file of somebody else

    /// Resume is offered under check 3, and if the file was written after the source.
    @Test(
        arguments: [
            (1, later, true), (content.count, later, true), (0, later, false), (content.count + 1, later, false),
            (2 * chunk, longAgo, false), (2 * chunk, nil, false),
        ] as [(Int, Timestamp?, Bool)])
    func aForeignPartialFileOffersResume(_ length: Int, _ modified: Timestamp?, _ canResume: Bool) async throws {
        let whole = content + old
        for policy in [ConflictPolicy.ask, .overwrite, .resume] {
            var copy = try await Case()
            copy.setup.policy = policy
            try await copy.destination.put(whole.prefix(length), at: partName)
            copy.setup.destination = dated(copy.destination) { _ in modified }
            let question = try await copy.conflict()
            #expect(question.askedKind == .partialExists)
            #expect(question.offersResume == canResume)
            #expect(try await copy.destination.content(partName) == whole.prefix(length))

            // Checked once more when the answer has come.
            var next = try copy.answered(question, .resume)
            guard canResume else {
                #expect(try await next.conflict() == question)
                #expect(try await copy.destination.content(partName) == whole.prefix(length))
                continue
            }
            let recorded = next.record()
            #expect(try await next.run().conflict == nil)
            try await next.checkResult()
            #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(length))])
        }
    }

    /// The upload of another client has no temporary name, and is in nobody's way.
    @Test func aForeignUploadIsNoQuestion() async throws {
        let copy = try await Case(.upload)
        let sink = try await copy.destination.openWrite(copy.setup.to, options: WriteOptions(mode: .create))
        try await sink.write(start)
        await sink.abort()
        let other = try #require(await sink.uploadID)
        try await copy.run()
        #expect(try await copy.destination.content("to/file") == content)
        #expect(
            try await copy.destination.resumableWriteOffset(copy.setup.to, uploadID: other) == UInt64(start.count))
    }

    /// Two questions, and neither answer takes the other away.
    @Test func aForeignPartialFileBesideAnExistingFile() async throws {
        var copy = try await Case()
        try await copy.destination.put(old, at: "to/file")
        try await copy.destination.put(start, at: partName)
        let first = try await copy.conflict()
        #expect(first.askedKind == .partialExists)
        copy = try copy.answered(first, .resume)
        let second = try await copy.conflict()
        #expect(second.askedKind == .fileExists)
        #expect(try await copy.destination.content(partName) == start)
        copy = try copy.answered(second, .replace)
        let recorded = copy.record()
        try await copy.run()
        try await copy.checkResult()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(start.count))])
    }

    // MARK: What an answer is about

    /// The name was free when the item looked, so the answer to replace what had it is used up.
    @Test func anAnswerAboutAFileThatIsGoneDoesNotComeBack() async throws {
        var copy = try await Case()
        copy.setup.resumesAutomatically = false
        copy.setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        try await copy.destination.put(old, at: "to/file")
        try await copy.interrupt()
        try await copy.destination.remove(path("to/file"))
        let question = try await copy.conflict()
        #expect(question.askedKind == .partialExists)
        try await copy.destination.put(old, at: "to/file")
        copy = try copy.answered(question, .resume)
        #expect(try await copy.conflict().askedKind == .fileExists)
        #expect(try await copy.destination.content("to/file") == old)
    }

    /// Both temporary names are taken by somebody else, and each is asked about by itself.
    @Test func theAnswerForOnePartialFileIsNotUsedForTheOther() async throws {
        var copy = try await Case(.temporaryFile, capabilities { $0.atomicRename = false })
        try await copy.destination.put(old, at: "to/file")
        try await copy.destination.put(start, at: partName)
        try await copy.destination.put(old, at: "to/.file.cfmold")
        var asked: [String?] = []
        for decision in [ConflictDecision.startOver, .resume, .replace] {
            let question = try await copy.conflict()
            asked.append(question.askedName)
            #expect(try await copy.destination.content(partName) == start)
            copy = try copy.answered(question, decision)
        }
        #expect(asked == [".file.cfmold", ".file.cfmpart", "file"])
        let recorded = copy.record()
        try await copy.run()
        try await copy.checkResult()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(start.count))])
    }

    /// The answer was about the item's own data, or about what somebody else has left under the temporary name.
    @Test(arguments: [false, true])
    func startOverIsNotForAnOldFileThatAppearsLater(isForeign: Bool) async throws {
        var copy = try await Case(.temporaryFile, capabilities { $0.atomicRename = false })
        copy.setup.resumesAutomatically = false
        copy.setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        try await copy.destination.put(old, at: "to/file")
        if isForeign { try await copy.destination.put(start, at: partName) } else { try await copy.interrupt() }
        let first = try await copy.conflict()
        #expect(first.askedName == ".file.cfmpart")
        try await copy.destination.put(old, at: oldName)
        copy = try copy.answered(first, .startOver)
        let second = try await copy.conflict()
        #expect(second.askedName == ".file.cfmold")
        #expect(try await copy.destination.content(oldName) == old)
        #expect(try await copy.destination.content("to/file") == old)
        copy = try copy.answered(second, .startOver)
        if isForeign { copy = try copy.answered(try await copy.conflict(), .startOver) }
        try await copy.run()
        try await copy.checkResult()
    }

    /// The final name is taken during the copy, so the same run judges once more and finds its own complete data.
    @Test func whatThisRunHasMadeIsNotAskedAbout() async throws {
        var copy = try await Case()
        copy.setup.resumesAutomatically = false
        copy.setup.policy = .overwrite
        let once = Once()
        copy.record { [destination = copy.destination] call in
            if call.operation == .rename, once.first() { try await destination.put(old, at: "to/file") }
        }
        try await copy.run()
        try await copy.checkResult()
    }

    /// The partial file went away by itself, and what the item then writes is its own.
    @Test(arguments: [ConflictDecision.startOver, .resume])
    func anAnswerAboutAPartialFileThatIsGoneIsUsedUp(_ decision: ConflictDecision) async throws {
        var copy = try await Case()
        try await copy.destination.put(start, at: partName)
        let question = try await copy.conflict()
        try await copy.destination.remove(path(partName))
        copy = try copy.answered(question, decision)
        try await copy.interrupt()
        #expect(copy.setup.details.conflict == nil)
        let recorded = copy.record()
        try await copy.run()
        #expect(recorded.calls(.openWrite).map(\.mode) == [.resume(at: UInt64(2 * chunk))])
    }

    /// Nothing was written to it yet.
    @Test func aFullDiskDoesNotDeleteAPartialFileThatWasOnlyTakenOver() async throws {
        var copy = try await Case()
        try await copy.destination.put(start, at: partName)
        copy = try copy.answered(try await copy.conflict(), .resume)
        copy.record { if $0.operation == .openWrite { throw VFSError.insufficientSpace } }
        let first = copy
        await #expect(throws: VFSError.insufficientSpace) { try await first.run() }
        #expect(try await copy.destination.content(partName) == start)
        copy.setup = copy.setup.again()
        copy.setup.destination = copy.destination
        try await copy.run()
        try await copy.checkResult()
    }

    /// Nothing is written to it before it is open, so it is still not the item's own, in the next run too.
    @Test func aPartialFileThatWasNeverOpenedIsNotDeleted() async throws {
        var copy = try await Case()
        try await copy.destination.put(start, at: partName)
        copy = try copy.answered(try await copy.conflict(), .resume)
        for error in [VFSError.connectionLost, .insufficientSpace, .insufficientSpace] {
            copy.record { if $0.operation == .openWrite { throw error } }
            let next = copy
            await #expect(throws: error) { try await next.run() }
            copy.setup = copy.setup.again()
            #expect(copy.setup.details.tempName == nil)
            #expect(try await copy.destination.content(partName) == start)
        }
        copy.record()
        try await copy.run()
        try await copy.checkResult()
    }

    /// Also if the file is that of another user, or every retry would end like this one.
    @Test(arguments: [VFSError.unsupported(operation: "resume"), .permissionDenied(.root)])
    func whatTheServerRefusesToGoOnFromIsAskedAboutAgain(_ error: VFSError) async throws {
        var copy = try await Case()
        try await copy.destination.put(start, at: partName)
        copy = try copy.answered(try await copy.conflict(), .resume)
        copy.record {
            if $0.mode == .resume(at: UInt64(start.count)) { throw error }
        }
        let question = try await copy.conflict()
        #expect(question.askedKind == .partialExists)
        #expect(!question.offersResume)
        #expect(try await copy.destination.content(partName) == start)
        copy = try copy.answered(question, .startOver)
        try await copy.run()
        try await copy.checkResult()
    }

    /// It would remove the source for a file whose beginning nobody knows.
    @Test func aMoveDoesNotGoOnFromThePartialFileOfSomebodyElse() async throws {
        var copy = try await Case()
        copy.setup.removesSource = true
        try await copy.destination.put(start, at: partName)
        let question = try await copy.conflict()
        #expect(question.askedKind == .partialExists)
        #expect(!question.offersResume)
    }

    /// What others can read or write must not get the rest of a file that they could not read. Without the permissions of
    /// the source a new file gets the usual ones.
    @Test(arguments: [
        (0o600, 0o600, true, true), (0o644, 0o600, true, false), (0o644, 0o600, false, true),
        (0o644, 0o644, true, true), (0o666, 0o666, true, false), (0o666, 0o666, false, false),
    ])
    func aPartialFileThatIsOpenToOthersIsNotContinued(
        _ mode: UInt16, _ sourceMode: UInt16, _ keepsPermissions: Bool, _ offers: Bool
    ) async throws {
        var copy = try await Case()
        copy.setup.asks = { $0.preservePermissions = keepsPermissions }
        try await copy.destination.put(start, at: partName)
        try await copy.destination.setAttributes(path(partName), AttributeChanges(permissions: mode))
        try await copy.source.setAttributes(path("from/file"), AttributeChanges(permissions: sourceMode))
        #expect(try await copy.conflict().offersResume == offers)
    }

    /// An earlier run has written to the file, and that stays true when the server refuses to go on.
    @Test func anItemThatIsRefusedStillKnowsThatItHasWritten() async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(start, at: "to/file")
        try await copy.interrupt(afterBytes: chunk)
        let recorded = copy.record {
            if $0.operation == .openWrite { throw VFSError.unsupported(operation: "resume") }
        }
        #expect(try await copy.conflict().askedKind == .fileExists)
        #expect(recorded.calls(.openWrite).count == 1)
        #expect(copy.setup.item.step == .continuing)
    }

    /// The answer to replace is kept beside the open question about the partial data.
    @Test func anOldFileIsNotTakenForTheCopyWhileAQuestionIsOpen() async throws {
        let sameSize = bytes(content.count, seed: 9)
        var copy = try await Case(
            .temporaryFile, capabilities { ($0.setModified, $0.setModifiedOnWrite) = (false, false) })
        copy.setup.resumesAutomatically = false
        copy.setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        try await copy.destination.put(sameSize, at: "to/file")
        try await copy.interrupt()
        copy.setup.details.conflict = JobItem.ItemConflict(
            kind: .partialExists, decision: nil, canResume: true, earlier: .init(kind: .fileExists, decision: .replace))
        try await copy.destination.remove(path(partName))
        copy.setup.lastError = .connectionLost
        try await copy.run()
        #expect(try await copy.destination.content("to/file") == content)
    }

    /// Also after a full disk the item knows that it has written to the file, and which version.
    @Test func anItemThatContinuedAFileNoticesAnotherVersionAfterAFullDisk() async throws {
        var copy = try await Case()
        copy.setup.policy = .resume
        try await copy.destination.put(start, at: "to/file")
        copy.setup.destination = FaultyFileSystem(
            copy.destination, faults: [.failWrite(afterBytes: UInt64(chunk), with: .insufficientSpace)])
        let first = copy
        await #expect(throws: VFSError.insufficientSpace) { try await first.run() }
        #expect(copy.setup.item.step == .continuing)
        copy.setup = copy.setup.again()
        copy.setup.destination = copy.destination
        let same = copy
        // Within the tolerance for a date that only the lister has seen.
        let soon = Timestamp(seconds: longAgo.seconds + 1, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
        try await copy.source.put(changed, at: "from/file", soon)
        #expect(try await copy.conflict().askedKind == .fileExists)
        try await copy.source.put(content, at: "from/file", longAgo)
        try await same.run()
        try await copy.checkResult()
    }

    @Test func anItemForgetsBothAnswersWhenAnotherWritesThere() throws {
        var item = runningItem()
        var details = ItemDetails(item)
        details.conflict = .init(
            kind: .partialExists, decision: nil, canResume: true, earlier: .init(kind: .fileExists, decision: .replace))
        item.apply(details)
        #expect(item.dependsOnDestination)
        var other = JobItem.ItemConflict(kind: .partialExists, decision: .skip)
        #expect(other.decisions == [.skip])
        other.earlier = .init(kind: .fileExists, decision: .replace)
        #expect(other.decisions == [.skip, .replace])
        item.forgetPartialData()
        #expect(item.item.conflict == nil)
        // Nor does it know any more that it has written to the file.
        details.conflict = nil
        details.step = .continuing
        item.apply(details)
        #expect(item.dependsOnDestination)
        item.forgetPartialData()
        #expect(item.step == .none)
    }

    /// Another name has another temporary file.
    @Test func resumeDoesNotCountForAnotherName() async throws {
        let copy = try await Case()
        try await copy.destination.put(old, at: "to/file")
        try await copy.destination.put(start, at: partName)
        try await copy.destination.put(old, at: "to/.file 2.cfmpart")
        try await withDataPath(copy.source, copy.destination) { test in
            let job = try await test.queue.submit(spec(), items: [file("file", to: copy.destination.id)])
            try await test.answer(try await test.conflicts(1)[0], .resume)
            try await test.answer(try await test.conflicts(2)[1], .keepBoth)
            let question = try await test.conflicts(3)[2]
            #expect(question.kind == .partialExists)
            #expect(question.destination?.name.display == ".file 2.cfmpart")
            try await test.answer(question, .startOver)
            #expect(try await test.end(of: job).state == .completed)
        }
        #expect(try await copy.destination.content("to/file 2") == content)
        #expect(try await copy.destination.content(partName) == start)
    }

    // MARK: The queue

    /// An item that has written a part of the file waits for a decision, and later gives up. Neither lets the other
    /// one go on at its end.
    @Test func aFileThatAWaitingItemHasContinuedIsNotContinuedByAnother() async throws {
        let whole = bytes(3 * ItemCopy.chunkSize, seed: 5)
        let source = try await fromAndTo(partSize: chunk)
        try await source.put(whole, at: "from/a", longAgo)
        try await source.put(bytes(4 * ItemCopy.chunkSize, seed: 6), at: "from/b", longAgo)
        let memory = try await fromAndTo(far, partSize: chunk)
        try await memory.put(start, at: "to/x")
        let lost = FaultyFileSystem.Fault.failWrite(afterBytes: UInt64(ItemCopy.chunkSize + 1), with: .connectionLost)
        let sessions = FakeSessions([source, FaultyFileSystem(memory, faults: [lost])])
        var spec = try spec()
        spec.conflictPolicy = .resume
        try await withQueue(runningItems: 1, sessions: sessions, itemPerformer: DataPath()) {
            [spec] test in
            let items = [try file("a", to: far, as: "x"), try file("b", to: far, as: "x")]
            let job = try await test.queue.submit(spec, items: items)
            try await test.items(of: job) { $0[0].item.state == .retryWait }
            try await source.put(changed + whole, at: "from/a", later)
            let written = try await memory.content("to/x")
            await test.passBackOff()
            let question = try await test.conflicts(1)[0]
            #expect(question.itemID == 1)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(try await test.queue.items(of: job)[1].item.state == .pending)
            try await test.answer(question, .skip)
            #expect(try await test.conflicts(2)[1].itemID == 2)
            #expect(try await memory.content("to/x") == written)
        }
    }

    /// The job stays in memory when the disk is full, and frees the name.
    @Test func aFileThatAnotherJobHasWrittenSinceIsNotContinued() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.put(bytes(3 * ItemCopy.chunkSize, seed: 5), at: "from/a", longAgo)
        try await source.put(old, at: "from/b", longAgo)
        let memory = try await fromAndTo(far, partSize: chunk)
        try await memory.put(start, at: "to/x")
        let full = FaultyFileSystem.Fault.failWrite(
            afterBytes: UInt64(ItemCopy.chunkSize + 1), with: .insufficientSpace)
        let sessions = FakeSessions([source, FaultyFileSystem(memory, faults: [full])])
        var (first, second) = (try spec(), try spec())
        first.conflictPolicy = .resume
        second.conflictPolicy = .overwrite
        try await withQueue(sessions: sessions, itemPerformer: DataPath()) { [first, second] test in
            let job = try await test.queue.submit(first, items: [file("a", to: far, as: "x")])
            try await test.items(of: job) { $0[0].item.state == .failed }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            let other = try await test.queue.submit(second, items: [file("b", to: far, as: "x")])
            #expect(try await test.end(of: other).state == .completed)
            try await test.queue.resume(job)
            #expect(try await test.conflicts(1)[0].kind == .fileExists)
            #expect(try await memory.content("to/x") == old)
        }
    }

    /// Two sources of one name. The second must not go on at the end of the first.
    @Test(arguments: [false, true])
    func aFileOfAnotherItemIsNotContinued(isLoaded: Bool) async throws {
        let source = try await fromAndTo(partSize: chunk)
        let memory = try await fromAndTo(far, partSize: chunk)
        try await source.put(start, at: "from/a", longAgo)
        try await source.put(changed, at: "from/b", longAgo)
        let destination = RecordingFileSystem(memory)
        let sessions = FakeSessions([source, destination])
        var spec = try spec()
        spec.conflictPolicy = .resume
        try await withQueues(
            restarts: isLoaded, endsAtRest: false, runningItems: 1, sessions: sessions, itemPerformer: DataPath()
        ) { [spec] test in
            let items = [try file("a", to: far, as: "x"), try file("b", to: far, as: "x")]
            let job = try await test.queue.submit(spec, items: items)
            if isLoaded {
                try await test.items(of: job) { $0.contains { $0.item.state == .done } }
                try await test.queue.pause(job)
                #expect(await test.queue.wait { $0.runs.isEmpty })
            }
            return job
        } second: { test, job in
            if isLoaded { try await test.queue.resume(job) }
            let items = try await test.items(of: job) { $0.contains { $0.item.state == .needsDecision } }
            #expect(items.map(\.item.state) == [.done, .needsDecision])
            #expect(items[1].item.conflict?.kind == .fileExists)
            #expect(try await memory.content("to/x") == start)
            try await test.answer(try #require(test.conflicts.value.last), .replace)
            #expect(try await test.end(of: job).state == .completed)
        }
        #expect(try await memory.content("to/x") == changed)
    }

    /// Start over for all is about partial data. A file with the name that a replaced file gets for a moment is
    /// somebody else's too, and each one is asked about by itself.
    @Test func startOverForAllIsNotForOldFiles() async throws {
        let source = try await fromAndTo(partSize: chunk)
        let destination = try await fromAndTo(far, capabilities { $0.atomicRename = false }, partSize: chunk)
        let names = ["a", "b", "c", "e"]
        for name in names {
            try await source.put(content, at: "from/" + name, longAgo)
            try await destination.put(old, at: "to/" + name)
        }
        for name in ["a", "b"] { try await destination.put(start, at: "to/.\(name).cfmpart") }
        for name in ["c", "e"] { try await destination.put(old, at: "to/.\(name).cfmold") }
        try await withDataPath(source, destination) { test in
            let sources = try names.map {
                SourceRef(location: Location(fileSystem: .local, path: try path("from/" + $0)))
            }
            let folder = Location(fileSystem: far, path: try path("to"))
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(sources: sources, destinationDirectory: folder), conflictPolicy: .overwrite))
            let questions = try await test.conflicts(4).sorted { $0.itemID < $1.itemID }
            #expect(questions.map(\.kind) == names.map { _ in .partialExists })
            #expect(questions.map(\.isAboutOldFile) == [false, false, true, true])
            #expect(questions.map(\.destinationLocation?.path) == (try names.map { try path("to/" + $0) }))

            // An answer about an old file is its own, also with apply to all.
            try await test.answer(questions[3], .skip, applyToAll: true)
            #expect(try await test.queue.rememberedChoices(of: job) == [:])
            try await test.items(of: job) { $0[3].item.state == .skipped }
            #expect(try await test.queue.names(.needsDecision, of: job) == ["a", "b", "c"])

            // It appears only after the first question of the item.
            try await destination.put(old, at: "to/.b.cfmold")
            try await test.answer(questions[0], .startOver, applyToAll: true)
            let again = try await test.conflicts(5)[4]
            #expect(again.itemID == questions[1].itemID)
            #expect(again.isAboutOldFile)
            let items = try await test.items(of: job) { $0[0].item.state == .done }
            #expect(items.map(\.item.state) == [.done, .needsDecision, .needsDecision, .skipped])
            #expect(try await destination.content("to/.b.cfmold") == old)
            #expect(try await destination.content("to/.c.cfmold") == old)
            #expect(try await test.queue.rememberedChoices(of: job) == [.partialExists: .startOver])
            try await test.queue.cancel(job)
        }
    }

    /// The first copy can go on, and the source of the second has changed.
    @Test(arguments: [false, true])
    func anAnswerForAllLeavesThoseThatCannotGoOn(isAutomatic: Bool) async throws {
        let source = try await fromAndTo(partSize: chunk)
        let memory = try await fromAndTo(far, partSize: chunk)
        for name in ["a", "b"] { try await source.put(content, at: "from/" + name, longAgo) }
        // Less than half is missing after the first run, so the second one does not get to the fault.
        let destination = FaultyFileSystem(
            memory, faults: [.failWrite(afterBytes: UInt64(3 * chunk), with: .connectionLost)])
        try await withDataPath(source, destination) { test in
            if !isAutomatic { await turnOff(test) }
            let folder = Location(fileSystem: far, path: try path("to"))
            let sources = try ["a", "b"].map {
                SourceRef(location: Location(fileSystem: .local, path: try path("from/" + $0)))
            }
            let job = try await test.queue.submit(
                JobSpec(operation: .copy(sources: sources, destinationDirectory: folder)))
            try await test.items(of: job) { items in items.count { $0.item.state == .retryWait } == 2 }
            try await source.put(changed, at: "from/b", later)
            await test.passBackOff()

            let questions = try await test.conflicts(isAutomatic ? 1 : 2).sorted { $0.itemID < $1.itemID }
            #expect(questions.map(\.kind) == questions.map { _ in .partialExists })
            #expect(questions.map(\.canResume) == (isAutomatic ? [false] : [true, false]))
            let last = try #require(questions.last)
            if !isAutomatic {
                #expect(try await memory.content("to/.a.cfmpart") == content.prefix(3 * chunk))
                try await test.answer(questions[0], .resume, applyToAll: true)
            }
            let items = try await test.items(of: job) { items in items.contains { $0.item.state == .done } }
            #expect(items.map(\.item.state) == [.done, .needsDecision])
            // For the sheet after a restart of the app.
            #expect(items[1].item.conflict == .init(kind: .partialExists, decision: nil, canResume: false))
            #expect(try await memory.content("to/a") == content)
            #expect(try await memory.content("to/.b.cfmpart") == content.prefix(3 * chunk))
            await #expect(throws: VFSError.unsupported(operation: "resolveConflict")) {
                try await test.answer(last, .resume)
            }

            try await test.answer(last, .skip)
            let end = try await test.ended(job)
            #expect(end.job.state == .completed)
            #expect(end.items.map(\.item.state) == [.done, .skipped])
            #expect(try await memory.names(in: "to") == ["a"])
            #expect(test.conflicts.value.count == questions.count)
        }
    }

    enum Stop: CaseIterable, Sendable {
        /// By the queue itself.
        case pause, slot
        /// The first session after the pause cannot be opened.
        case pauseAndNoSession
        case lostConnection, restart
        /// A pause that comes before the item has asked about what a lost connection has left.
        case pauseAfterLostConnection

        var asks: Bool { ![.pause, .slot, .pauseAndNoSession].contains(self) }
    }

    /// Without the setting. The file has several of the chunks that the queue copies.
    @Test(arguments: Stop.allCases)
    func onlyAStopByTheQueueItselfNeedsNoQuestion(_ stop: Stop) async throws {
        let whole = bytes(3 * ItemCopy.chunkSize, seed: 5)
        let source = try await fromAndTo(partSize: chunk)
        for name in ["file", "other"] { try await source.put(whole, at: "from/" + name, longAgo) }
        let memory = try await fromAndTo(far, partSize: chunk)
        let (writing, looking) = (Gate(), Gate())
        let isLost = stop == .lostConnection || stop == .pauseAfterLostConnection
        let half = UInt64(whole.count / 2 + 1)
        // A resumed copy has less than that to write.
        let fault: FaultyFileSystem.Fault =
            isLost
            ? .failWrite(afterBytes: half, with: .connectionLost)
            : .hook(.write, atBytes: half) { await writing.pass() }
        var destination = RecordingFileSystem(FaultyFileSystem(memory, faults: [fault]))
        destination.before = { [destination] call in
            guard stop == .pauseAfterLostConnection, call.operation == .capabilities,
                !destination.calls(.openWrite).isEmpty
            else { return }
            await looking.pass()
        }
        let sessions = FakeSessions([source, destination])
        sessions.setStatus(of: far, slots: 1)
        try await withQueues(
            restarts: stop == .restart, endsAtRest: false, sessions: sessions, itemPerformer: DataPath()
        ) { test in
            await turnOff(test)
            let job = try await test.queue.submit(spec(), items: [file("file", to: far)])
            switch stop {
            case .pause, .pauseAndNoSession, .restart:
                await writing.reached()
                try await test.queue.pause(job)
                writing.open()
                try await test.item(of: job, in: .paused)
            case .slot:
                await writing.reached()
                try await test.queue.submit(spec(.interactive), items: [file("other", to: far)])
                #expect(await test.queue.stopping == ["file"])
                writing.open()
            case .lostConnection:
                try await test.item(of: job, in: .retryWait)
                await test.passBackOff()
            case .pauseAfterLostConnection:
                try await test.item(of: job, in: .retryWait)
                await test.passBackOff()
                await looking.reached()
                try await test.queue.pause(job)
                looking.open()
                try await test.item(of: job, in: .paused)
            }
            return job
        } second: { test, job in
            await turnOff(test)
            if stop == .pauseAndNoSession { test.sessions.failOpening(of: far, with: VFSError.connectionLost) }
            if stop != .slot, stop != .lostConnection { try await test.queue.resume(job) }
            if stop == .pauseAndNoSession { await test.passBackOff() }
            if stop.asks {
                let question = try await test.conflicts(1)[0]
                #expect(question.canResume)
                try await test.answer(question, .resume)
            }
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.conflicts.value.count == (stop.asks ? 1 : 0))
        }
        #expect(try await memory.content("to/file") == whole)
        let modes = destination.calls(.openWrite).filter { $0.paths.first?.text == "to/.file.cfmpart" }.map(\.mode)
        #expect(modes.count == 2)
        #expect(modes.last != .create)
    }

    private func turnOff(_ test: TestQueue) async {
        var settings = EngineSettings()
        settings.resumesInterruptedTransfers = false
        await test.queue.update(settings)
    }
}
