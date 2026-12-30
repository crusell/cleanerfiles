import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = 16
/// Of one size, so that only the date or the bytes tell them apart.
private let new = bytes(3 * chunk + 5, seed: 1)
private let old = bytes(3 * chunk + 5, seed: 2)
private let foreign = bytes(11, seed: 3)

private func time(_ seconds: Int64) -> Timestamp {
    Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true)
}
private let newTime = time(1_500_000_000)

private typealias Tree = [String: Node]

/// `memory` whose first `operation` at `text` is done and then says that the connection was lost.
private func losingAnswer(
    of operation: FaultyFileSystem.Operation, at text: String, _ memory: InMemoryFileSystem
) throws -> HookedFileSystem {
    let (once, target) = (Once(), try path(text))
    return HookedFileSystem(
        wrapped: memory,
        after: { if $0 == operation, $1 == target, once.first() { throw VFSError.connectionLost } })
}

extension InMemoryFileSystem {
    fileprivate func put(_ data: Data, at text: String, _ time: Timestamp) async throws {
        try await put(data, at: text)
        try await setAttributes(path(text), AttributeChanges(modified: time))
    }

    fileprivate func make(_ kind: JobItem.Kind, at text: String) async throws {
        switch kind {
        case .file: try await put(new, at: text, newTime)
        case .directory: try await createDirectory(path(text))
        case .symlink: try await createSymlink(at: path(text), target: "elsewhere")
        }
    }
}

extension Performing {
    /// The first run, whose last answer is lost.
    fileprivate func loseAnswer(sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: VFSError.connectionLost, sourceLocation: sourceLocation) {
            try await run(chunkSize: chunk)
        }
    }

    /// The next run after an interruption.
    fileprivate var repeated: Performing { again(after: .connectionLost) }
}

/// What somebody else has put under the new name while the source went away.
private enum Foreign: CaseIterable, Sendable {
    case otherSize, otherDate, otherKind, unknownDate, noSnapshot, nothing

    func put(in memory: InMemoryFileSystem, _ name: String) async throws {
        switch self {
        case .otherSize: try await memory.put(foreign, at: name, newTime)
        case .otherDate: try await memory.put(new, at: name, time(1_500_000_001))
        case .otherKind: try await memory.createDirectory(path(name))
        case .unknownDate, .noSnapshot: try await memory.put(new, at: name, newTime)
        case .nothing: break
        }
    }
}

/// An item that is performed again after an interruption: what the call before it did may have taken effect
/// (transfers.md section 14.3).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RepeatedRun {
    // MARK: Renames

    private static let renames = [JobItem.Action.rename, .moveByRename]

    /// The items of a batch rename are files, whatever they rename.
    private func renaming(
        _ action: JobItem.Action, _ kind: JobItem.Kind = .file, on fileSystem: any FileSystem
    ) throws -> Performing {
        try Performing(
            action, action == .rename ? .file : kind, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"),
            size: 53)
    }

    @Test(arguments: renames, [JobItem.Kind.file, .directory, .symlink])
    func aRenameWhoseAnswerWasLostIsDone(_ action: JobItem.Action, _ kind: JobItem.Kind) async throws {
        let memory = try await fromAndTo()
        try await memory.make(kind, at: "from/entry")
        let entry = try await memory.node(at: path("from/entry"))
        let first = try renaming(action, kind, on: losingAnswer(of: .rename, at: "to/entry", memory))
        await first.loseAnswer()
        let after: Tree = ["from": .directory, "to": .directory, "to/entry": entry]
        #expect(try await memory.tree() == after)

        let second = first.repeated
        let details = try await second.run()
        #expect(details.wasServerSide && details.step == .none)
        if action == .moveByRename { #expect(second.control.bytesDone == 53) }
        #expect(try await memory.tree() == after)
        // And once more.
        _ = try await second.repeated.run()

        // Nothing says that it was this item.
        await #expect(throws: VFSError.notFound(try path("from/entry"))) { try await first.again().run() }
        #expect(try await memory.tree() == after)
    }

    @Test(arguments: renames, Foreign.allCases)
    private func aForeignEntryIsNotTakenForTheRenamedOne(
        _ action: JobItem.Action, _ foreign: Foreign
    ) async throws {
        let memory = try await fromAndTo()
        try await memory.make(.file, at: "from/entry")
        let snapshot = Snapshot(try await memory.stat(path("from/entry"), followSymlinks: false))
        let first = try renaming(
            action, on: FaultyFileSystem(memory, faults: [.failCall(.rename, number: 1, with: .connectionLost)]))
        await first.loseAnswer()
        #expect(first.savedItem.sourceSnapshot == snapshot && snapshot.size == 53)

        try await memory.remove(path("from/entry"))
        try await foreign.put(in: memory, "to/entry")
        let before = try await memory.tree()
        var second = first.repeated
        if foreign == .noSnapshot { second.item.sourceSnapshot = nil }
        if foreign == .unknownDate { second.source = dated(memory) { _ in nil } }
        await #expect(throws: VFSError.notFound(try path("from/entry"))) { try await second.run() }
        #expect(try await memory.tree() == before)
    }

    /// The source is there, so nothing was renamed.
    @Test(arguments: renames)
    func aNameThatIsTakenIsJudgedAsInAFirstRun(_ action: JobItem.Action) async throws {
        let memory = try await fromAndTo()
        try await memory.make(.file, at: "from/entry")
        let first = try renaming(
            action, on: FaultyFileSystem(memory, faults: [.failCall(.rename, number: 1, with: .connectionLost)]))
        await first.loseAnswer()
        try await memory.put(new, at: "to/entry", newTime)
        let before = try await memory.tree()
        if action == .rename {
            await #expect(throws: VFSError.alreadyExists(try path("to/entry"))) { try await first.repeated.run() }
        } else {
            #expect(try await raised { try await first.repeated.run() }.askedKind == .fileExists)
        }
        #expect(try await memory.tree() == before)

        try await memory.remove(path("to/entry"))
        _ = try await first.repeated.run()
        #expect(try await memory.tree() == ["from": .directory, "to": .directory, "to/entry": .file(new)])
    }

    /// The first rename finds the name taken, and the answer of the second is lost.
    @Test func aMoveThatHasReplacedAFileIsDone() async throws {
        let memory = try await fromAndTo()
        try await memory.make(.file, at: "from/entry")
        try await memory.put(old, at: "to/entry")
        var first = try renaming(.moveByRename, on: losingAnswer(of: .rename, at: "to/entry", memory))
        first.policy = .overwrite
        await first.loseAnswer()
        _ = try await first.repeated.run()
        #expect(try await memory.tree() == ["from": .directory, "to": .directory, "to/entry": .file(new)])
    }

    // MARK: A rename that is a copy

    enum Renaming: CaseIterable, Sendable { case rename, moveByRename, exchange }

    /// What the destination shows under the new name in the next run, and whether it could set a date there.
    enum Shown: CaseIterable, Sendable {
        case laterDate, otherSize, earlierDate, canSetModified, canSetModifiedOnWrite
    }

    /// The first run of a rename, whose answer is lost, and the next one. The destination sets no dates, so a rename
    /// there can be a copy with a date of its own.
    private func renamedWithoutItsDate(_ way: Renaming, shows: Shown) async throws -> (InMemoryFileSystem, Performing) {
        let memory = try await fromAndTo()
        try await memory.make(.file, at: "from/entry")
        if way == .exchange { try await memory.put(old, at: "to/entry", time(1_000_000_000)) }
        let view = memory.view(
            capabilities: capabilities {
                $0.setModified = shows == .canSetModified
                $0.setModifiedOnWrite = shows == .canSetModifiedOnWrite
                $0.atomicRename = way != .exchange
            })
        let target = try path("to/entry")
        var lossy = RecordingFileSystem(view)
        lossy.afterRename = { if $0.paths.last == target { throw VFSError.connectionLost } }
        var first = try renaming(way == .rename ? .rename : .moveByRename, on: lossy)
        first.policy = .overwrite
        await first.loseAnswer()

        var changed = RecordingFileSystem(view)
        changed.stated = { path, entry in
            guard path == target else { return entry }
            return Entry(
                name: entry.name, kind: entry.kind, size: entry.size.map { shows == .otherSize ? $0 + 1 : $0 },
                modified: time(shows == .earlierDate ? 1_499_999_999 : 1_600_000_000), isHidden: entry.isHidden,
                backendSpecific: entry.backendSpecific)
        }
        var second = first.repeated
        second.source = changed
        second.destination = changed
        return (memory, second)
    }

    @Test(arguments: Renaming.allCases)
    func aRenameThatKeptNoDateIsDone(_ way: Renaming) async throws {
        let (memory, second) = try await renamedWithoutItsDate(way, shows: .laterDate)
        let details = try await second.run()
        #expect(details.step == .none && details.tempName == nil)
        var after: Tree = ["from": .directory, "to": .directory, "to/entry": .file(new)]
        if way == .exchange {
            // Nothing proves that the new file is this one, so the old one stays.
            after["to/.entry.cfmold"] = .file(old)
            #expect(details.warnings == [ItemWarning.replacedFileNotRemoved])
        } else {
            #expect(details.warnings == [])
        }
        #expect(try await memory.tree() == after)
    }

    @Test(arguments: Renaming.allCases, Shown.allCases.filter { $0 != .laterDate })
    func aRenameThatIsNotProvedFails(_ way: Renaming, _ shows: Shown) async throws {
        let (memory, second) = try await renamedWithoutItsDate(way, shows: shows)
        let before = try await memory.tree()
        let error: VFSError = way == .exchange ? .sourceChanged : .notFound(try path("from/entry"))
        await #expect(throws: error) { try await second.run() }
        #expect(try await memory.tree() == before)
    }

    /// Without the old file beside it, what has the name can be the old file.
    @Test func anExchangeWithoutTheOldFileIsNotProvedByALaterDate() async throws {
        let (memory, second) = try await renamedWithoutItsDate(.exchange, shows: .laterDate)
        try await memory.remove(path("to/.entry.cfmold"))
        let before = try await memory.tree()
        await #expect(throws: VFSError.sourceChanged) { try await second.run() }
        #expect(try await memory.tree() == before)
    }

    @Test func aCancelledExchangeThatIsNotProvedKeepsBothFiles() async throws {
        let (memory, second) = try await renamedWithoutItsDate(.exchange, shows: .laterDate)
        let before = try await memory.tree()
        try await second.discard()
        #expect(before["to/.entry.cfmold"] == .file(old) && before["to/entry"] == .file(new))
        #expect(try await memory.tree() == before)
    }

    // MARK: Trash

    /// Of the file system in memory.
    @Test func aTrashWhoseAnswerWasLostIsDone() async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/entry")
        let first = try Performing(.trash, from: (losingAnswer(of: .trash, at: "from/entry", memory), "from/entry"))
        await first.loseAnswer()
        let after = try await memory.tree()
        #expect(after[".Trash/entry"] == .file(new) && after["from/entry"] == nil)

        #expect(try await first.repeated.run().resultPath == nil)
        #expect(try await memory.tree() == after)
        await #expect(throws: VFSError.notFound(try path("from/entry"))) { try await first.again().run() }
        #expect(try await memory.tree() == after)
    }

    @Test func aTrashThatDidNotHappenIsRunAgain() async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/entry")
        let faulty = FaultyFileSystem(memory, faults: [.failCall(.trash, number: 1, with: .connectionLost)])
        let first = try Performing(.trash, from: (faulty, "from/entry"))
        await first.loseAnswer()
        #expect(try await first.repeated.run().resultPath == path(".Trash/entry"))
        #expect(try await memory.tree()[".Trash/entry"] == .file(new))
    }

    // MARK: Single entries

    enum Single: CaseIterable, Sendable {
        case directory, file, link

        var action: JobItem.Action {
            switch self {
            case .directory: .makeDirectory
            case .file: .createFile
            case .link: .createSymlink
            }
        }
        var call: FaultyFileSystem.Operation {
            switch self {
            case .directory: .createDirectory
            case .file: .finish
            case .link: .createSymlink
            }
        }
        var made: Node {
            switch self {
            case .directory: .directory
            case .file: .file(Data())
            case .link: .link("target")
            }
        }

        /// None is what `self` makes.
        var others: [Node] {
            [.directory, .file(Data()), .file(foreign), .link("target"), .link("other")].filter { $0 != made }
        }

        func performing(on fileSystem: any FileSystem) throws -> Performing {
            let kind: JobItem.Kind = self == .directory ? .directory : self == .file ? .file : .symlink
            var result = try Performing(action, kind, to: (fileSystem, "to/entry"))
            if self == .link {
                let at = Location(fileSystem: fileSystem.id, path: try path("to/entry"))
                result.operation = .createSymlink(links: [SymlinkSpec(at: at, target: "target")])
            }
            return result
        }
    }

    @Test(arguments: Single.allCases)
    func anEntryThatWasMadeIsDone(_ single: Single) async throws {
        let memory = try await fromAndTo()
        let first = try single.performing(on: losingAnswer(of: single.call, at: "to/entry", memory))
        await first.loseAnswer()
        let after: Tree = ["from": .directory, "to": .directory, "to/entry": single.made]
        #expect(try await memory.tree() == after)
        _ = try await first.repeated.run()
        #expect(try await memory.tree() == after)
        await #expect(throws: VFSError.alreadyExists(try path("to/entry"))) { try await first.again().run() }
        #expect(try await memory.tree() == after)
    }

    @Test(arguments: Single.allCases)
    func anotherEntryWithTheNameStays(_ single: Single) async throws {
        for other in single.others {
            let memory = try await fromAndTo()
            try await memory.make(["to/entry": other])
            let before = try await memory.tree()
            let item = try single.performing(on: memory).repeated
            // As in a first run: opening a folder to write says what it is.
            let error: VFSError =
                single == .file && other == .directory
                ? .isADirectory(try path("to/entry")) : .alreadyExists(try path("to/entry"))
            await #expect(throws: error, "\(other)") { try await item.run() }
            #expect(try await memory.tree() == before)
        }
    }

    // MARK: The rename that publishes a copy

    /// `from/file` on this Mac, on its way to `to/file` on a server.
    private struct Copy {
        let source: InMemoryFileSystem
        let destination: InMemoryFileSystem
        var performing: Performing

        init(
            existing: Data? = nil, _ capabilities: Capabilities = .inMemoryDefault,
            losing operation: FaultyFileSystem.Operation = .rename
        ) async throws {
            source = try await fromAndTo(partSize: chunk)
            destination = try await fromAndTo(.connection(UUID()), capabilities, partSize: chunk)
            try await source.put(new, at: "from/file", newTime)
            if let existing { try await destination.put(existing, at: "to/file", time(1_000_000_000)) }
            performing = try Performing(
                .copy, from: (source, "from/file"),
                to: (losingAnswer(of: operation, at: "to/file", destination), "to/file"), size: UInt64(new.count))
        }

        func trees() async throws -> [[String: Node]] { [try await source.tree(), try await destination.tree()] }
    }

    @Test(arguments: [VerificationLevel.none, .size, .checksum, .readBack], [false, true])
    func aCopyThatWasPublishedIsDone(_ level: VerificationLevel, replaces: Bool) async throws {
        var copy = try await Copy(existing: replaces ? old : nil)
        copy.performing.asks = { $0.verification = level }
        if replaces { copy.performing = copy.performing.decided(.fileExists, .replace) }
        await copy.performing.loseAnswer()
        #expect(copy.performing.savedItem.tempName?.display == ".file.cfmpart")
        let after = try await copy.trees()
        #expect(after[1] == ["from": .directory, "to": .directory, "to/file": .file(new)])
        let date = try await copy.destination.stat(path("to/file"), followSymlinks: false).modified

        var second = copy.performing.repeated
        let recorded = RecordingFileSystem(copy.destination)
        second.destination = recorded
        let details = try await second.run(chunkSize: chunk)
        #expect(details.tempName == nil && details.step == .none && details.warnings == [])
        #expect(details.verification == (level == .none ? .notRun : .passed))
        #expect(second.control.bytesDone == UInt64(new.count))
        #expect(recorded.calls(.openWrite) == [] && recorded.calls(.remove) == [])
        #expect(try await copy.trees() == after)
        #expect(try await copy.destination.stat(path("to/file"), followSymlinks: false).modified == date)
    }

    @Test func aPublishedCopyIsAskedAboutIfNothingSaysThatItIsOurs() async throws {
        let copy = try await Copy()
        await copy.performing.loseAnswer()
        let after = try await copy.trees()
        #expect(try await raised { try await copy.performing.again().run(chunkSize: chunk) }.askedKind == .fileExists)
        #expect(try await copy.trees() == after)
    }

    /// The journal has the step before the rename, so the file is that of the item.
    @Test func aMoveWhoseRenameLostItsAnswerIsDone() async throws {
        var copy = try await Copy()
        copy.performing.item.removeSourceAfter = true
        await copy.performing.loseAnswer()
        #expect(copy.performing.savedItem.step == .published)
        let second = copy.performing.repeated
        let details = try await second.run(chunkSize: chunk)
        #expect(details.step == .copied && details.tempName == nil && details.warnings == [])
        #expect(second.control.bytesDone == UInt64(new.count))
        let after = try await copy.trees()
        #expect(after[0]["from/file"] == nil && after[1]["to/file"] == .file(new) && after[1].count == 3)
    }

    /// Without its date, only the content can say that it is.
    @Test(arguments: [false, true])
    func aRenamedMoveWithoutADateIsCompared(isSame: Bool) async throws {
        var copy = try await Copy()
        copy.performing.item.removeSourceAfter = true
        await copy.performing.loseAnswer()
        try await copy.destination.put(isSame ? new : Data(repeating: 0, count: new.count), at: "to/file")
        let second = copy.performing.repeated
        if isSame {
            #expect(try await second.run(chunkSize: chunk).step == .copied)
        } else {
            #expect(try await raised { try await second.run(chunkSize: chunk) }.askedKind == .fileExists)
        }
        #expect(try await copy.trees()[0]["from/file"] == (isSame ? nil : .file(new)))
    }

    /// Somebody has removed the temporary file before it was renamed, so the old file is still there. It has the size and
    /// the date of the source, but the source is the only one with its content.
    @Test func aMoveDoesNotTakeTheOldFileForItsOwn() async throws {
        var copy = try await Copy(existing: old)
        copy.performing.item.removeSourceAfter = true
        copy.performing.policy = .overwrite
        await copy.performing.loseAnswer()
        #expect(copy.performing.savedItem.step == .published)
        try await copy.destination.put(Data(repeating: 0, count: new.count), at: "to/file", newTime)
        try await copy.performing.repeated.run(chunkSize: chunk)
        let after = try await copy.trees()
        #expect(after[0]["from/file"] == nil && after[1]["to/file"] == .file(new))
    }

    enum Difference: CaseIterable, Sendable {
        case size, date, unknownDate, bytes, kind, sourceChanged
    }

    @Test(arguments: Difference.allCases)
    func whatDiffersFromTheCopyIsAskedAbout(_ difference: Difference) async throws {
        var copy = try await Copy()
        copy.performing.asks = { $0.verification = .checksum }
        await copy.performing.loseAnswer()
        var second = copy.performing.repeated
        switch difference {
        case .size: try await copy.destination.put(foreign, at: "to/file", newTime)
        case .date: try await copy.destination.put(new, at: "to/file", time(1_500_000_002))
        case .unknownDate: second.destination = dated(copy.destination) { _ in nil }
        case .bytes: try await copy.destination.put(old, at: "to/file", newTime)
        case .kind:
            try await copy.destination.remove(path("to/file"))
            try await copy.destination.createDirectory(path("to/file"))
        case .sourceChanged: try await copy.source.put(old, at: "from/file", time(1_600_000_000))
        }
        let before = try await copy.trees()
        let kind = try await raised { try await second.run(chunkSize: chunk) }.askedKind
        #expect(kind == (difference == .kind ? .typeMismatch : .fileExists))
        #expect(try await copy.trees() == before)
    }

    /// Where a date is set after the rename, it is missing. Without a date to set, the size is enough.
    @Test(arguments: [false, true])
    func onlyADateThatTheCopySetsCounts(isSet: Bool) async throws {
        var copy = try await Copy(capabilities { $0.setModifiedOnWrite = false })
        copy.performing.asks = { $0.preserveModified = isSet }
        await copy.performing.loseAnswer()
        let after = try await copy.trees()
        let second = copy.performing.repeated
        if isSet {
            #expect(try await raised { try await second.run(chunkSize: chunk) }.askedKind == .fileExists)
        } else {
            _ = try await second.run(chunkSize: chunk)
        }
        #expect(try await copy.trees() == after)
    }

    /// Why an old file may be replaced without another question.
    enum Permission: CaseIterable, Sendable { case decision, rememberedChoice, policy }

    /// An earlier run deleted its temporary file and never heard that it had. The old file is still there, and without
    /// a date only its size could speak for it.
    @Test(arguments: Permission.allCases)
    func anOldFileOfTheSameSizeIsNotTakenForTheCopy(_ permission: Permission) async throws {
        let copy = try await Copy(existing: old)
        var first = copy.performing
        first.asks = { $0.preserveModified = false }
        first.destination = FaultyFileSystem(
            copy.destination, faults: [.failCall(.rename, number: 1, with: .connectionLost)])
        switch permission {
        case .decision: first = first.decided(.fileExists, .replace)
        case .rememberedChoice: first.remembered = [.fileExists: .replace]
        case .policy: first.policy = .overwrite
        }
        await first.loseAnswer()
        try await copy.destination.remove(path("to/.file.cfmpart"))
        #expect(try await copy.destination.content("to/file") == old)

        _ = try await first.repeated.run(chunkSize: chunk)
        #expect(try await copy.destination.tree() == ["from": .directory, "to": .directory, "to/file": .file(new)])
    }

    @Test func aPublishedCopyThatHasGoneIsMadeAgain() async throws {
        let copy = try await Copy()
        await copy.performing.loseAnswer()
        let after = try await copy.trees()
        try await copy.destination.remove(path("to/file"))
        _ = try await copy.performing.repeated.run(chunkSize: chunk)
        #expect(try await copy.trees() == after)
    }

    /// The journal has the step before `finish`, and the content says that the object is that of the item. Nothing else
    /// would: the date is that of the upload.
    @Test(arguments: [ConflictPolicy.ask, .overwrite])
    func aRepeatedMoveToASinkThatHadPublishedIsDone(_ policy: ConflictPolicy) async throws {
        var copy = try await Copy(capabilities { $0.sinkPublishesAtomically = true }, losing: .finish)
        copy.performing.item.removeSourceAfter = true
        copy.performing.policy = policy
        await copy.performing.loseAnswer()
        #expect(copy.performing.savedItem.step == .published)
        var after = try await copy.trees()
        #expect(after[0]["from/file"] == .file(new) && after[1]["to/file"] == .file(new))
        #expect(try await copy.performing.repeated.run(chunkSize: chunk).step == .copied)
        after[0]["from/file"] = nil
        #expect(try await copy.trees() == after)
    }

    // MARK: Folders

    /// `from` on this Mac, to be copied to `to/folder`, or to `to/folder 2`.
    private func folder(keepsBoth: Bool = true, on destination: any FileSystem) async throws -> Performing {
        var result = try Performing(
            .copy, .directory, from: (try await fromAndTo(), "from"), to: (destination, "to/folder"))
        var details = ItemDetails(result.item)
        if keepsBoth { details.resultPath = try path("to/folder 2") }
        result.item.apply(details)
        return result
    }

    @Test func aFolderOfKeepBothWhoseAnswerWasLostIsUsed() async throws {
        let memory = try await fromAndTo(.connection(UUID()))
        try await memory.make(["to/folder": .directory, "to/folder/kept": .file(old)])
        let first = try await folder(on: losingAnswer(of: .createDirectory, at: "to/folder 2", memory))
        await first.loseAnswer()
        let after = try await memory.tree()
        #expect(after["to/folder 2"] == .directory)

        let details = try await first.repeated.run()
        #expect(details.step == .madeFolder)
        #expect(try details.resultPath == path("to/folder 2"))
        #expect(try await memory.tree() == after)
    }

    @Test(arguments: [Node.directory, .file(foreign), .link("folder")])
    func aForeignEntryWithTheNameOfKeepBothStays(_ node: Node) async throws {
        let memory = try await fromAndTo(.connection(UUID()))
        try await memory.make(["to/folder": .directory, "to/folder 2": node])
        if node == .directory { try await memory.put(foreign, at: "to/folder 2/theirs") }
        let before = try await memory.tree()
        let second = try await folder(on: memory).repeated
        #expect(try await raised { try await second.run() } == .rename(to: try path("to/folder 3")))
        #expect(try await memory.tree() == before)
    }

    @Test func anEmptyFolderThatKeepBothDidNotNameIsAskedAbout() async throws {
        let memory = try await fromAndTo(.connection(UUID()))
        try await memory.createDirectory(path("to/folder"))
        let second = try await folder(keepsBoth: false, on: memory).repeated
        #expect(try await raised { try await second.run() }.askedKind == .directoryExists)
    }

    /// Also without an interruption: after a resume or a Retry.
    @Test(arguments: [ConflictPolicy.ask, .skip, .keepBoth, .overwrite], [false, true])
    func aFolderThatTheItemHasMadeGoesOnWithoutAQuestion(_ policy: ConflictPolicy, keepsBoth: Bool) async throws {
        let memory = try await fromAndTo(.connection(UUID()))
        let name = keepsBoth ? "to/folder 2" : "to/folder"
        try await memory.make([name: .directory, "\(name)/child": .file(old)])
        let before = try await memory.tree()
        var item = try await folder(keepsBoth: keepsBoth, on: memory)
        item.policy = policy
        item.item.step = .madeFolder
        #expect(try await item.run().step == .madeFolder)
        #expect(try await memory.tree() == before)

        guard policy == .ask, !keepsBoth else { return }
        item.item.step = .none
        #expect(try await raised { try await item.run() }.askedKind == .directoryExists)
        #expect(try await memory.tree() == before)
    }

    @Test(arguments: [Node.file(foreign), .link("/from")])
    func whatHasTakenThePlaceOfTheMadeFolderIsAskedAbout(_ node: Node) async throws {
        let memory = try await fromAndTo(.connection(UUID()))
        try await memory.make(["to/folder": node])
        let before = try await memory.tree()
        var item = try await folder(keepsBoth: false, on: memory)
        item.item.step = .madeFolder
        #expect(try await raised { try await item.run() }.askedKind == .typeMismatch)
        #expect(try await memory.tree() == before)
    }

    // MARK: A copied item whose copy is not accepted

    enum Mishap: CaseIterable, Sendable {
        case sourceChanged, copyGone, copyOfAnotherSize
    }

    @Test(arguments: Mishap.allCases)
    func aMoveWithoutItsCopyStartsAnew(_ mishap: Mishap) async throws {
        var copy = try await Copy()
        copy.performing.item.removeSourceAfter = true
        copy.performing.item.step = .copied
        copy.performing.item.sourceSnapshot = Snapshot(
            try await copy.source.stat(path("from/file"), followSymlinks: false))
        copy.performing.destination = copy.destination
        if mishap != .copyGone {
            try await copy.destination.put(mishap == .copyOfAnotherSize ? foreign : new, at: "to/file", newTime)
        }
        if mishap == .sourceChanged { try await copy.source.put(old, at: "from/file", time(1_600_000_000)) }
        let before = try await copy.trees()

        // While the connection is lost, nothing is known.
        var lost = copy.performing
        lost.destination = FaultyFileSystem(
            copy.destination, faults: [.failCall(.stat, number: 1, with: .connectionLost)])
        if mishap != .sourceChanged {
            await lost.loseAnswer()
            #expect(lost.savedItem.step == .copied)
        }

        // The warning of an earlier failure does not keep the step from being saved.
        copy.performing.item.apply(
            {
                var details = ItemDetails($0)
                details.warnings = [ItemWarning.sourceNotRemoved]
                return details
            }(copy.performing.item))
        let error = await #expect(throws: VFSError.self) { try await copy.performing.run(chunkSize: chunk) }
        #expect(error?.meansNoCopy == true)
        #expect(copy.performing.savedItem.step == TransferItem.Step.none)
        #expect(copy.performing.savedItem.item.warnings == [ItemWarning.sourceNotRemoved])
        #expect(try await copy.trees() == before)

        // Retry.
        let second = copy.performing.again()
        if mishap != .copyGone {
            #expect(try await raised { try await second.run(chunkSize: chunk) }.askedKind == .fileExists)
            #expect(try await copy.trees() == before)
            _ = try await second.decided(.fileExists, .replace).run(chunkSize: chunk)
        } else {
            #expect(try await second.run(chunkSize: chunk).warnings == [])
        }
        #expect(try await copy.source.tree("from") == [:])
        #expect(try await copy.destination.tree("to") == ["file": .file(mishap == .sourceChanged ? old : new)])
    }

    // MARK: A full disk

    enum Sink: CaseIterable, Sendable {
        case atomicRename, plainRename, publishing

        var capabilities: Capabilities {
            TransferEngineTests.capabilities {
                $0.atomicRename = self != .plainRename
                $0.sinkPublishesAtomically = self == .publishing
            }
        }
    }

    private static let full = [VFSError.insufficientSpace, .quotaExceeded]

    /// Of the write after two chunks, or of the end of the file.
    @Test(arguments: Sink.allCases, full)
    private func aFullDiskLeavesNothingOfTheCopy(_ sink: Sink, _ error: VFSError) async throws {
        let faults = [
            FaultyFileSystem.Fault.failWrite(afterBytes: UInt64(2 * chunk), with: error),
            .failCall(.finish, number: 1, with: error),
        ]
        for fault in faults {
            for (isMove, isReplacing) in [(false, false), (false, true), (true, true)] {
                var copy = try await Copy(existing: isReplacing ? old : nil, sink.capabilities)
                copy.performing.item.removeSourceAfter = isMove
                copy.performing.policy = .overwrite
                copy.performing.destination = FaultyFileSystem(copy.destination, faults: [fault])
                let before = try await copy.trees()
                await #expect(throws: error) { try await copy.performing.run(chunkSize: chunk) }
                #expect(try await copy.trees() == before)
                #expect(try await copy.destination.resumableWriteOffset(path("to/file")) == nil)
                let item = copy.performing.savedItem
                #expect(item.tempName == nil && !item.isDirectPartial && item.step == .none)
                #expect(copy.performing.control.bytesDone == 0)

                var next = copy.performing.again()
                next.destination = copy.destination
                _ = try await next.run(chunkSize: chunk)
                #expect(try await copy.destination.tree("to") == ["file": .file(new)])
            }
        }
    }

    /// What an earlier run has left goes too, although this one does not come to its first byte.
    @Test func tooLittleFreeSpaceLeavesNothingOfAnEarlierRun() async throws {
        let size: UInt64 = 65 << 20
        let source = SyntheticFileSystem(files: [FileName(raw: Data("big".utf8)): size], seed: 1)
        let snapshot = Snapshot(size: size, modified: newTime, etag: nil)
        let destination = try await fromAndTo(.connection(UUID()))
        try await destination.put(old, at: "to/big")
        let before = try await destination.tree()
        try await destination.put(foreign, at: "to/.big.cfmpart")
        var recorded = RecordingFileSystem(destination)
        recorded.freeSpace = 1 << 20
        var item = try Performing(.copy, from: (dated(source) { _ in newTime }, "big"), to: (recorded, "to/big"))
        item.policy = .overwrite
        item.item.tempName = try path("to/big").components.last?.partName
        item.item.sourceSnapshot = snapshot
        await #expect(throws: VFSError.insufficientSpace) { try await item.run() }
        #expect(recorded.calls(.openWrite) == [])
        #expect(try await destination.tree() == before)
        #expect(item.savedItem.tempName == nil)
        #expect(item.control.bytesDone == 0)
    }

    @Test(arguments: [false, true])
    func theJournalKeepsWhatCouldNotBeRemoved(publishes: Bool) async throws {
        var copy = try await Copy(existing: old, (publishes ? Sink.publishing : .atomicRename).capabilities)
        copy.performing.policy = .overwrite
        var recorded = RecordingFileSystem(
            FaultyFileSystem(
                copy.destination, faults: [.failWrite(afterBytes: UInt64(2 * chunk), with: .insufficientSpace)]))
        let opened = Once()
        recorded.before = { call in
            // For an upload the second opening drops the parts.
            if call.operation == .remove || call.operation == .openWrite && !opened.first() {
                throw VFSError.permissionDenied(.root)
            }
        }
        copy.performing.destination = recorded
        await #expect(throws: VFSError.insufficientSpace) { try await copy.performing.run(chunkSize: chunk) }
        let item = copy.performing.savedItem
        #expect(item.isDirectPartial == publishes)
        #expect(item.tempName?.display == (publishes ? nil : ".file.cfmpart"))
        #expect(try await copy.source.content("from/file") == new)
        #expect(try await copy.destination.content("to/file") == old)
        let part = Data(new.prefix(2 * chunk))
        #expect(try await copy.destination.content("to/.file.cfmpart") == (publishes ? nil : part))

        // It is still known as the item's own.
        try await copy.performing.discard(on: copy.destination)
        #expect(try await copy.destination.tree("to") == ["file": .file(old)])
        #expect(try await copy.destination.resumableWriteOffset(path("to/file")) == nil)
    }

    /// The old file has stepped aside and cannot go back. Then the names say what is whose, and all of them stay.
    @Test func aFullDiskInTheMiddleOfAReplacementLosesNoFile() async throws {
        var copy = try await Copy(existing: old, Sink.plainRename.capabilities)
        copy.performing.policy = .overwrite
        copy.performing.destination = FaultyFileSystem(
            copy.destination, faults: [2, 3].map { .failCall(.rename, number: $0, with: .insufficientSpace) })
        await #expect(throws: VFSError.insufficientSpace) { try await copy.performing.run(chunkSize: chunk) }
        #expect(copy.performing.savedItem.step == .replacing)
        #expect(
            try await copy.destination.tree("to") == [".file.cfmold": .file(old), ".file.cfmpart": .file(new)])
        var next = copy.performing.again()
        next.destination = copy.destination
        _ = try await next.run(chunkSize: chunk)
        #expect(try await copy.destination.tree("to") == ["file": .file(new)])
    }
}

extension Performing {
    fileprivate func discard(on destination: any FileSystem) async throws {
        try await DataPath().discard(savedItem, on: destination)
    }
}
