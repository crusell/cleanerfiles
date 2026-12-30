import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private typealias Call = RecordingFileSystem.Call

/// Chunks and parts are small, so that a small file has several of both.
private let chunk = 16
/// Of one size, so that only the date tells an old file from a new one.
private let new = bytes(3 * chunk + 5, seed: 1)
private let old = bytes(3 * chunk + 5, seed: 2)
/// What belongs to somebody else.
private let foreign = bytes(11, seed: 3)

private func time(_ seconds: Int64) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
}
/// The date of a file that is put later is that of now.
private let oldTime = time(1_000_000_000)
private let newTime = time(1_500_000_000)

private let policies = [ConflictPolicy.ask, .skip, .overwrite, .overwriteIfNewer, .keepBoth, .resume]

/// How the destination takes a file.
private enum Sink: CaseIterable, Sendable {
    case atomicRename, plainRename, publishing

    static let renaming = [Sink.atomicRename, .plainRename]

    var capabilities: Capabilities {
        TransferEngineTests.capabilities {
            $0.atomicRename = self != .plainRename
            $0.sinkPublishesAtomically = self == .publishing
        }
    }
}

/// How the item gets to its destination.
private enum Way: CaseIterable, Sendable {
    case copy, copyAndRemove, rename
}

extension InMemoryFileSystem {
    fileprivate func put(_ data: Data, at text: String, _ time: Timestamp) async throws {
        try await put(data, at: text)
        try await setAttributes(path(text), AttributeChanges(modified: time))
    }

    fileprivate func folder(_ text: String) async throws { try await createDirectory(path(text)) }

    /// Every path with its content; nil for a folder. Links are not followed.
    fileprivate func everything() async throws -> [String: Data?] {
        try await tree().mapValues { node in
            switch node {
            case .directory, .unreadable: nil
            case .link(let target): Data(target.utf8)
            case .file(let data): data
            }
        }
    }
}

extension Once {
    fileprivate func run(_ body: () async throws -> Void) async throws {
        if first() { try await body() }
    }
}

/// `from/file` with the new content, on its way to `to/file`.
private struct Case: Sendable {
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    var performing: Performing

    init(_ way: Way = .copy, _ sink: Sink = .atomicRename, existing: Data? = nil) async throws {
        let capabilities = sink.capabilities
        source = try await fromAndTo(.local, way == .rename ? capabilities : .inMemoryDefault, partSize: chunk)
        destination = way == .rename ? source : try await fromAndTo(far, capabilities, partSize: chunk)
        try await source.put(new, at: "from/file", newTime)
        if let existing { try await destination.put(existing, at: "to/file", oldTime) }
        performing = try Performing(
            way == .rename ? .moveByRename : .copy, from: (source, "from/file"), to: (destination, "to/file"),
            size: UInt64(new.count))
        performing.item.removeSourceAfter = way == .copyAndRemove
    }

    /// The calls to the destination, which is the source too for a move by rename, go through what is returned.
    @discardableResult
    mutating func record(
        _ before: @escaping @Sendable (RecordingFileSystem.Call) async throws -> Void = { _ in },
        afterRename: @escaping @Sendable (RecordingFileSystem.Call) async throws -> Void = { _ in }
    ) -> RecordingFileSystem {
        var recorded = RecordingFileSystem(destination)
        recorded.before = before
        recorded.afterRename = afterRename
        performing.destination = recorded
        if performing.item.item.action == .moveByRename { performing.source = recorded }
        return recorded
    }

    func run() async throws -> ItemDetails { try await performing.run(chunkSize: chunk) }

    /// Neither a temporary file nor the parts of an upload.
    func checkNothingIsLeft(_ comment: Comment? = nil) async throws {
        #expect(try await destination.names(in: "to").allSatisfy { !$0.contains(".cfm") }, comment)
        #expect(try await destination.resumableWriteOffset(path("to/file")) == nil, comment)
        #expect(performing.savedItem.tempName == nil, comment)
        #expect(performing.savedItem.step != .replacing, comment)
        #expect(performing.control.bytesDone == 0, comment)
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsPerformer {
    // MARK: Names that are taken late

    /// After the look at the name, and before the call that would take it.
    @Test(arguments: Way.allCases, Sink.allCases)
    private func aLateFinalNameIsJudgedLikeAnyOther(_ way: Way, _ sink: Sink) async throws {
        for policy in [ConflictPolicy.ask, .skip, .keepBoth, .overwrite] {
            let comment = Comment(rawValue: policy.rawValue)
            var copy = try await Case(way, sink)
            copy.performing.policy = policy
            let (once, final) = (Once(), try path("to/file"))
            let taking: RecordingFileSystem.Operation = way != .rename && sink == .publishing ? .finish : .rename
            copy.record { [destination = copy.destination] call in
                guard call.operation == taking, call.paths.last == final else { return }
                try await once.run { try await destination.put(foreign, at: "to/file", oldTime) }
            }
            if policy == .overwrite {
                _ = try await copy.run()
                #expect(try await copy.destination.everything()["to/file"] == new, comment)
                #expect(try await copy.source.content("from/file") == (way == .copy ? new : nil), comment)
                #expect(try await copy.destination.names(in: "to") == ["file"], comment)
                continue
            }
            let outcome = try await raised(comment) { try await copy.run() }
            switch policy {
            case .ask: #expect(outcome.askedKind == .fileExists, comment)
            case .skip: #expect(outcome == .skip(warning: nil), comment)
            default: #expect(outcome == .rename(to: try path("to/file 2")), comment)
            }
            #expect(try await copy.destination.content("to/file") == foreign, comment)
            #expect(try await copy.source.content("from/file") == new, comment)
            try await copy.checkNothingIsLeft(comment)
        }
    }

    /// The answer was about a file that has gone since.
    @Test(arguments: Way.allCases, Sink.allCases)
    private func aDecisionIsNotForAFileThatAppearsLater(_ way: Way, _ sink: Sink) async throws {
        for decision in [ConflictDecision.replace, .replaceIfNewer] {
            let comment = Comment(rawValue: decision.rawValue)
            var copy = try await Case(way, sink)
            copy.performing = copy.performing.decided(.fileExists, decision)
            let (once, final) = (Once(), try path("to/file"))
            let isPublished = way != .rename && sink == .publishing
            copy.record { [destination = copy.destination] call in
                guard call.operation == (isPublished ? .finish : .rename), call.paths.last == final else { return }
                // A rename finds the old file first, which goes before the look at it.
                if way == .rename, try await destination.content("to/file") == nil, call.overwrite == false {
                    try await once.run { throw VFSError.alreadyExists(final) }
                }
                try await destination.put(foreign, at: "to/file", oldTime)
            }
            let outcome = try await raised(comment) { try await copy.run() }
            #expect(outcome.askedKind == .fileExists, comment)
            #expect(copy.performing.savedItem.item.conflict == nil, comment)
            #expect(try await copy.destination.content("to/file") == foreign, comment)
            #expect(try await copy.source.content("from/file") == new, comment)
            try await copy.checkNothingIsLeft(comment)
        }
    }

    @Test(arguments: Sink.renaming)
    private func aDecisionIsNotForAFileThatAppearsAfterTheOldOneHasGone(_ sink: Sink) async throws {
        var copy = try await Case(.copyAndRemove, sink, existing: old)
        copy.performing = copy.performing.decided(.fileExists, .replaceIfNewer)
        let final = try path("to/file")
        copy.record { [destination = copy.destination] call in
            if call.operation == .openWrite { try await destination.remove(final) }
            if call.operation == .rename, call.paths.last == final {
                try await destination.put(foreign, at: "to/file", oldTime)
            }
        }
        #expect(try await raised { try await copy.run() }.askedKind == .fileExists)
        #expect(try await copy.destination.content("to/file") == foreign)
        #expect(try await copy.source.content("from/file") == new)
        try await copy.checkNothingIsLeft()
    }

    /// The same for a folder that has gone between the refusal and the look at it.
    @Test(arguments: [false, true])
    func aDecisionIsNotForAFolderThatAppearsLater(isRename: Bool) async throws {
        let memory = try await fromAndTo()
        try await memory.folder("from/x")
        var recorded = RecordingFileSystem(memory)
        let (once, target) = (Once(), try path("to/x"))
        recorded.before = { call in
            guard [.createDirectory, .rename].contains(call.operation), call.paths.last == target else { return }
            try await once.run { throw VFSError.alreadyExists(target) }
            try await memory.folder("to/x")
            try await memory.put(foreign, at: "to/x/file")
        }
        let performing = try Performing(
            isRename ? .moveByRename : .copy, .directory, from: (recorded, "from/x"), to: (recorded, "to/x")
        ).decided(.directoryExists, .replaceFolder)
        #expect(try await raised { try await performing.run() }.askedKind == .directoryExists)
        #expect(try await memory.content("to/x/file") == foreign)
        #expect(performing.savedItem.item.conflict == nil)
    }

    /// A second time the item fails, and still nothing is replaced.
    @Test(arguments: Way.allCases)
    private func aNameThatIsRefusedThoughItLooksFreeFails(_ way: Way) async throws {
        var copy = try await Case(way)
        let final = try path("to/file")
        let recorded = copy.record { call in
            if call.operation == .rename, call.paths.last == final { throw VFSError.alreadyExists(final) }
        }
        await #expect(throws: VFSError.alreadyExists(final)) { _ = try await copy.run() }
        #expect(recorded.calls(.rename).count == 2)
        #expect(try await copy.source.content("from/file") == new)
        #expect(try await copy.destination.content("to/file") == nil)
    }

    @Test(arguments: Sink.renaming, [false, true])
    private func aLateTemporaryNameBelongsToSomebodyElse(_ sink: Sink, replaces: Bool) async throws {
        for policy in policies where !replaces || [.overwrite, .overwriteIfNewer].contains(policy) {
            let comment = Comment(rawValue: policy.rawValue)
            var copy = try await Case(.copyAndRemove, sink, existing: replaces ? old : nil)
            copy.performing.policy = policy
            let recorded = copy.record { [destination = copy.destination] call in
                if call.operation == .openWrite { try await destination.put(foreign, at: "to/.file.cfmpart") }
            }
            let outcome = try await raised(comment) { try await copy.run() }
            #expect(outcome.askedKind == .partialExists, comment)
            #expect(outcome.askedName == ".file.cfmpart", comment)
            #expect(copy.performing.savedItem.tempName == nil, comment)
            #expect(recorded.calls(.remove) == [], comment)
            #expect(try await copy.destination.content("to/.file.cfmpart") == foreign, comment)
            #expect(try await copy.destination.content("to/file") == (replaces ? old : nil), comment)
            #expect(try await copy.source.content("from/file") == new, comment)
        }
    }

    @Test func aLatePartialFileIsRemovedByARememberedChoice() async throws {
        var copy = try await Case()
        copy.performing.remembered = [.partialExists: .startOver]
        let once = Once()
        copy.record { [destination = copy.destination] call in
            guard call.operation == .openWrite else { return }
            try await once.run { try await destination.put(foreign, at: "to/.file.cfmpart") }
        }
        _ = try await copy.run()
        #expect(try await copy.destination.content("to/file") == new)
        #expect(try await copy.destination.names(in: "to") == ["file"])
    }

    @Test func aLateOldFileOfSomebodyElseIsAskedAbout() async throws {
        for way in [Way.copy, .rename] {
            var copy = try await Case(way, .plainRename, existing: old)
            copy.performing.policy = .overwrite
            let (once, final) = (Once(), try path("to/file"))
            // Of a copy when it is written, and of a move by the rename that puts the old file aside.
            copy.record { [destination = copy.destination] call in
                guard call.operation == .openWrite || call.operation == .rename && call.paths[0] == final else {
                    return
                }
                try await once.run { try await destination.put(foreign, at: "to/.file.cfmold") }
            }
            let outcome = try await raised { try await copy.run() }
            #expect(outcome.askedKind == .partialExists)
            #expect(outcome.askedName == ".file.cfmold")
            #expect(try await copy.destination.content("to/.file.cfmold") == foreign)
            #expect(try await copy.destination.content("to/file") == old)
            #expect(try await copy.source.content("from/file") == new)
            #expect(try await copy.destination.names(in: "to") == [".file.cfmold", "file"])
        }
    }

    @Test(arguments: Sink.allCases, [false, true])
    private func aNewerFileThatAppearsDuringTheCopyStays(_ sink: Sink, isDecision: Bool) async throws {
        var copy = try await Case(.copyAndRemove, sink, existing: old)
        if isDecision {
            copy.performing = copy.performing.decided(.fileExists, .replaceIfNewer)
        } else {
            copy.performing.policy = .overwriteIfNewer
        }
        // Its date is that of now.
        copy.record { [destination = copy.destination] call in
            if call.operation == .openWrite, call.mode != .truncate || sink == .publishing {
                try await destination.put(foreign, at: "to/file")
            }
        }
        #expect(try await raised { try await copy.run() } == .skip(warning: nil))
        #expect(try await copy.destination.content("to/file") == foreign)
        #expect(try await copy.source.content("from/file") == new)
        try await copy.checkNothingIsLeft()
    }

    @Test(arguments: Sink.allCases)
    private func aFileThatIsStillOlderIsReplaced(_ sink: Sink) async throws {
        for vanishes in [false, true] {
            var copy = try await Case(.copyAndRemove, sink, existing: old)
            copy.performing.policy = .overwriteIfNewer
            copy.record { [destination = copy.destination] call in
                if vanishes, call.operation == .openWrite { try await destination.remove(path("to/file")) }
            }
            _ = try await copy.run()
            #expect(try await copy.destination.content("to/file") == new)
            #expect(try await copy.destination.names(in: "to") == ["file"])
            #expect(try await copy.source.content("from/file") == nil)
        }
    }

    // MARK: Partial files

    /// Under every policy that needs the name: an item that is skipped or gets another name does not.
    @Test(arguments: policies, [".file.cfmpart", ".file.cfmold"])
    func aForeignPartialFileIsAskedAboutWhereItIsInTheWay(_ policy: ConflictPolicy, name: String) async throws {
        for way in Way.allCases where way != .rename || name == ".file.cfmold" {
            var copy = try await Case(way, .plainRename, existing: old)
            copy.performing.policy = policy
            try await copy.destination.put(foreign, at: "to/" + name)
            let outcome = try await raised { try await copy.run() }
            switch policy {
            case .skip: #expect(outcome == .skip(warning: nil))
            case .keepBoth: #expect(outcome == .rename(to: try path("to/file 2")))
            default:
                #expect(outcome.askedKind == .partialExists)
                #expect(outcome.askedName == name)
            }
            #expect(try await copy.destination.content("to/" + name) == foreign)
            #expect(try await copy.destination.content("to/file") == old)
        }
    }

    @Test(arguments: [false, true], ["cfmpart", "cfmold"])
    func eachQuestionIsAskedOnce(hasTrash: Bool, suffix: String) async throws {
        for way in Way.allCases where way != .rename || suffix == "cfmold" {
            var copy = try await Case(way, .plainRename, existing: old)
            let view = copy.destination.view(
                capabilities: capabilities {
                    $0.atomicRename = false
                    $0.trash = hasTrash
                })
            copy.performing.destination = view
            if way == .rename { copy.performing.source = view }
            try await copy.destination.put(foreign, at: "to/.file.\(suffix)")
            let first = try await raised { try await copy.run() }
            #expect(first.askedKind == .partialExists)
            #expect(first.isAboutOldFile == (suffix == "cfmold"))

            var next = copy.performing.decided(
                .partialExists, .startOver, isAboutOldFile: first.isAboutOldFile)
            let second = try await raised { try await next.run() }
            #expect(second.askedKind == .fileExists)
            #expect(next.savedItem.item.conflict == nil)
            #expect(try await copy.destination.content("to/.file.\(suffix)") == nil)
            #expect(try await copy.destination.content(".Trash/.file.\(suffix)") == (hasTrash ? foreign : nil))
            #expect(try await copy.destination.content("to/file") == old)

            next = next.decided(.fileExists, .replace)
            try await next.run()
            #expect(try await copy.destination.content("to/file") == new)
            #expect(try await copy.destination.names(in: "to") == ["file"])
        }
    }

    @Test func aPartialFileCanBeSkipped() async throws {
        let copy = try await Case()
        try await copy.destination.put(foreign, at: "to/.file.cfmpart")
        let skipped = copy.performing.decided(.partialExists, .skip)
        #expect(try await raised { try await skipped.run() } == .skip(warning: nil))
        #expect(try await copy.destination.names(in: "to") == [".file.cfmpart"])
    }

    // MARK: Judging

    @Test func aDecisionCountsOnlyForItsKind() async throws {
        let copy = try await Case(existing: old)
        let other = copy.performing.decided(.typeMismatch, .replace)
        #expect(try await raised { try await other.run() }.askedKind == .fileExists)
        #expect(try await copy.destination.content("to/file") == old)
        try await copy.performing.decided(.fileExists, .replace).run()
        #expect(try await copy.destination.content("to/file") == new)
    }

    @Test(arguments: Way.allCases)
    private func aCollisionWithASiblingIsNeverOverwritten(_ way: Way) async throws {
        for caseSensitive in [false, true] {
            var copy = try await Case(way, existing: old)
            let view = copy.destination.view(capabilities: capabilities { $0.caseSensitive = caseSensitive })
            copy.performing.destination = view
            if way == .rename { copy.performing.source = view }
            copy.performing.policy = .overwrite
            let asked = Recorder<Bool>()
            copy.performing.collides = { ignoringCase in
                asked.append(ignoringCase)
                return true
            }
            #expect(try await raised { try await copy.run() }.askedKind == .caseCollision)
            #expect(asked.values == [!caseSensitive])
            #expect(try await copy.destination.content("to/file") == old)
        }
    }

    @Test(arguments: Way.allCases)
    private func aFreeNameAsksNothingOfItsSiblings(_ way: Way) async throws {
        var copy = try await Case(way)
        let asked = Recorder<Bool>()
        copy.performing.collides = { ignoringCase in
            asked.append(ignoringCase)
            return true
        }
        _ = try await copy.run()
        #expect(asked.values == [])
    }

    @Test(arguments: Way.allCases)
    private func anUnclearDateIsSkippedWithAWarning(_ way: Way) async throws {
        var copy = try await Case(way, existing: old)
        copy.performing.policy = .overwriteIfNewer
        var recorded = copy.record()
        recorded.stated = { _, entry in
            Entry(name: entry.name, kind: entry.kind, size: entry.size, isHidden: false, backendSpecific: [:])
        }
        copy.performing.destination = recorded
        if way == .rename { copy.performing.source = recorded }
        #expect(try await raised { try await copy.run() } == .skip(warning: "dateUnclear"))
        #expect(try await copy.destination.content("to/file") == old)
    }

    // MARK: Replacing by rename

    /// What goes wrong in the first run of a move that replaces a file.
    private struct Interruption: Sendable, CustomTestStringConvertible {
        /// The rename that fails: the one that finds the name taken, the one that puts the old file aside, or the one
        /// that moves the source.
        var rename: Int
        var error: VFSError
        /// The server did it all the same.
        var isDone = false

        static let refusal = VFSError.other(domain: "ConflictPerformerTests", code: 1, message: "")
        static let all: [Interruption] =
            (1...3).flatMap {
                [Interruption(rename: $0, error: refusal), Interruption(rename: $0, error: .connectionLost)]
            }
            // The first one is refused, so it cannot have been done.
            + (2...3).map { Interruption(rename: $0, error: .connectionLost, isDone: true) }

        var testDescription: String { "rename \(rename)\(isDone ? ", done": ""): \(error)" }
    }

    /// Runs a move until it is interrupted.
    private func interrupted(_ interruption: Interruption) async throws -> Case {
        var copy = try await Case(.rename, .plainRename, existing: old)
        copy.performing.policy = .overwrite
        let counts = Counting(interruption.rename)
        let recorded = copy.record(
            { call in
                guard call.operation == .rename, counts.isDue(), !interruption.isDone else { return }
                throw interruption.error
            },
            afterRename: { _ in if interruption.isDone, counts.wasDue { throw interruption.error } })
        await #expect(throws: interruption.error) { _ = try await copy.run() }
        try checkNoTemporaryName(recorded)
        return copy
    }

    private final class Counting: Sendable {
        private let state = Mutex((count: 0, wasDue: false))
        private let number: Int

        init(_ number: Int) { self.number = number }

        func isDue() -> Bool {
            state.withLock {
                $0.count += 1
                $0.wasDue = $0.count == number
                return $0.wasDue
            }
        }

        var wasDue: Bool { state.withLock { $0.wasDue } }
    }

    /// `ItemCopy` would take a missing one for a published copy, and remove the source.
    private func checkNoTemporaryName(_ recorded: RecordingFileSystem) throws {
        let part = try path("to/.file.cfmpart")
        #expect(!recorded.calls.contains { $0.paths.contains(part) })
    }

    private func checkIsMoved(_ copy: Case) async throws {
        #expect(try await copy.destination.everything() == ["from": nil, "to": nil, "to/file": new])
    }

    @Test(arguments: Interruption.all)
    private func anInterruptedExchangeLosesNothing(_ interruption: Interruption) async throws {
        for isDiscarded in [false, true] {
            var copy = try await interrupted(interruption)
            let contents = try await copy.destination.everything().values.compactMap(\.self)
            #expect(Set(contents) == [old, new])

            copy.performing = copy.performing.again()
            let recorded = copy.record()
            if isDiscarded {
                try await copy.performing.discard()
                if interruption.rename == 3, interruption.isDone {
                    try await checkIsMoved(copy)
                } else {
                    #expect(
                        try await copy.destination.everything()
                            == ["from": nil, "from/file": new, "to": nil, "to/file": old])
                }
            } else {
                let details = try await copy.run()
                #expect(details.step == TransferItem.Step.none)
                #expect(details.warnings == [])
                #expect(copy.performing.control.bytesDone == UInt64(new.count))
                try await checkIsMoved(copy)
            }
            try checkNoTemporaryName(recorded)
        }
    }

    /// The first save is that of the source as it is, the second that of the step, both before anything is renamed. The
    /// third forgets the step after an undone rename.
    @Test(arguments: [1, 2, 3])
    func aSaveThatFailsLosesNothing(number: Int) async throws {
        var copy = try await Case(.rename, .plainRename, existing: old)
        copy.performing.policy = .overwrite
        let from = try path("from/file")
        let counts = Counting(number)
        copy.performing.beforeSave = { _ in if counts.isDue() { throw CancellationError() } }
        let once = Counting(2)
        copy.record { call in
            guard number == 3, call.operation == .rename, call.paths[0] == from, once.isDue() else { return }
            throw Interruption.refusal
        }
        await #expect(throws: (any Error).self) { _ = try await copy.run() }
        #expect(copy.performing.savedItem.step == (number < 3 ? .none : .replacing))
        #expect(
            try await copy.destination.everything() == ["from": nil, "from/file": new, "to": nil, "to/file": old])

        // The next run cannot forget the step either.
        if number == 3 {
            copy.performing = copy.performing.again()
            copy.performing.beforeSave = { _ in throw CancellationError() }
            await #expect(throws: CancellationError.self) { _ = try await copy.run() }
            #expect(Set(try await copy.destination.everything().values.compactMap(\.self)) == [old, new])
        }
        // As `again`, but what was saved last can be from the run before.
        let last = copy.performing.item
        copy.performing = copy.performing.again()
        if copy.performing.item.step == .none { copy.performing.item = last }
        _ = try await copy.run()
        try await checkIsMoved(copy)
    }

    @Test func aMoveThatReplacesIsAnExchangeWithoutAnOverwritingRename() async throws {
        var copy = try await Case(.rename, .plainRename, existing: old)
        copy.performing.policy = .overwrite
        let recorded = copy.record()
        let details = try await copy.run()
        #expect(recorded.calls(.rename).allSatisfy { $0.overwrite == false })
        #expect(copy.performing.saved.values.map(\.step) == [.none, .replacing])
        #expect(copy.performing.saved.values.allSatisfy { $0.tempName == nil })
        #expect(details.wasServerSide)
        try checkNoTemporaryName(recorded)
        try await checkIsMoved(copy)
    }

    @Test func aMoveThatReplacesAtomicallyIsOneMoreRename() async throws {
        var copy = try await Case(.rename, .atomicRename, existing: old)
        copy.performing.policy = .overwrite
        let recorded = copy.record()
        _ = try await copy.run()
        #expect(recorded.calls(.rename).map(\.overwrite) == [false, true])
        // Only what the source was, for a repeat.
        var expected = ItemDetails(copy.performing.item)
        expected.sourceSnapshot = copy.performing.savedItem.sourceSnapshot
        #expect(copy.performing.saved.values == [expected])
        try await checkIsMoved(copy)
    }

    @Test func aCancelDoesNotReachTheExchange() async throws {
        var copy = try await Case(.rename, .plainRename, existing: old)
        copy.performing.policy = .overwrite
        let final = try path("to/file")
        let running = Watched<Task<ItemDetails, any Error>?>(nil)
        copy.record { call in
            guard call.operation == .rename, call.paths[0] == final else { return }
            await running.wait { $0 != nil }
            running.value?.cancel()
            try Task.checkCancellation()
        }
        let task = Task { [copy] in try await copy.run() }
        running.update { $0 = task }
        _ = try await task.value
        try await checkIsMoved(copy)
    }

    /// Nothing is removed when somebody else has changed one of the two files meanwhile.
    @Test(arguments: [false, true])
    func anExchangeThatSomebodyDisturbedFails(isFinal: Bool) async throws {
        for isDiscarded in [false, true] {
            // Finished on the server, or not begun.
            let copy = try await interrupted(
                Interruption(rename: isFinal ? 3 : 2, error: .connectionLost, isDone: isFinal))
            #expect(copy.performing.savedItem.step == .replacing)
            if isFinal {
                try await copy.destination.put(bytes(new.count, seed: 9), at: "to/file")
            } else {
                try await copy.destination.remove(path("from/file"))
            }
            let before = try await copy.destination.everything()
            var next = copy.performing.again()
            (next.source, next.destination) = (copy.source, copy.destination)
            let error = await #expect(throws: VFSError.self) {
                if isDiscarded { try await next.discard() } else { try await next.run() }
            }
            #expect(error == .sourceChanged)
            #expect(try await copy.destination.everything() == before)
        }
    }

    /// The old file, one under the final name and the source: none of them can be given up.
    @Test func threeFilesAfterAnExchangeAllStay() async throws {
        let copy = try await interrupted(Interruption(rename: 3, error: .connectionLost, isDone: true))
        try await copy.destination.put(foreign, at: "from/file")
        let before = try await copy.destination.everything()
        var next = copy.performing.again()
        (next.source, next.destination) = (copy.source, copy.destination)
        await #expect(throws: VFSError.alreadyExists(try path("to/file"))) { try await next.run() }
        await #expect(throws: VFSError.alreadyExists(try path("to/file"))) { try await next.discard() }
        #expect(try await copy.destination.everything() == before)
    }

    /// Some file systems say that a name is taken before they say that they cannot rename to it.
    @Test(arguments: Sink.renaming)
    private func aMoveThatTurnsOutToBeImpossibleIsCopied(_ sink: Sink) async throws {
        var copy = try await Case(.rename, sink, existing: old)
        copy.performing.policy = .overwrite
        let from = try path("from/file")
        let counts = Counting(1)
        copy.record { call in
            guard call.operation == .rename, call.paths[0] == from, !counts.isDue() else { return }
            throw VFSError.unsupported(operation: "rename")
        }
        let details = try await copy.run()
        #expect(details.step == .copied)
        try await checkIsMoved(copy)
    }

    /// The same with a folder in the way, which must not go before the copy is complete.
    @Test(arguments: Sink.renaming, [false, true])
    private func aFolderStaysWhenItsReplacementCannotBeMoved(_ sink: Sink, fails: Bool) async throws {
        var copy = try await Case(.rename, sink)
        try await copy.destination.folder("to/file")
        try await copy.destination.put(old, at: "to/file/inner")
        copy.performing = copy.performing.decided(.typeMismatch, .replace)
        let from = try path("from")
        let before = try await copy.destination.everything()
        copy.record { [destination = copy.destination] call in
            if fails, call.operation == .copyWithinFileSystem { throw Interruption.refusal }
            guard call.operation == .rename, call.paths[0].parent == from else { return }
            if try await destination.entryIfPresent(at: call.paths[1]) != nil { return }
            throw VFSError.unsupported(operation: "rename")
        }
        if fails {
            await #expect(throws: Interruption.refusal) { _ = try await copy.run() }
            #expect(try await copy.destination.everything() == before)
        } else {
            _ = try await copy.run()
            #expect(
                try await copy.destination.everything().filter { !$0.key.hasPrefix(".Trash") }
                    == ["from": nil, "to": nil, "to/file": new])
        }
    }

    // MARK: One file on both sides

    /// The ways to one file under two paths.
    enum OneFile: CaseIterable, Sendable {
        case connections, mountPoints, firmlink, hardLinks
    }

    @Test(arguments: OneFile.allCases, [false, true])
    func oneFileIsNeverMovedOntoItself(_ route: OneFile, renamesAtomically: Bool) async throws {
        try await checkOneFile(route, renamesAtomically: renamesAtomically, moves: true)
    }

    /// Another number would only rename it.
    @Test(arguments: [OneFile.connections, .mountPoints, .firmlink], [false, true])
    func oneFileIsNotMovedBesideItself(_ route: OneFile, isDecision: Bool) async throws {
        try await checkOneFile(route, renamesAtomically: true, moves: true, keepsBoth: true, isDecision: isDecision)
    }

    /// Of the same size and date, but in another folder.
    @Test(arguments: [Way.rename, .copyAndRemove])
    private func anotherFileOfTheSameSizeAndDateIsKept(_ way: Way) async throws {
        var copy = try await Case(way)
        try await copy.destination.put(old, at: "to/file", newTime)
        copy.performing.policy = .keepBoth
        #expect(try await raised { try await copy.run() } == .rename(to: try path("to/file 2")))
        #expect(try await copy.destination.names(in: "to") == ["file"])
    }

    /// The only name that the file has then is that of the old file, so the item must not end as skipped.
    @Test func oneFileThatCannotBePutBackIsNotSkipped() async throws {
        let store = InMemoryFileSystem(capabilities: capabilities { $0.atomicRename = false }, partSize: chunk)
        try await store.folder("share")
        try await store.put(new, at: "share/file")
        let firmlink = RecordingFileSystem(AliasedFileSystem.firmlink(at: try path("data"), in: store))
        var failing = firmlink
        let old = try path("share/.file.cfmold")
        failing.before = { if $0.operation == .rename, $0.paths[0] == old { throw Interruption.refusal } }
        var performing = try Performing(.moveByRename, from: (failing, "data/share/file"), to: (failing, "share/file"))
        performing.policy = .overwrite
        await #expect(throws: Interruption.refusal) { try await performing.run() }
        #expect(try await store.content("share/.file.cfmold") == new)

        performing = performing.again()
        (performing.source, performing.destination) = (firmlink, firmlink)
        #expect(try await raised { try await performing.run() } == .skip(warning: "sameFile"))
        #expect(try await store.everything() == ["share": nil, "share/file": new])
    }

    /// A copy that takes the place of a hard link is a file of its own, and nothing is lost.
    @Test(arguments: [OneFile.connections, .mountPoints, .firmlink], [false, true])
    func oneFileIsNeverReplacedByItsCopy(_ route: OneFile, renamesAtomically: Bool) async throws {
        try await checkOneFile(route, renamesAtomically: renamesAtomically, moves: false)
    }

    private func checkOneFile(
        _ route: OneFile, renamesAtomically: Bool, moves: Bool, keepsBoth: Bool = false, isDecision: Bool = false
    ) async throws {
        let store = InMemoryFileSystem(
            capabilities: capabilities { $0.atomicRename = renamesAtomically }, partSize: chunk)
        try await store.folder("share")
        try await store.put(new, at: "share/file")
        let share = try path("share")
        var performing: Performing
        switch route {
        case .connections:
            performing = try Performing(
                .copy, from: (AliasedFileSystem.connection(to: store), "share/file"),
                to: (AliasedFileSystem.connection(to: store, lockedInto: share), "file"))
            performing.item.removeSourceAfter = moves
        case .mountPoints:
            let mounts = AliasedFileSystem.mounts(of: share, in: store, at: try path("one"), try path("two"))
            performing = try Performing(
                moves ? .moveByRename : .copy, from: (mounts, "one/file"), to: (mounts, "two/file"))
        case .firmlink:
            let firmlink = AliasedFileSystem.firmlink(at: try path("data"), in: store)
            performing = try Performing(
                moves ? .moveByRename : .copy, from: (firmlink, "data/share/file"), to: (firmlink, "share/file"))
        case .hardLinks:
            try await store.put(new, at: "share/link")
            var linked = AliasedFileSystem(store)
            linked.hardLinks = [[try path("share/file"), try path("share/link")]]
            performing = try Performing(.moveByRename, from: (linked, "share/file"), to: (linked, "share/link"))
        }
        performing.policy = isDecision ? .ask : keepsBoth ? .keepBoth : .overwrite
        if isDecision { performing = performing.decided(.fileExists, keepsBoth ? .keepBoth : .replace) }
        let before = try await store.everything()
        let outcome = try await raised { try await performing.run(chunkSize: chunk) }
        #expect(outcome == .skip(warning: "sameFile"))
        #expect(try await store.everything() == before)
        #expect(performing.savedItem.step == .none)
        #expect(performing.savedItem.tempName == nil)
    }

    @Test(arguments: Way.allCases, policies)
    private func theSamePathIsSkippedWithoutACall(_ way: Way, _ policy: ConflictPolicy) async throws {
        let recorded = RecordingFileSystem(try await fromAndTo())
        try await recorded.put(new, at: "to/file.txt")
        let calls = recorded.calls.count
        for kind in [JobItem.Kind.file, .directory] {
            var performing = try Performing(
                way == .rename ? .moveByRename : .copy, kind, from: (recorded, "to/file.txt"),
                to: (recorded, "to/file.txt"))
            performing.policy = policy
            performing.item.removeSourceAfter = way == .copyAndRemove
            let outcome = try await raised { try await performing.run() }
            if way == .copy, policy == .keepBoth {
                #expect(outcome == .rename(to: try path("to/file 2.txt")))
            } else {
                #expect(outcome == .skip(warning: "sameFile"))
                #expect(recorded.calls.count == calls)
            }
        }
    }

    @Test func aRenameOfOneFileThatSucceedsIsDone() async throws {
        let store = try await fromAndTo()
        try await store.put(new, at: "from/file")
        try await store.createSymlink(at: path("again"), target: "from")
        let recorded = RecordingFileSystem(store)
        var performing = try Performing(.moveByRename, from: (recorded, "from/file"), to: (recorded, "again/file"))
        performing.policy = .overwrite
        try await performing.run()
        #expect(recorded.calls.map(\.operation) == [.stat, .rename])
        #expect(try await store.content("from/file") == new)
    }

    @Test(arguments: Sink.renaming, [false, true])
    private func aPartialFileThatLayInTheSourceFolderIsNoProof(_ sink: Sink, moves: Bool) async throws {
        var copy = try await Case(moves ? .copyAndRemove : .copy, sink, existing: old)
        copy.performing.policy = .overwrite
        try await copy.source.put(foreign, at: "from/.file.cfmpart")
        _ = try await copy.run()
        #expect(try await copy.destination.content("to/file") == new)
        #expect(try await copy.source.content("from/.file.cfmpart") == foreign)
        #expect(try await copy.source.content("from/file") == (moves ? nil : new))
    }

    /// One folder, but two files.
    @Test func aCopyReplacesAnotherFileOfItsOwnFolder() async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "to/one")
        try await memory.put(old, at: "to/two")
        var performing = try Performing(.copy, from: (memory, "to/one"), to: (memory, "to/two"))
        performing.policy = .overwrite
        try await performing.run()
        #expect(try await memory.everything() == ["from": nil, "to": nil, "to/one": new, "to/two": new])
    }

    // MARK: What is given up

    /// A replacement of something that holds or is not a file.
    private enum Given: CaseIterable, Sendable {
        case folderForFolder, folderForMovedFolder, folderForFile, folderForMovedFile, fileForFolder

        var isFolderItem: Bool { [.folderForFolder, .folderForMovedFolder, .fileForFolder].contains(self) }
        var isRename: Bool { [.folderForMovedFolder, .folderForMovedFile].contains(self) }
        var kind: ConflictKind {
            [.folderForFolder, .folderForMovedFolder].contains(self) ? .directoryExists : .typeMismatch
        }
        var decision: ConflictDecision { kind == .directoryExists ? .replaceFolder : .replace }
    }

    /// `from/x` replaces `to/x`, which holds a file, a folder, and a link to `kept`.
    private func replacement(
        _ given: Given, _ capabilities: Capabilities
    ) async throws -> (InMemoryFileSystem, RecordingFileSystem, Performing) {
        let memory = try await fromAndTo(.local, capabilities, partSize: chunk)
        try await memory.folder("kept")
        try await memory.put(foreign, at: "kept/file")
        if given == .fileForFolder {
            try await memory.put(old, at: "to/x")
        } else {
            for folder in ["to/x", "to/x/sub", "to/x/sub/empty"] { try await memory.folder(folder) }
            try await memory.put(old, at: "to/x/sub/file")
            try await memory.createSymlink(at: path("to/x/link"), target: "/kept")
        }
        if given.isFolderItem {
            try await memory.folder("from/x")
        } else {
            try await memory.put(new, at: "from/x")
        }
        let recorded = RecordingFileSystem(memory)
        var performing = try Performing(
            given.isRename ? .moveByRename : .copy, given.isFolderItem ? .directory : .file,
            from: (recorded, "from/x"), to: (recorded, "to/x"))
        performing.operation = .copy(
            sources: [SourceRef(location: try #require(performing.item.item.source))],
            destinationDirectory: try .at("to"))
        return (memory, recorded, performing.decided(given.kind, given.decision))
    }

    @Test(arguments: Given.allCases, Sink.allCases)
    private func whatIsReplacedGoesToTheTrashOrIsRemoved(_ given: Given, _ sink: Sink) async throws {
        for hasTrash in [false, true] {
            var capabilities = sink.capabilities
            capabilities.trash = hasTrash
            let (memory, recorded, prepared) = try await replacement(given, capabilities)
            var performing = prepared
            // The decision is used up before anything takes the name.
            let target = try path("to/x")
            let decisions = Recorder<JobItem.ItemConflict?>()
            var watching = recorded
            watching.before = { [saved = performing.saved] call in
                let takesTheName = [.createDirectory, .rename, .finish, .copyWithinFileSystem].contains(call.operation)
                if takesTheName, call.paths.last == target, let last = saved.values.last,
                    last.tempName == nil || call.operation == .rename
                {
                    decisions.append(last.conflict)
                }
            }
            (performing.source, performing.destination) = (watching, watching)
            try await performing.run(chunkSize: chunk)

            var expected: [String: Data?] = [
                "from": nil, "kept": nil, "kept/file": foreign, "to": nil, "to/x": given.isFolderItem ? nil : new,
            ]
            if !given.isRename { expected.updateValue(given.isFolderItem ? nil : new, forKey: "from/x") }
            if hasTrash {
                expected.updateValue(nil, forKey: ".Trash")
                if given == .fileForFolder {
                    expected[".Trash/x"] = old
                } else {
                    for folder in ["", "/sub", "/sub/empty"] { expected.updateValue(nil, forKey: ".Trash/x" + folder) }
                    expected[".Trash/x/sub/file"] = old
                    expected[".Trash/x/link"] = Data("/kept".utf8)
                }
            }
            #expect(try await memory.everything() == expected)
            #expect(recorded.calls(.trash).count == (hasTrash ? 1 : 0))
            #expect(decisions.values.last == .some(nil))
        }
    }

    /// SeaweedFS lists a folder that went with its last object.
    @Test func aFolderThatIsOnlyListedDoesNotStopTheReplacement() async throws {
        let (memory, recorded, prepared) = try await replacement(
            .folderForFolder,
            capabilities {
                $0.trash = false
                $0.bulkRemove = true
            })
        var performing = prepared
        let sub = try path("to/x/sub")
        var watching = recorded
        // The link in "to/x", after that folder was listed and before "sub" is.
        watching.before = { if $0.operation == .removeMany { try await memory.removeTree(sub) } }
        (performing.source, performing.destination) = (watching, watching)
        try await performing.run()
        #expect(recorded.calls(.list).last?.paths == [sub])
        #expect(try await memory.names(in: "to/x") == [])
    }

    /// 1,001 files and a link: two calls, and none for a folder.
    @Test(arguments: [false, true])
    func filesOfAReplacedFolderAreRemovedAtOnceWherePossible(fails: Bool) async throws {
        let (memory, recorded, prepared) = try await replacement(
            .folderForFolder,
            capabilities {
                $0.trash = false
                $0.bulkRemove = true
            })
        let names = (0...ReadyItems.removalItems).map { "file\($0)" }
        for name in names { try await memory.writeFile(path("to/x/\(name)"), Data()) }
        var performing = prepared
        let gone = try path("to/x/file7")
        var watching = recorded
        watching.before = { call in
            guard call.operation == .removeMany, call.paths.contains(gone) else { return }
            if fails {
                await memory.deny(gone)
            } else {
                // Somebody else was faster.
                try await memory.remove(gone)
            }
        }
        (performing.source, performing.destination) = (watching, watching)
        if fails {
            await #expect(throws: VFSError.self) { try await performing.run() }
            #expect(recorded.calls(.removeMany).count == 1)
            #expect(try await memory.names(in: "to/x").contains("file7"))
            #expect(try await memory.content("to/x/sub/file") == old)
            return
        }
        try await performing.run()
        let calls = recorded.calls(.removeMany).map(\.paths)
        #expect(calls.map(\.count) == [1000, 2, 1])
        #expect(try Set(calls.joined()) == Set((names + ["link", "sub/file"]).map { try path("to/x/\($0)") }))
        #expect(try await memory.names(in: "to/x") == [])
        #expect(try await memory.content("kept/file") == foreign)
    }

    @Test(arguments: [Given.folderForFolder, .folderForFile, .folderForMovedFile])
    private func aTrashThatFailsRemovesNothing(_ given: Given) async throws {
        let (memory, recorded, prepared) = try await replacement(given, .inMemoryDefault)
        var performing = prepared
        var refusing = recorded
        refusing.unsupported = [.trash]
        (performing.source, performing.destination) = (refusing, refusing)
        await #expect(throws: VFSError.unsupported(operation: "trash")) { try await performing.run() }
        #expect(try await memory.content("to/x/sub/file") == old)
        #expect(try await memory.names(in: "to/x") == ["link", "sub"])
    }

    @Test(arguments: [false, true])
    func aRemovalStopsAtTheNextEntry(isMarkerRefused: Bool) async throws {
        let (memory, recorded, prepared) = try await replacement(
            .folderForFolder,
            capabilities {
                $0.trash = false
                $0.bulkRemove = false
            })
        var performing = prepared
        var stopping = recorded
        stopping.before = { [control = performing.control] call in
            guard call.operation == .remove else { return }
            let isOfMarker = isMarker(call.paths[0])
            if isMarkerRefused, isOfMarker { throw VFSError.permissionDenied(call.paths[0]) }
            if !isOfMarker { control.request(.pause) }
        }
        (performing.source, performing.destination) = (stopping, stopping)
        if isMarkerRefused {
            await #expect(throws: VFSError.self) { try await performing.run() }
            #expect(try await memory.content("to/x/sub/file") == old)
        } else {
            await #expect(throws: CancellationError.self) { try await performing.run() }
            // The link was the first, and it is not followed.
            #expect(try await memory.names(in: "to/x") == ["sub"])
            #expect(try await memory.content("kept/file") == foreign)
            #expect(performing.savedItem.item.conflict?.decision == .replaceFolder)
        }
    }

    @Test func aMarkerThatCannotBeMadeRemovesNothing() async throws {
        let (memory, recorded, prepared) = try await replacement(.folderForFolder, .inMemoryDefault)
        var performing = prepared
        let marker = try path("to/x").appending(
            FolderMarker.name(for: performing.item.item.jobID, item: performing.item.item.id))
        var refusing = recorded
        refusing.before = { call in
            if call.operation == .createDirectory, call.paths[0] == marker { throw VFSError.permissionDenied(marker) }
        }
        (performing.source, performing.destination) = (refusing, refusing)
        await #expect(throws: VFSError.permissionDenied(marker)) { try await performing.run() }
        #expect(try await memory.content("to/x/sub/file") == old)
    }

    @Test(arguments: [false, true], [false, true])
    func aFolderThatHoldsTheSourceIsNotReplaced(isSecondRoute: Bool, isFile: Bool) async throws {
        // `to/x/sub/x` moves up and would replace the `to/x` that holds it.
        let memory = try await fromAndTo()
        for folder in ["to/x", "to/x/sub"] { try await memory.folder(folder) }
        if isFile {
            try await memory.put(new, at: "to/x/sub/x")
        } else {
            try await memory.folder("to/x/sub/x")
            try await memory.put(new, at: "to/x/sub/x/file")
        }
        let source: any FileSystem = isSecondRoute ? AliasedFileSystem.connection(to: memory) : memory
        let before = try await memory.everything()
        var performing = try Performing(
            .copy, isFile ? .file : .directory, from: (source, "to/x/sub/x"), to: (memory, "to/x"))
        performing.operation = .copy(
            sources: [SourceRef(location: try #require(performing.item.item.source))],
            destinationDirectory: try .at("to"))
        performing = performing.decided(
            isFile ? .typeMismatch : .directoryExists, isFile ? .replace : .replaceFolder)
        await #expect(throws: VFSError.replacedHoldsSource) { try await performing.run() }
        #expect(performing.savedItem.tempName == nil || isFile)
        try await performing.discard()
        #expect(try await memory.everything() == before)
    }

    /// The folder is itself what another item of the job copies.
    @Test(arguments: [false, true])
    func aFolderThatIsAnotherSourceIsNotReplaced(isSecondRoute: Bool) async throws {
        let memory = try await fromAndTo()
        for folder in ["from/x", "to/x"] { try await memory.folder(folder) }
        try await memory.put(old, at: "to/x/file")
        let source: any FileSystem = isSecondRoute ? AliasedFileSystem.connection(to: memory) : memory
        var performing = try Performing(.copy, .directory, from: (source, "from/x"), to: (memory, "to/x"))
        performing.operation = .copy(
            sources: try ["from/x", "to/x"].map { text in
                SourceRef(location: try .at(text, on: source.id))
            }, destinationDirectory: try .at("to"))
        performing = performing.decided(.directoryExists, .replaceFolder)
        let before = try await memory.everything()
        await #expect(throws: VFSError.replacedHoldsSource) { try await performing.run() }
        #expect(try await memory.everything() == before)
    }

    /// It can be in a folder above the source at that moment, and says nothing about this one.
    @Test func theMarkerOfTheListerIsNotTakenForTheItems() async throws {
        let (memory, _, performing) = try await replacement(.folderForFolder, .inMemoryDefault)
        let marker = FolderMarker.name(for: performing.item.item.jobID)
        try await memory.createDirectory(path("from").appending(marker))
        try await performing.run()
        #expect(try await memory.names(in: "to/x") == [])
        #expect(try await memory.names(in: "from") == [marker.display, "x"])
    }

    @Test(arguments: Sink.renaming)
    private func aFailedCopyOntoAFolderLeavesTheFolder(_ sink: Sink) async throws {
        let copy = try await Case(.copy, sink)
        try await copy.destination.folder("to/file")
        try await copy.destination.put(old, at: "to/file/inner")
        var performing = copy.performing.decided(.typeMismatch, .replace)
        performing.source = FaultyFileSystem(
            copy.source, faults: [.failRead(afterBytes: UInt64(chunk), with: Interruption.refusal)])
        await #expect(throws: Interruption.refusal) { try await performing.run(chunkSize: chunk) }
        #expect(try await copy.destination.content("to/file/inner") == old)
        #expect(performing.savedItem.item.conflict?.decision == .replace)
        var next = performing.again()
        next.source = copy.source
        try await next.run(chunkSize: chunk)
        #expect(try await copy.destination.content("to/file") == new)
    }

    /// Between the removal of the folder and the file that takes its place.
    @Test func whatAppearsAfterARemovalIsJudgedAnew() async throws {
        for given in [Given.folderForFolder, .folderForMovedFolder, .folderForFile, .folderForMovedFile] {
            let (memory, recorded, prepared) = try await replacement(given, .inMemoryDefault)
            var performing = prepared
            let once = Once()
            let target = try path("to/x")
            var watching = recorded
            watching.before = { call in
                guard [.createDirectory, .rename].contains(call.operation), call.paths.last == target else { return }
                // The temporary file at the most: the folder is gone.
                if try await memory.names(in: "to").allSatisfy({ $0 == ".x.cfmpart" }) {
                    try await once.run { try await memory.put(foreign, at: "to/x") }
                }
            }
            (performing.source, performing.destination) = (watching, watching)
            let outcome = try await raised { try await performing.run(chunkSize: chunk) }
            #expect(outcome.askedKind == (given.isFolderItem ? .typeMismatch : .fileExists))
            #expect(try await memory.content("to/x") == foreign)
            #expect(try await memory.names(in: "to") == ["x"])
            #expect(try await memory.names(in: "from") == ["x"])
        }
    }

    // MARK: Folders

    @Test(arguments: [ConflictPolicy.ask, .skip, .keepBoth, .overwrite, .overwriteIfNewer])
    func anExistingFolderFollowsThePolicy(_ policy: ConflictPolicy) async throws {
        for isRename in [false, true] {
            let memory = try await fromAndTo()
            for folder in ["from/x", "to/x"] { try await memory.folder(folder) }
            try await memory.put(old, at: "to/x/file")
            let before = try await memory.everything()
            var performing = try Performing(
                isRename ? .moveByRename : .copy, .directory, from: (memory, "from/x"), to: (memory, "to/x"))
            performing.policy = policy
            switch policy {
            case .overwrite, .overwriteIfNewer:
                if isRename {
                    await #expect(throws: NeedsExpansion.self) { try await performing.run() }
                    let merge = JobItem.ItemConflict(kind: .directoryExists, decision: .merge)
                    #expect(performing.saved.values.map(\.conflict) == [nil, merge])
                } else {
                    try await performing.run()
                }
            case .ask: #expect(try await raised { try await performing.run() }.askedKind == .directoryExists)
            case .skip: #expect(try await raised { try await performing.run() } == .skip(warning: nil))
            default: #expect(try await raised { try await performing.run() } == .rename(to: try path("to/x 2")))
            }
            #expect(try await memory.everything() == before)
        }
    }

    @Test func aRecordedMergeIsNotAskedAgain() async throws {
        let memory = try await fromAndTo()
        for folder in ["from/x", "to/x"] { try await memory.folder(folder) }
        let moving = try Performing(.moveByRename, .directory, from: (memory, "from/x"), to: (memory, "to/x"))
            .decided(.directoryExists, .merge)
        await #expect(throws: NeedsExpansion.self) { try await moving.run() }
        // As the queue makes it when the folder has to be listed.
        var copying = try Performing(.copy, .directory, from: (memory, "from/x"), to: (memory, "to/x"))
        copying.item.apply(ItemDetails(moving.savedItem))
        copying.item.removeSourceAfter = true
        try await copying.run()
    }

    @Test func aFolderBelowAMergedOneIsMerged() async throws {
        let memory = try await fromAndTo()
        for folder in ["from/x", "to/x"] { try await memory.folder(folder) }
        var performing = try Performing(.copy, .directory, from: (memory, "from/x"), to: (memory, "to/x"))
        performing.item.parentItemID = 7
        try await performing.run()
    }

    @Test func aMovedFolderWithSkippedChildrenStays() async throws {
        let source = try await fromAndTo()
        try await source.put(old, at: "from/skipped")
        let recorded = RecordingFileSystem(source)
        var performing = try Performing(
            .copy, .directory, from: (recorded, "from"), to: (try await fromAndTo(far), "to"))
        performing.item.removeSourceAfter = true
        performing.hasSkippedChildren = true
        let details = try await performing.run(.finish)
        #expect(details.warnings == ["sourceNotRemoved"])
        performing.item.apply(details)
        #expect(try await performing.run(.finish).warnings == ["sourceNotRemoved"])
        #expect(recorded.calls == [])
    }

    // MARK: Keep both

    @Test(arguments: Way.allCases)
    private func keepBothTakesTheFirstFreeNumber(_ way: Way) async throws {
        var copy = try await Case(way, existing: old)
        copy.performing.policy = .keepBoth
        for number in [2, 3, 5] { try await copy.destination.put(foreign, at: "to/file \(number)") }
        let chosen = try path("to/file 4")
        #expect(try await raised { try await copy.run() } == .rename(to: chosen))

        copy.performing.item = renamed(copy.performing.item, to: chosen)
        // Somebody takes that name too, and it is no question even when the policy asks.
        copy.performing.policy = .ask
        try await copy.destination.put(foreign, at: "to/file 4")
        #expect(try await raised { try await copy.run() } == .rename(to: try path("to/file 6")))
        try await copy.destination.remove(path("to/file 4"))
        _ = try await copy.run()
        #expect(try await copy.destination.content("to/file 4") == new)
        #expect(try await copy.destination.content("to/file") == old)
        #expect(try await copy.source.content("from/file") == (way == .copy ? new : nil))
    }

    private func renamed(_ item: TransferItem, to path: VFSPath) -> TransferItem {
        var (item, details) = (item, ItemDetails(item))
        details.resultPath = path
        item.apply(details)
        return item
    }

    @Test func keepBothFailsWhenAllNumbersAreTaken() async throws {
        var copy = try await Case(existing: old)
        copy.performing.policy = .keepBoth
        for number in 2...9_999 { try await copy.destination.put(Data(), at: "to/file \(number)") }
        await #expect(throws: VFSError.alreadyExists(try path("to/file"))) { _ = try await copy.run() }
        try await copy.destination.remove(path("to/file 9999"))
        #expect(try await raised { try await copy.run() } == .rename(to: try path("to/file 9999")))
    }

    @Test(arguments: [Sink.atomicRename, .publishing])
    private func aDiscardedItemCleansUpUnderItsNewName(_ sink: Sink) async throws {
        let copy = try await Case(.copy, sink, existing: old)
        let chosen = try path("to/file 2")
        // Uploads of somebody else that were interrupted, for the old name and for the new one.
        var uploads: [(name: VFSPath, id: String)] = []
        if sink == .publishing {
            for name in [try path("to/file"), chosen] {
                let upload = try await copy.destination.openWrite(name, options: WriteOptions(mode: .truncate))
                try await upload.write(foreign + new)
                await upload.abort()
                uploads.append((name, try #require(await upload.uploadID)))
            }
        } else {
            try await copy.destination.put(foreign, at: "to/.file.cfmpart")
        }
        let before = try await copy.destination.everything()
        var performing = copy.performing
        performing.item = renamed(performing.item, to: chosen)
        performing.destination = FaultyFileSystem(
            copy.destination,
            faults: [
                .hook(.write, atBytes: UInt64(chunk)) { [control = performing.control] in control.request(.cancel) }
            ])
        await #expect(throws: CancellationError.self) { try await performing.run(chunkSize: chunk) }
        let own = performing.savedItem.uploadID
        if sink == .publishing {
            #expect(try await copy.destination.resumableWriteOffset(chosen, uploadID: try #require(own)) != nil)
        } else {
            #expect(performing.savedItem.tempName?.display == ".file 2.cfmpart")
        }
        try await performing.discard()
        #expect(try await copy.destination.everything() == before)
        if let own { #expect(try await copy.destination.resumableWriteOffset(chosen, uploadID: own) == nil) }
        for upload in uploads {
            #expect(try await copy.destination.resumableWriteOffset(upload.name, uploadID: upload.id) != nil)
        }
    }

    // MARK: Links and spelling

    @Test(arguments: Way.allCases)
    private func aLinkIsSkippedWhereThereAreNone(_ way: Way) async throws {
        let source = try await fromAndTo()
        try await source.createSymlink(at: path("from/link"), target: "elsewhere")
        let isRename = way == .rename
        var view = RecordingFileSystem(
            isRename
                ? source.view(capabilities: capabilities { $0.symlinks = false })
                : try await fromAndTo(far, capabilities { $0.symlinks = false }))
        view.unsupported = [.rename]
        var performing = try Performing(
            isRename ? .moveByRename : .copy, .symlink, from: (isRename ? view : source, "from/link"),
            to: (view, "to/link"))
        performing.item.removeSourceAfter = way == .copyAndRemove
        #expect(try await raised { try await performing.run() } == .skip(warning: "symlinkSkipped"))
        #expect(try await source.names(in: "from") == ["link"])
    }

    /// Where the sink publishes, the file system in memory keeps the spelling of the file that it replaces.
    @Test(arguments: Way.allCases, Sink.allCases)
    private func theIncomingSpellingWins(_ way: Way, _ sink: Sink) async throws {
        var capabilities = sink.capabilities
        capabilities.caseSensitive = false
        let source = try await fromAndTo(.local, capabilities, partSize: chunk)
        let destination = way == .rename ? source : try await fromAndTo(far, capabilities, partSize: chunk)
        try await source.put(new, at: "from/Readme.md", newTime)
        try await destination.put(old, at: "to/README.md", oldTime)
        var performing = try Performing(
            way == .rename ? .moveByRename : .copy, from: (source, "from/Readme.md"), to: (destination, "to/Readme.md"))
        performing.item.removeSourceAfter = way == .copyAndRemove
        #expect(try await raised { try await performing.run() }.askedName == "README.md")
        performing.policy = .overwrite
        try await performing.run()
        #expect(try await destination.names(in: "to") == ["Readme.md"])
        #expect(try await destination.content("to/Readme.md") == new)
        #expect(try await source.names(in: "from") == (way == .copy ? ["Readme.md"] : []))
    }
}
