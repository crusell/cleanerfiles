import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let chunk = 16
private let new = bytes(3 * chunk + 5, seed: 1)
/// As long as `new`, so that only the bytes tell them apart: what a power loss can leave.
private let wrong = bytes(new.count, seed: 2)
private let old = bytes(2 * chunk + 3, seed: 3)
private let foreign = bytes(11, seed: 4)
/// As the file system in memory gives it back.
private let newTime = Timestamp(seconds: 1_500_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)

private typealias Tree = [String: Node]

private struct Refusal: Error {}

/// `memory` whose first `operation` at `text` is done and then ends the run.
private func stopping(
    after operation: FaultyFileSystem.Operation, at text: String, _ memory: InMemoryFileSystem
) throws -> HookedFileSystem {
    let (once, target) = (Once(), try path(text))
    return HookedFileSystem(
        wrapped: memory,
        after: { if $0 == operation, $1 == target, once.first() { throw VFSError.connectionLost } })
}

extension Performing {
    /// The engine or the Mac stops at the lost answer, so no error is recorded.
    fileprivate func stop(sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: VFSError.connectionLost, sourceLocation: sourceLocation) {
            try await run(chunkSize: chunk)
        }
    }
}

/// `from/file` with the content `new`, on its way to `to/file`, and what an earlier run has left there.
private struct Transfer {
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    let recordedSource: RecordingFileSystem
    let recorded: RecordingFileSystem
    var performing: Performing

    /// To this Mac or to a server; the source is on the other side. Files with the name `file` have the date of the
    /// source.
    init(
        to id: FileSystemID = .local, _ capabilities: Capabilities = .inMemoryDefault, isMove: Bool = false,
        step: TransferItem.Step = .none, hasTempName: Bool = false, distrusted: Bool = true, tree: Tree = [:]
    ) async throws {
        source = try await fromAndTo(id == .local ? far : .local, partSize: chunk)
        destination = try await fromAndTo(id, capabilities, partSize: chunk)
        try await source.put(new, at: "from/file", newTime)
        for (name, node) in tree { try await destination.make(["to/\(name)": node]) }
        if case .file = tree["file"] {
            try await destination.setAttributes(path("to/file"), AttributeChanges(modified: newTime))
        }
        recordedSource = RecordingFileSystem(source)
        recorded = RecordingFileSystem(destination)
        performing = try Performing(
            .copy, from: (recordedSource, "from/file"), to: (recorded, "to/file"), size: UInt64(new.count))
        performing.item.removeSourceAfter = isMove
        performing.item.step = step
        performing.item.sourceSnapshot = Snapshot(size: UInt64(new.count), modified: newTime, etag: nil)
        if hasTempName { performing.item.tempName = try path("to/file").components.last?.partName }
        performing = performing.recovered(distrusted: distrusted)
    }

    @discardableResult
    func run() async throws -> ItemDetails { try await performing.run(chunkSize: chunk) }

    var tree: Tree { get async throws { try await destination.tree("to") } }
    var original: Data? { get async throws { try await source.content("from/file") } }
    var modes: [WriteOptions.Mode?] { recorded.calls(.openWrite).map(\.mode) }
    var destinationReads: Int { recorded.calls(.openRead).count + recorded.calls(.checksum).count }
}

/// An item whose run ended with the engine or the Mac: only `wasInterrupted` says so (transfers.md section 14.3).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_RecoveryPerformer {
    // MARK: Renames and single entries

    private static let renames = [JobItem.Action.rename, .moveByRename]

    private func renaming(_ action: JobItem.Action, on fileSystem: any FileSystem) throws -> Performing {
        try Performing(action, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"))
    }

    @Test(arguments: renames, [false, true])
    func aRenameIsDoneOrRun(_ action: JobItem.Action, hadHappened: Bool) async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/entry", newTime)
        let fileSystem: any FileSystem =
            hadHappened
            ? try stopping(after: .rename, at: "to/entry", memory)
            : FaultyFileSystem(memory, faults: [.failCall(.rename, number: 1, with: .connectionLost)])
        let first = try renaming(action, on: fileSystem)
        await first.stop()
        #expect(try await first.recovered().run().wasServerSide)
        #expect(try await memory.tree() == ["from": .directory, "to": .directory, "to/entry": .file(new)])
    }

    @Test(arguments: renames)
    func aForeignFileIsNotTakenForTheRenamedOne(_ action: JobItem.Action) async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/entry", newTime)
        let first = try renaming(
            action, on: FaultyFileSystem(memory, faults: [.failCall(.rename, number: 1, with: .connectionLost)]))
        await first.stop()
        try await memory.remove(path("from/entry"))
        try await memory.put(foreign, at: "to/entry", newTime)
        let before = try await memory.tree()
        await #expect(throws: VFSError.notFound(try path("from/entry"))) { try await first.recovered().run() }
        #expect(try await memory.tree() == before)
    }

    @Test(arguments: [JobItem.Action.delete, .trash], [false, true])
    func aRemovalIsDoneOrRun(_ action: JobItem.Action, hadHappened: Bool) async throws {
        let memory = try await fromAndTo()
        if !hadHappened { try await memory.put(new, at: "from/entry") }
        let item = try Performing(action, from: (memory, "from/entry")).recovered()
        let isInTrash = action == .trash && !hadHappened
        #expect(try await item.run().resultPath == (isInTrash ? path(".Trash/entry") : nil))
        #expect(try await memory.tree("from") == [:])
        #expect(try await memory.content(".Trash/entry") == (isInTrash ? new : nil))
    }

    private static let made: [(JobItem.Action, JobItem.Kind, Node)] = [
        (.makeDirectory, .directory, .directory), (.createFile, .file, .file(Data())),
        (.createSymlink, .symlink, .link("target")),
    ]

    @Test(arguments: 0..<3)
    func anEntryIsMadeOrTakenAsMade(_ index: Int) async throws {
        let (action, kind, node) = Self.made[index]
        for existing in [nil, node, .file(foreign), .link("other")] {
            let memory = try await fromAndTo()
            if let existing { try await memory.make(["to/entry": existing]) }
            var item = try Performing(action, kind, to: (memory, "to/entry"))
            let at = Location(fileSystem: memory.id, path: try path("to/entry"))
            item.operation = .createSymlink(links: [SymlinkSpec(at: at, target: "target")])
            if existing == nil || existing == node {
                try await item.recovered().run()
                #expect(try await memory.tree("to") == ["entry": node])
            } else {
                await #expect(throws: VFSError.alreadyExists(at.path)) { try await item.recovered().run() }
                #expect(try await memory.tree("to") == ["entry": try #require(existing)])
            }
        }
    }

    @Test(arguments: [false, true])
    func attributesAreSetAgainAndTheOldOnesKept(hadHappened: Bool) async throws {
        let memory = try await fromAndTo()
        try await memory.put(new, at: "from/entry", newTime)
        var fileSystem = RecordingFileSystem(memory)
        let once = Once()
        fileSystem.before = { call in
            guard call.operation == .setAttributes, once.first() else { return }
            if hadHappened { try await memory.setAttributes(call.paths[0], AttributeChanges(permissions: 0o600)) }
            throw VFSError.connectionLost
        }
        var first = try Performing(.setAttributes, from: (fileSystem, "from/entry"))
        first.operation = .setAttributes(targets: [], changes: AttributeChanges(permissions: 0o600))
        let previous = try await memory.stat(path("from/entry"), followSymlinks: false).permissions?.mode
        #expect(previous != nil && previous != 0o600)
        await first.stop()
        let details = try await first.recovered().run()
        #expect(details.previousAttributes == AttributeChanges(permissions: previous))
        #expect(try await memory.stat(path("from/entry"), followSymlinks: false).permissions?.mode == 0o600)
    }

    // MARK: A rename through a temporary name

    enum Parked: CaseIterable, Sendable { case isThere, isDone, isLost, nameIsTaken }

    @Test(arguments: Parked.allCases)
    func aParkedFileGoesOnToItsFinalName(_ parked: Parked) async throws {
        let memory = try await fromAndTo()
        if parked == .isThere || parked == .nameIsTaken {
            try await memory.put(new, at: "from/.cfm-rename-1", newTime)
        }
        if parked == .isDone { try await memory.put(new, at: "from/b", newTime) }
        if parked == .isLost || parked == .nameIsTaken { try await memory.put(foreign, at: "from/b", newTime) }
        let before = try await memory.tree()
        var item = try Performing(.rename, from: (memory, "from/a"), to: (memory, "from/b"))
        item.item.step = .renamedToTemp
        item.item.tempName = try path(".cfm-rename-1").components.last
        item.item.sourceSnapshot = Snapshot(size: UInt64(new.count), modified: newTime, etag: nil)

        // The file that is parked is the only one: a cancel must not delete it.
        try await item.recovered().discard()
        #expect(try await memory.tree() == before)

        switch parked {
        case .isThere, .isDone:
            let details = try await item.recovered().run()
            #expect(details.step == .none && details.tempName == nil && details.wasServerSide)
            #expect(try await memory.tree("from") == ["b": .file(new)])
        case .isLost:
            await #expect(throws: VFSError.notFound(try path("from/.cfm-rename-1"))) {
                try await item.recovered().run()
            }
            #expect(try await memory.tree() == before)
        case .nameIsTaken:
            await #expect(throws: VFSError.alreadyExists(try path("from/b"))) { try await item.recovered().run() }
            #expect(try await memory.tree() == before)
        }
    }

    // MARK: Copies, without doubt

    private static let plainRename = capabilities { $0.atomicRename = false }
    private static let publishing = capabilities { $0.sinkPublishesAtomically = true }

    @Test(arguments: [false, true])
    func aCopyWhoseTemporaryFileIsGone(hadHappened: Bool) async throws {
        let transfer = try await Transfer(
            to: far, hasTempName: true, distrusted: false, tree: hadHappened ? ["file": .file(new)] : [:])
        let details = try await transfer.run()
        #expect(details.tempName == nil)
        #expect(transfer.modes == (hadHappened ? [] : [.create]))
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    /// Each combination of names that a replacement can be cut off at, also after the Mac has stopped. A server has
    /// answered `finish`, so nothing is sent again. Only where nothing but the content tells the new file from the old one,
    /// a move reads it back.
    @Test(arguments: [false, true], [false, true])
    func aReplacementOnAServerIsSettledFromTheNames(isMove: Bool, distrusted: Bool) async throws {
        let combinations: [Tree] = [
            ["file": .file(old), ".file.cfmpart": .file(new)],
            [".file.cfmold": .file(old), ".file.cfmpart": .file(new)],
            [".file.cfmold": .file(old), "file": .file(new)],
            ["file": .file(new)],
        ]
        for tree in combinations {
            var transfer = try await Transfer(
                to: far, Self.plainRename, isMove: isMove, step: .replacing, hasTempName: true,
                distrusted: distrusted, tree: tree)
            transfer.performing.policy = .overwrite
            let details = try await transfer.run()
            #expect(try await transfer.tree == ["file": .file(new)], "\(tree.keys)")
            #expect(try await transfer.original == (isMove ? nil : new))
            #expect(transfer.recorded.bytesWritten == 0)
            #expect(transfer.destinationReads == (isMove && Set(tree.keys) == ["file"] ? 1 : 0))
            #expect(!details.distrustsPartialData && details.step != .replacing)
        }
    }

    /// Somebody has removed the temporary file before it was renamed. What has the final name is as long as the source,
    /// and no date tells them apart. Only the content proves that the source may go.
    @Test func aMoveDoesNotRemoveItsSourceForAnotherFileOfTheSameSize() async throws {
        var transfer = try await Transfer(
            to: far, isMove: true, step: .published, hasTempName: true, distrusted: false,
            tree: ["file": .file(wrong)])
        transfer.performing.asks = { $0.preserveModified = false }
        #expect(try await raised { try await transfer.run() }.askedKind == .fileExists)
        #expect(try await transfer.tree == ["file": .file(wrong)])
        #expect(try await transfer.original == new)
    }

    /// The same before the old file was put aside.
    @Test func aMoveDoesNotRemoveItsSourceForTheFileThatItReplaces() async throws {
        var transfer = try await Transfer(
            to: far, Self.plainRename, isMove: true, step: .replacing, hasTempName: true, distrusted: false,
            tree: ["file": .file(wrong)])
        transfer.performing.policy = .overwrite
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
        #expect(try await transfer.original == nil)
    }

    @Test(arguments: [false, true])
    func aFileThatAServerHasIsNotReadBack(distrusted: Bool) async throws {
        for isMove in [false, true] {
            let transfer = try await Transfer(
                to: far, isMove ? .inMemoryDefault : Self.publishing, isMove: isMove,
                step: isMove ? .copied : .published, distrusted: distrusted, tree: ["file": .file(new)])
            let details = try await transfer.run()
            #expect(transfer.destinationReads == 0 && transfer.modes == [])
            #expect(!details.distrustsPartialData)
            #expect(try await transfer.tree == ["file": .file(new)])
            #expect(try await transfer.original == (isMove ? nil : new))
        }
    }

    private static let levels = [VerificationLevel.none, .size, .checksum, .readBack]

    @Test(arguments: levels)
    func aPublishedObjectThatIsGoneIsCopiedAgain(_ level: VerificationLevel) async throws {
        var transfer = try await Transfer(to: far, Self.publishing, step: .published, distrusted: false)
        transfer.performing.asks = { $0.verification = level }
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    @Test(arguments: levels, [Node.file(Data("short".utf8)), .directory, .link("elsewhere")])
    func whatIsNotThePublishedObjectIsAskedAbout(_ level: VerificationLevel, _ node: Node) async throws {
        var transfer = try await Transfer(
            to: far, Self.publishing, step: .published, distrusted: false, tree: ["file": node])
        transfer.performing.asks = { $0.verification = level }
        let isAsked = try await raised { try await transfer.run() }.askedKind != nil
        #expect(isAsked)
        #expect(try await transfer.tree == ["file": node])
    }

    // MARK: Partial data that proves nothing

    @Test(arguments: [FileSystemID.local, far])
    func aPartialFileWithAGapIsNotContinued(_ id: FileSystemID) async throws {
        var gap = Data(new.prefix(2 * chunk))
        gap.replaceSubrange(4..<12, with: Data(count: 8))
        for distrusted in [true, false] {
            let transfer = try await Transfer(
                to: id, hasTempName: true, distrusted: distrusted, tree: [".file.cfmpart": .file(gap)])
            let details = try await transfer.run()
            // Without the mark it is continued, so the gap would be published.
            #expect(transfer.modes == [distrusted ? .create : .resume(at: UInt64(2 * chunk))])
            #expect((try await transfer.tree == ["file": .file(new)]) == distrusted)
            guard distrusted else { continue }
            #expect(transfer.recordedSource.calls(.openRead).map(\.offset) == [0])
            #expect(!details.distrustsPartialData)
            // The mark is there until the file is gone.
            let saved = transfer.performing.saved.values
            #expect(saved.allSatisfy { !$0.distrustsPartialData })
        }
    }

    @Test func theMarkStaysWhileTheDoubtfulFileIsThere() async throws {
        var transfer = try await Transfer(hasTempName: true, tree: [".file.cfmpart": .file(wrong)])
        transfer.performing.destination = FaultyFileSystem(
            transfer.destination, faults: [.failCall(.remove, number: 1, with: .connectionLost)])
        await transfer.performing.stop()
        #expect(transfer.performing.savedItem.distrustsPartialData)
        #expect(try await transfer.tree == [".file.cfmpart": .file(wrong)])
    }

    /// The row is older than the disk, so nothing says whose file it is.
    @Test(arguments: [FileSystemID.local, far])
    func aPartialFileThatTheRowDoesNotKnowIsAskedAbout(_ id: FileSystemID) async throws {
        let tree: Tree = [".file.cfmpart": .file(Data(new.prefix(2 * chunk)))]
        var transfer = try await Transfer(to: id, tree: tree)
        let question: ConflictOutcome = try await raised { try await transfer.run() }
        #expect(question.askedKind == .partialExists)
        // Its end can be missing or wrong, so nobody is offered to go on from it.
        #expect(question.canResume == false)
        #expect(try await transfer.tree == tree)
        #expect(transfer.modes == [] && transfer.recorded.calls(.remove) == [])

        transfer.performing = transfer.performing.decided(.partialExists, .startOver)
        #expect(transfer.performing.item.distrustsPartialData)
        #expect(try await !transfer.run().distrustsPartialData)
        #expect(transfer.modes == [.create])
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    /// The server states the offset itself.
    @Test func aMarkedUploadGoesOnFromTheOffsetOfTheServer() async throws {
        var transfer = try await Transfer(to: far, Self.publishing, distrusted: false)
        transfer.performing.destination = FaultyFileSystem(
            transfer.destination, faults: [.failWrite(afterBytes: UInt64(2 * chunk + 3), with: .connectionLost)])
        await transfer.performing.stop()
        #expect(transfer.performing.savedItem.isDirectPartial)
        transfer.performing = transfer.performing.recovered(distrusted: true)
        transfer.performing.destination = transfer.recorded
        #expect(try await !transfer.run().distrustsPartialData)
        #expect(transfer.modes == [.resume(at: UInt64(2 * chunk))])
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    /// After a restart of the Mac every waiting item has the mark.
    @Test(arguments: [FileSystemID.local, far], [false, true])
    func theMarkCostsAnItemThatNeverRanNothing(_ id: FileSystemID, publishes: Bool) async throws {
        var calls: [[RecordingFileSystem.Call]] = []
        var saved: [[ItemDetails]] = []
        for distrusted in [false, true] {
            var transfer = try await Transfer(
                to: id, publishes ? Self.publishing : .inMemoryDefault, distrusted: distrusted)
            transfer.performing.item.wasInterrupted = false
            let details = try await transfer.run()
            #expect(!details.distrustsPartialData)
            calls.append(transfer.recordedSource.calls + transfer.recorded.calls)
            saved.append(transfer.performing.saved.values)
        }
        #expect(calls[0] == calls[1])
        #expect(!calls[0].contains { isMarker($0.paths.first) })
        #expect(saved[0] == saved[1])
    }

    // MARK: Files on this Mac after a power loss

    enum Doubtful: CaseIterable, Sendable {
        case replaced, replacedWithoutOldFile, published, publishedWithoutAnswer, copied

        var step: TransferItem.Step {
            switch self {
            case .replaced, .replacedWithoutOldFile: .replacing
            case .published: .published
            case .publishedWithoutAnswer: .none
            case .copied: .copied
            }
        }
        var hasTempName: Bool { self != .published && self != .copied }
    }

    private func doubtful(
        _ doubtful: Doubtful, _ content: Data, _ policy: ConflictPolicy, isMove: Bool, hasChecksums: Bool = true
    ) async throws -> Transfer {
        var tree: Tree = ["file": .file(content)]
        if doubtful == .replaced { tree[".file.cfmold"] = .file(old) }
        let capabilities = capabilities {
            $0.atomicRename = doubtful.step != .replacing
            $0.sinkPublishesAtomically = doubtful == .published
            if !hasChecksums { $0.checksums = [] }
        }
        var transfer = try await Transfer(
            capabilities, isMove: isMove, step: doubtful.step, hasTempName: doubtful.hasTempName, tree: tree)
        transfer.performing.policy = policy
        return transfer
    }

    /// Whether the item can be a move.
    private func canMove(_ doubtful: Doubtful) -> [Bool] {
        switch doubtful {
        case .replaced, .replacedWithoutOldFile: [false, true]
        case .published, .publishedWithoutAnswer: [false]
        case .copied: [true]
        }
    }

    @Test(arguments: Doubtful.allCases, [false, true])
    func aFileWithTheRightContentIsDone(_ doubtful: Doubtful, hasChecksums: Bool) async throws {
        for isMove in canMove(doubtful) {
            let transfer = try await self.doubtful(
                doubtful, new, .ask, isMove: isMove, hasChecksums: hasChecksums)
            let details = try await transfer.run()
            #expect(!details.distrustsPartialData)
            #expect(try await transfer.tree == ["file": .file(new)])
            #expect(try await transfer.original == (isMove ? nil : new))
            #expect(transfer.modes == [])
            #expect(transfer.recorded.calls(hasChecksums ? .checksum : .openRead).count == 1)
        }
    }

    /// The size and the date are right.
    @Test(arguments: Doubtful.allCases, [false, true])
    func aFileWithTheWrongContentIsCopiedAgain(_ doubtful: Doubtful, hasChecksums: Bool) async throws {
        for isMove in canMove(doubtful) {
            var transfer = try await self.doubtful(
                doubtful, wrong, .overwrite, isMove: isMove, hasChecksums: hasChecksums)
            // Cut off again, before the first byte is copied.
            let isOver = Watched(false)
            var cut = transfer.recordedSource
            cut.before = { [recorded = transfer.recorded] call in
                guard call.operation == .openRead, call.paths == [try path("from/file")] else { return }
                if hasChecksums || recorded.calls(.openRead).count > 0, !isOver.value {
                    throw VFSError.connectionLost
                }
            }
            transfer.performing.source = cut
            // Without checksums, the comparison opens both files at once, and the order is not known.
            if hasChecksums {
                await transfer.performing.stop()
                #expect(try await transfer.original == new)
                #expect(try await transfer.tree["file"] == .file(doubtful == .replaced ? old : wrong))
                transfer.performing = transfer.performing.recovered(
                    distrusted: transfer.performing.savedItem.distrustsPartialData)
            }
            isOver.update { $0 = true }
            #expect(try await !transfer.run().distrustsPartialData)
            #expect(try await transfer.tree == ["file": .file(new)])
            #expect(try await transfer.original == (isMove ? nil : new))
        }
    }

    /// No policy leaves the damaged file there without a word.
    @Test(arguments: Doubtful.allCases, [ConflictPolicy.ask, .skip, .overwriteIfNewer])
    func aFileWithTheWrongContentIsAskedAbout(_ doubtful: Doubtful, _ policy: ConflictPolicy) async throws {
        for isMove in canMove(doubtful) where doubtful != .replaced {
            // A power loss can also leave a shorter file.
            for content in [wrong, Data(new.prefix(chunk))] {
                var transfer = try await self.doubtful(doubtful, content, policy, isMove: isMove)
                #expect(try await raised { try await transfer.run() }.askedKind == .fileExists)
                #expect(try await transfer.tree == ["file": .file(content)])
                #expect(try await transfer.original == new)
                // The answer counts, and is not forgotten by another look at the file.
                transfer.performing = transfer.performing.decided(.fileExists, .replace)
                try await transfer.run()
                #expect(try await transfer.tree == ["file": .file(new)])
                #expect(try await transfer.original == (isMove ? nil : new))
            }
        }
    }

    /// Of the two renames that put the old file back, or before the journal hears of them.
    @Test(arguments: 1...3)
    func puttingTheOldFileBackCanBeCutOff(at number: Int) async throws {
        var transfer = try await doubtful(.replaced, wrong, .overwrite, isMove: true)
        transfer.performing.destination = FaultyFileSystem(
            transfer.destination, faults: number < 3 ? [.failCall(.rename, number: number, with: .connectionLost)] : [])
        if number == 3 { transfer.performing.beforeSave = { _ in throw VFSError.connectionLost } }
        await transfer.performing.stop()
        #expect(try await transfer.tree.values.contains(.file(old)))
        #expect(try await transfer.original == new)
        #expect(transfer.performing.savedItem.step == .replacing)
        transfer.performing = transfer.performing.recovered(distrusted: true)
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
        #expect(try await transfer.original == nil)
    }

    @Test func aMovedFileThatIsGoneAfterAPowerLossIsCopiedAgain() async throws {
        let transfer = try await Transfer(isMove: true, step: .copied)
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
        #expect(try await transfer.original == nil)
    }

    @Test func aMoveWhoseSourceIsRemovedAlreadyIsDone() async throws {
        let transfer = try await Transfer(isMove: true, step: .copied, tree: ["file": .file(new)])
        try await transfer.source.remove(path("from/file"))
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    /// Nothing can prove the new file any more, so neither of the two goes.
    @Test func aReplacementWithoutItsSourceLosesNoFile() async throws {
        let transfer = try await doubtful(.replaced, new, .overwrite, isMove: false)
        try await transfer.source.remove(path("from/file"))
        await #expect(throws: VFSError.notFound(try path("from/file"))) { try await transfer.run() }
        #expect(try await transfer.tree == ["file": .file(old), ".file.cfmpart": .file(new)])
    }

    @Test func aReplacedLinkIsComparedByItsTarget() async throws {
        for target in ["elsewhere", "damaged"] {
            var transfer = try await Transfer(
                Self.plainRename, step: .replacing, hasTempName: true,
                tree: [".file.cfmold": .file(old), "file": .link(target)])
            transfer.performing.policy = .overwrite
            transfer = try transfer.ofLink()
            try await transfer.source.remove(path("from/file"))
            try await transfer.source.createSymlink(at: path("from/file"), target: "elsewhere")
            try await transfer.run()
            #expect(try await transfer.tree == ["file": .link("elsewhere")])
        }
    }

    // MARK: Cancelled items

    @Test func aCancelledReplacementKeepsTheOldFileIfTheNewOneIsDoubtful() async throws {
        for distrusted in [false, true] {
            let transfer = try await Transfer(
                Self.plainRename, step: .replacing, hasTempName: true, distrusted: distrusted,
                tree: [".file.cfmold": .file(old), "file": .file(new)])
            try await transfer.performing.discard()
            #expect(try await transfer.tree == ["file": .file(distrusted ? old : new)])
        }
    }

    @Test func onlyWhatTheItemHasMadeIsDiscarded() async throws {
        let tree: Tree = ["file": .file(foreign), ".file.cfmpart": .file(foreign), ".file.cfmold": .file(foreign)]
        for capabilities in [Capabilities.inMemoryDefault, Self.publishing] {
            let transfer = try await Transfer(capabilities, tree: tree)
            try await transfer.performing.discard()
            #expect(try await transfer.tree == tree)
            #expect(transfer.recorded.calls(.remove) == [] && transfer.recorded.calls(.openWrite) == [])
        }
    }

    // MARK: A sink that leaves a gap

    @Test(arguments: [false, true])
    func aGapThatTheSinkReportsIsNotContinued(leavesGap: Bool) async throws {
        var transfer = try await Transfer(to: far, distrusted: false)
        let hooked = HookedFileSystem(wrapped: transfer.destination, leavesGap: { leavesGap })
        transfer.performing.destination = RecordingFileSystem(
            FaultyFileSystem(
                hooked, faults: [.failWrite(afterBytes: UInt64(2 * chunk + 3), with: .connectionLost)]))
        await transfer.performing.stop()
        let item = transfer.performing.savedItem
        #expect(item.distrustsPartialData == leavesGap && item.tempName != nil)

        transfer.performing = transfer.performing.again(after: .connectionLost)
        transfer.performing.destination = transfer.recorded
        #expect(try await !transfer.run().distrustsPartialData)
        #expect(transfer.modes == [leavesGap ? .create : .resume(at: UInt64(2 * chunk + 3))])
        #expect(transfer.performing.savedItem.distrustsPartialData == false)
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    // MARK: Before a folder is replaced

    @Test(arguments: [false, true])
    func theQueueHearsOfAFolderBeforeItIsRemoved(refuses: Bool) async throws {
        let destination = try await fromAndTo(far, capabilities { $0.trash = false })
        try await destination.make(["to/x": .directory, "to/x/file": .file(old)])
        let source = try await fromAndTo()
        try await source.createDirectory(path("from/x"))
        var item = try Performing(.copy, .directory, from: (source, "from/x"), to: (destination, "to/x"))
        item = item.decided(.directoryExists, .replaceFolder)
        let told = Recorder<Location>()
        item.willReplaceFolder = { folder in
            told.append(folder)
            #expect(try await destination.content("to/x/file") == old)
            if refuses { throw Refusal() }
        }
        if refuses {
            await #expect(throws: Refusal.self) { try await item.run() }
            #expect(try await destination.tree("to") == ["x": .directory, "x/file": .file(old)])
        } else {
            try await item.run()
            #expect(try await destination.tree("to") == ["x": .directory])
        }
        #expect(told.values == [Location(fileSystem: far, path: try path("to/x"))])
    }

    @Test func theQueueDoesNotHearOfAMergeOrAFile() async throws {
        let told = Recorder<Location>()
        let destination = try await fromAndTo(far)
        try await destination.make(["to/x": .directory])
        let source = try await fromAndTo()
        var merge = try Performing(.copy, .directory, from: (source, "from"), to: (destination, "to/x"))
        merge = merge.decided(.directoryExists, .merge)
        merge.willReplaceFolder = { told.append($0) }
        try await merge.run()

        var transfer = try await Transfer(tree: ["file": .file(old), ".file.cfmpart": .file(foreign)])
        transfer.performing = transfer.performing.decided(.partialExists, .startOver)
        transfer.performing.policy = .overwrite
        transfer.performing.willReplaceFolder = { told.append($0) }
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
        #expect(told.values == [])
    }

    // MARK: A move to a sink that publishes

    enum Published: CaseIterable, Sendable { case published, publishedNotVerified, keptBoth }

    /// The journal has the step before `finish`, and the content is the proof for which the source goes.
    @Test(arguments: Published.allCases, [false, true])
    func aMoveThatHadPublishedIsDone(_ published: Published, distrusted: Bool) async throws {
        var transfer = try await Transfer(
            to: far, Self.publishing, isMove: true, distrusted: false,
            tree: published == .keptBoth ? ["file": .file(foreign)] : [:])
        switch published {
        case .published:
            transfer.performing.destination = try stopping(after: .finish, at: "to/file", transfer.destination)
        case .publishedNotVerified:
            let isFinished = Watched(false)
            transfer.performing.destination = HookedFileSystem(
                wrapped: transfer.destination,
                beforeStat: { _ in if isFinished.value { throw VFSError.connectionLost } },
                after: { operation, _ in if operation == .finish { isFinished.update { $0 = true } } })
        case .keptBoth:
            var details = ItemDetails(transfer.performing.item)
            details.resultPath = try path("to/file 2")
            transfer.performing.item.apply(details)
            transfer.performing.destination = try stopping(after: .finish, at: "to/file 2", transfer.destination)
        }
        await transfer.performing.stop()
        #expect(try await transfer.source.content("from/file") == new)
        let before = try await transfer.tree
        #expect(before[published == .keptBoth ? "file 2" : "file"] == .file(new))

        transfer.performing = transfer.performing.recovered(distrusted: distrusted)
        transfer.performing.destination = transfer.destination
        #expect(try await transfer.run().step == .copied)
        #expect(try await transfer.source.content("from/file") == nil)
        #expect(try await transfer.tree == before)
    }

    // MARK: What stays undecided

    /// Nothing proves that the link is that of this item, so no source is removed for it.
    @Test(arguments: [false, true])
    func aMoveOfALinkWithoutProofKeepsBothSides(distrusted: Bool) async throws {
        var transfer = try await Transfer(to: far, isMove: true, distrusted: false).ofLink()
        try await transfer.source.remove(path("from/file"))
        try await transfer.source.createSymlink(at: path("from/file"), target: "elsewhere")
        transfer.performing.destination = try stopping(after: .createSymlink, at: "to/file", transfer.destination)
        await transfer.performing.stop()
        let before = [try await transfer.source.tree(), try await transfer.tree]
        #expect(before[0]["from/file"] != nil && !before[1].isEmpty)

        transfer.performing = transfer.performing.recovered(distrusted: distrusted)
        transfer.performing.destination = transfer.destination
        #expect(try await raised { try await transfer.run() }.askedKind == .fileExists)
        #expect([try await transfer.source.tree(), try await transfer.tree] == before)
    }

    /// Nothing is removed or overwritten for a copy. Also if the link was to replace something.
    @Test(arguments: [false, true])
    func aCopiedLinkThatIsThereIsDone(replaces: Bool) async throws {
        var transfer = try await Transfer(
            to: far, distrusted: false, tree: replaces ? ["file": .file(old)] : [:])
        transfer = try transfer.ofLink()
        transfer.performing.policy = .overwrite
        try await transfer.source.remove(path("from/file"))
        try await transfer.source.createSymlink(at: path("from/file"), target: "elsewhere")
        transfer.performing.destination = try stopping(
            after: replaces ? .rename : .createSymlink, at: "to/file", transfer.destination)
        await transfer.performing.stop()
        #expect(try await transfer.tree == ["file": .link("elsewhere")])

        transfer.performing = transfer.performing.recovered()
        transfer.performing.policy = .ask
        transfer.performing.destination = transfer.recorded
        let details = try await transfer.run()
        #expect(details.tempName == nil && details.warnings == [])
        #expect(transfer.recorded.calls(.createSymlink) == [] && transfer.recorded.calls(.rename) == [])
        #expect(try await transfer.tree == ["file": .link("elsewhere")])
    }

    @Test func aLinkWithAnotherTargetIsAskedAbout() async throws {
        let transfer = try await Transfer(to: far, tree: ["file": .link("other")]).ofLink()
        try await transfer.source.remove(path("from/file"))
        try await transfer.source.createSymlink(at: path("from/file"), target: "elsewhere")
        #expect(try await raised { try await transfer.run() }.askedKind == .fileExists)
        #expect(try await transfer.tree == ["file": .link("other")])
    }

    // MARK: Marker folders

    enum Place: String, CaseIterable, Sendable {
        case parentOfTarget = "to"
        case parentOfSource = "from"
        case replacedFolder = "to/entry"
    }

    enum Left: CaseIterable, Sendable { case marker, folderWithContent, file, similarName }

    @Test(arguments: Place.allCases, Left.allCases)
    func onlyTheItemsOwnMarkerGoes(_ place: Place, _ left: Left) async throws {
        for discards in [false, true] {
            let memory = try await fromAndTo()
            let isFolder = place == .replacedFolder
            if isFolder {
                try await memory.make(["from/entry": .directory, "to/entry": .directory])
            } else {
                try await memory.put(new, at: "from/entry", newTime)
            }
            var item = try Performing(
                isFolder ? .copy : .moveByRename, isFolder ? .directory : .file, from: (memory, "from/entry"),
                to: (memory, "to/entry"))
            let (job, id) = (item.item.item.jobID, item.item.item.id)
            let name = FolderMarker.name(for: job, item: left == .similarName ? id + 1 : id)
            let marker = "\(place.rawValue)/\(name.display)"
            try await memory.make([marker: left == .file ? .file(Data()) : .directory])
            if left == .folderWithContent { try await memory.put(foreign, at: "\(marker)/file") }

            if discards {
                if isFolder { item = item.decided(.directoryExists, .replaceFolder) }
                try await item.recovered().discard()
            } else if isFolder {
                // The folder is not touched before the answer, but the marker goes.
                #expect(try await raised { try await item.recovered().run() }.askedKind == .directoryExists)
            } else {
                try await item.recovered().run()
            }
            #expect((try await memory.tree()[marker] == nil) == (left == .marker), "discards: \(discards)")
            if left == .folderWithContent { #expect(try await memory.content("\(marker)/file") == foreign) }
        }
    }

    /// Of a move that copies, whose source is on another file system.
    @Test func theMarkerOfACopyingMoveGoes() async throws {
        let transfer = try await Transfer(isMove: true)
        let item = transfer.performing.item.item
        let marker = "to/\(FolderMarker.name(for: item.jobID, item: item.id).display)"
        try await transfer.destination.createDirectory(path(marker))
        try await transfer.run()
        #expect(try await transfer.tree == ["file": .file(new)])
    }

    @Test func aMarkerThatCannotBeRemovedDoesNotStopTheItem() async throws {
        var transfer = try await Transfer(isMove: true)
        let item = transfer.performing.item.item
        let marker = try path("to").appending(FolderMarker.name(for: item.jobID, item: item.id))
        try await transfer.destination.createDirectory(marker)
        var refusing = transfer.recorded
        refusing.before = { if $0.paths == [marker] { throw VFSError.permissionDenied(marker) } }
        transfer.performing.destination = refusing
        try await transfer.run()
        #expect(try await transfer.destination.content("to/file") == new)
    }
}

extension Transfer {
    /// The same with a symbolic link as the item.
    fileprivate func ofLink() throws -> Transfer {
        var result = self
        let item = performing.item
        result.performing = try Performing(
            .copy, .symlink, from: (recordedSource, "from/file"), to: (recorded, "to/file"))
        result.performing.item.removeSourceAfter = item.removeSourceAfter
        result.performing.item.apply(ItemDetails(item))
        result.performing.item.wasInterrupted = item.wasInterrupted
        result.performing.policy = performing.policy
        return result
    }
}
