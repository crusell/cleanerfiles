import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private typealias Operation = FaultyFileSystem.Operation

private let withoutAtomicRename = capabilities { $0.atomicRename = false }
private let publishingOnFinish = capabilities { $0.sinkPublishesAtomically = true }

/// Chunks and parts are small, so that a small file has several of both.
private let chunk = 16
private let new = bytes(3 * chunk + 5, seed: 1)
private let old = bytes(2 * chunk + 9, seed: 2)
private let longAgo = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)
/// What belongs to somebody else.
private let foreign = bytes(11, seed: 3)

extension InMemoryFileSystem {
    fileprivate func target(_ text: String) async throws -> String? {
        try await stat(path(text), followSymlinks: false).symlinkTarget
    }
}

/// `/from/file` to `/to/file`.
private func setup(_ source: any FileSystem, _ destination: any FileSystem) throws -> ItemCopySetup {
    ItemCopySetup(source: source, try path("from/file"), destination: destination, try path("to/file"))
}

/// The ways through a copy.
private struct Way: Sendable, CustomTestStringConvertible {
    var replaces = false
    var renamesAtomically = true
    var publishesOnFinish = false
    var isOneFileSystem = false
    var moves = false

    static let all: [Way] = {
        let both = [false, true]
        return both.flatMap { replaces in
            [(true, false), (false, false), (true, true)].flatMap { renames, publishes in
                both.flatMap { one in
                    both.map {
                        Way(
                            replaces: replaces, renamesAtomically: renames, publishesOnFinish: publishes,
                            isOneFileSystem: one, moves: $0)
                    }
                }
            }
        }
    }()

    var testDescription: String {
        [
            replaces ? "replace" : "new", moves ? "move" : "copy", isOneFileSystem ? "within one" : "streamed",
            publishesOnFinish ? "published on finish" : renamesAtomically ? "atomic rename" : "rename",
        ].joined(separator: ", ")
    }

    /// The old file steps aside under a `.cfmold` name.
    var usesOldName: Bool { replaces && !renamesAtomically && !publishesOnFinish }

    /// Such a move leaves its date behind, because only the date of the upload tells the copy from its source.
    var warnings: [String] { replaces && moves && publishesOnFinish ? ["attributesDropped"] : [] }

    /// A replacement is streamed where the sink publishes, because the contract of the other call says nothing of it.
    var isServerSide: Bool { isOneFileSystem && !(publishesOnFinish && replaces) }
}

private enum Side: Sendable, CaseIterable {
    case source, destination
}

/// A file system in memory for each side, or one for both, with the calls that a copy makes through faults.
private struct Case {
    typealias Faults = [FaultyFileSystem.Fault]

    let way: Way
    let source: InMemoryFileSystem
    let destination: InMemoryFileSystem
    let recordedSource: RecordingFileSystem
    let recordedDestination: RecordingFileSystem
    var setup: ItemCopySetup

    init(_ way: Way, _ side: Side = .source, _ faults: Faults = []) async throws {
        self.way = way
        let capabilities = capabilities {
            $0.atomicRename = way.renamesAtomically
            $0.sinkPublishesAtomically = way.publishesOnFinish
        }
        source = try await fromAndTo(.local, way.isOneFileSystem ? capabilities : .inMemoryDefault, partSize: chunk)
        try await source.put(new, at: "from/file")
        // A copy made now is then younger, and cannot be taken for its source.
        try await source.setAttributes(path("from/file"), AttributeChanges(modified: longAgo))
        destination = way.isOneFileSystem ? source : try await fromAndTo(far, capabilities, partSize: chunk)
        if way.replaces { try await destination.put(old, at: "to/file") }

        recordedSource = RecordingFileSystem(
            FaultyFileSystem(source, faults: way.isOneFileSystem || side == .source ? faults : []))
        recordedDestination =
            way.isOneFileSystem
            ? recordedSource
            : RecordingFileSystem(FaultyFileSystem(destination, faults: side == .destination ? faults : []))
        setup = try TransferEngineTests.setup(recordedSource, recordedDestination)
        setup.policy = way.replaces ? .overwrite : .ask
        setup.removesSource = way.moves
    }

    func recorded(_ side: Side) -> RecordingFileSystem { side == .source ? recordedSource : recordedDestination }

    func checkSuccess(_ details: ItemDetails, _ comment: Comment, warnings: [String]? = nil) async throws {
        #expect(try await destination.content("to/file") == new, comment)
        #expect(try await destination.names(in: "to") == ["file"], comment)
        #expect(try await source.content("from/file") == (way.moves ? nil : new), comment)
        #expect(details.tempName == nil, comment)
        #expect(details.step == (way.moves ? .copied : .none), comment)
        #expect(details.warnings == warnings ?? way.warnings, comment)
        checkStreams(comment)
    }

    func checkStreams(_ comment: Comment) {
        #expect(recordedSource.openStreams == 0, comment)
        #expect(recordedDestination.openStreams == 0, comment)
    }

    /// The complete old or the complete new file, and the source unless there is a copy of it.
    func checkNothingIsLost(_ comment: Comment) async throws {
        let final = try await destination.content("to/file")
        #expect(final == new || final == (way.replaces ? old : nil), comment)
        if !way.moves || final != new { #expect(try await source.content("from/file") == new, comment) }
        checkStreams(comment)
    }

    /// The item without the faults, from what was saved last.
    func withoutFaults() -> ItemCopySetup {
        var next = setup.again()
        next.source = source
        next.destination = destination
        return next
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_DataPathCopy {
    // MARK: Content

    private static let sizes: [Int] = [0, 1, 262_143, 262_144, 262_145, 10_485_763]

    @Test(arguments: sizes)
    func copiesEveryByte(size: Int) async throws {
        let (source, destination) = (try await fromAndTo(partSize: chunk), try await fromAndTo(far, partSize: chunk))
        let content = bytes(size, seed: 7)
        try await source.put(content, at: "from/file")
        let setup = try setup(source, destination)
        let details = try await setup.run()
        #expect(try await destination.content("to/file") == content)
        #expect(try await destination.names(in: "to") == ["file"])
        #expect(try await source.content("from/file") == content)
        #expect(setup.control.bytesDone == UInt64(size))
        #expect(details.sourceSnapshot?.size == UInt64(size))
        #expect(!details.wasServerSide)
    }

    @Test(arguments: Way.all)
    fileprivate func succeeds(_ way: Way) async throws {
        let copy = try await Case(way)
        let details = try await copy.setup.run(chunkSize: chunk)
        try await copy.checkSuccess(details, "without a fault")
        #expect(details.wasServerSide == way.isServerSide)
        #expect(copy.setup.control.bytesDone == UInt64(new.count))
        #expect(copy.recordedDestination.calls(.copyWithinFileSystem).count == (way.isServerSide ? 1 : 0))
        #expect(copy.recordedDestination.calls(.openWrite).count == (way.isServerSide ? 0 : 1))
    }

    @Test func aRefusedCopyWithinTheFileSystemIsStreamed() async throws {
        var copy = try await Case(Way(isOneFileSystem: true))
        var refusing = copy.recordedSource
        refusing.unsupported = [.copyWithinFileSystem]
        copy.setup.source = refusing
        copy.setup.destination = refusing
        let details = try await copy.setup.run(chunkSize: chunk)
        try await copy.checkSuccess(details, "streamed")
        #expect(!details.wasServerSide)
        #expect(refusing.calls(.copyWithinFileSystem).count == 1)
        #expect(refusing.calls(.openWrite).map(\.mode) == [.create])
        #expect(copy.setup.control.bytesDone == UInt64(new.count))
    }

    /// Such as FTP: the run has one session, which cannot read and write at the same time.
    @Test func aCopyWithinAConnectionThatDoesOneThingAtATimeIsRefused() async throws {
        let memory = try await fromAndTo(
            far,
            capabilities {
                $0.maxConcurrentOperations = 1
                $0.copyWithinFileSystem = false
            })
        try await memory.put(new, at: "from/file")
        let recorded = RecordingFileSystem(memory)
        await #expect(throws: VFSError.unsupported(operation: "copy within one connection")) {
            _ = try await setup(recorded, recorded).run()
        }
        #expect(recorded.calls(.openRead).isEmpty)
        #expect(try await memory.names(in: "to").isEmpty)
    }

    /// `LocalFS` reads a target that is no valid UTF-8 with replacement characters.
    @Test(arguments: [false, true])
    func aLinkWhoseTargetIsNoTextStays(moves: Bool) async throws {
        let source = try await fromAndTo()
        try await source.createSymlink(at: path("from/file"), target: "caf\u{FFFD}")
        let destination = try await fromAndTo(far)
        var setup = try setup(source, destination)
        setup.kind = .symlink
        setup.removesSource = moves
        await #expect(throws: VFSError.self) { _ = try await setup.run() }
        #expect(try await source.names(in: "from") == ["file"])
        #expect(try await destination.names(in: "to").isEmpty)
    }

    // MARK: Faults

    /// Fails each call and each chunk boundary of each way through a copy once. After each fault the item is run
    /// again, and in a second round it is discarded.
    @Test(arguments: Way.all)
    fileprivate func aFaultLeavesTheOldOrTheNewFile(_ way: Way) async throws {
        let clean = try await Case(way)
        _ = try await clean.setup.run(chunkSize: chunk)
        let sides = way.isOneFileSystem ? [Side.source] : Side.allCases
        let target = clean.recorded(way.isOneFileSystem ? .source : .destination)
        let removesBySource = way.moves && way.isOneFileSystem ? 1 : 0
        #expect(target.calls(.rename).count == (way.publishesOnFinish ? 0 : way.usesOldName ? 2 : 1))
        #expect(target.calls(.remove).count == (way.usesOldName ? 1 : 0) + removesBySource)

        var number = 0
        func inject(_ side: Side, _ what: String, _ fault: (VFSError) -> FaultyFileSystem.Fault) async throws {
            for isDiscarded in [false, true] {
                number += 1
                let error = VFSError.other(domain: "ItemCopyTests", code: number, message: "")
                let copy = try await Case(way, side, [fault(error)])
                try await check(copy, throws: error, isDiscarded: isDiscarded, "\(what) of \(side)")
            }
        }

        for side in sides {
            let calls = clean.recorded(side).calls
            for operation in Operation.allCases {
                let count = calls.count { $0.operation == operation }
                guard count > 0 else { continue }
                for call in 1...count {
                    if way.usesOldName, operation == .remove, call == 1, side == sides.last {
                        // The only fault that does not fail the item: the old file stays under its other name.
                        try await checkOldFileThatStays(way, side)
                        continue
                    }
                    try await inject(side, "\(operation) \(call)") { .failCall(operation, number: call, with: $0) }
                }
                let beyond = try await Case(
                    way, side, [.failCall(operation, number: count + 1, with: .protocolViolation(detail: "unused"))])
                let details = try await beyond.setup.run(chunkSize: chunk)
                try await beyond.checkSuccess(details, "\(operation) \(count + 1) of \(side)")
            }
        }
        guard !way.isServerSide else { return }
        for boundary in Array(stride(from: 0, to: new.count, by: chunk)) + [new.count] {
            try await inject(.source, "read at \(boundary)") { .failRead(afterBytes: UInt64(boundary), with: $0) }
        }
        // At the size it would never fire. `finish` fails there instead, as one of the calls.
        for boundary in stride(from: 0, to: new.count, by: chunk) {
            try await inject(sides[sides.count - 1], "write at \(boundary)") {
                .failWrite(afterBytes: UInt64(boundary), with: $0)
            }
        }
        #expect(clean.recorded(sides[sides.count - 1]).calls(.finish).count == 1)
    }

    private func check(_ copy: Case, throws error: VFSError, isDiscarded: Bool, _ what: String) async throws {
        let comment = Comment(rawValue: what)
        await #expect(throws: error, comment) { _ = try await copy.setup.run(chunkSize: chunk) }
        try await copy.checkNothingIsLost(comment)
        let next = copy.withoutFaults()
        if isDiscarded {
            let final = try await copy.destination.content("to/file")
            try await next.discard()
            #expect(try await copy.destination.content("to/file") == final, comment)
            #expect(try await copy.destination.names(in: "to") == (final == nil ? [] : ["file"]), comment)
            #expect(try await copy.destination.resumableWriteOffset(copy.setup.to) == nil, comment)
        } else {
            // Also after the sink had published: the journal had the step before.
            let details = try await next.run(chunkSize: chunk)
            // Without the warning of the first run, which is no longer true.
            try await copy.checkSuccess(details, comment)
        }
    }

    private func checkOldFileThatStays(_ way: Way, _ side: Side) async throws {
        let refused = VFSError.other(domain: "ItemCopyTests", code: 0, message: "")
        let copy = try await Case(way, side, [.failCall(.remove, number: 1, with: refused)])
        let details = try await copy.setup.run(chunkSize: chunk)
        #expect(details.warnings == ["replacedFileNotRemoved"])
        #expect(details.tempName == nil)
        #expect(try await copy.destination.content("to/file") == new)
        #expect(try await copy.destination.content("to/.file.cfmold") == old)
        #expect(try await copy.destination.names(in: "to") == [".file.cfmold", "file"])
        #expect(try await copy.source.content("from/file") == (way.moves ? nil : new))
    }

    @Test(arguments: [false, true])
    func aFailedReplacementThatCannotBeUndoneIsPutRightLater(isDiscarded: Bool) async throws {
        let second = VFSError.other(domain: "ItemCopyTests", code: 2, message: "")
        let third = VFSError.other(domain: "ItemCopyTests", code: 3, message: "")
        let copy = try await Case(
            Way(replaces: true, renamesAtomically: false), .destination,
            [.failCall(.rename, number: 2, with: second), .failCall(.rename, number: 3, with: third)])
        await #expect(throws: second) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(copy.recordedDestination.calls(.rename).count == 3)
        #expect(try await copy.destination.content("to/file") == nil)
        #expect(try await copy.destination.content("to/.file.cfmold") == old)
        #expect(copy.setup.saved.values.last?.step == .replacing)

        let next = copy.withoutFaults()
        if isDiscarded {
            try await next.discard()
            #expect(try await copy.destination.content("to/file") == old)
            #expect(try await copy.destination.names(in: "to") == ["file"])
        } else {
            try await copy.checkSuccess(try await next.run(chunkSize: chunk), "after both faults")
        }
    }

    /// Whether the server did it is not known, so the step must stay.
    @Test(arguments: [1, 2], [VFSError.connectionLost, .timedOut, .cancelled, .protocolViolation(detail: "")])
    func anUnclearRenameLeavesTheStep(number: Int, error: VFSError) async throws {
        let copy = try await Case(
            Way(replaces: true, renamesAtomically: false), .destination,
            [.failCall(.rename, number: number, with: error)])
        await #expect(throws: error) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(copy.setup.saved.values.last?.step == .replacing)
        try await copy.checkNothingIsLost("after the fault")
        try await copy.checkSuccess(try await copy.withoutFaults().run(chunkSize: chunk), "once more")
    }

    @Test func aFailedRenameThatWasUndoneForgetsTheStep() async throws {
        let refused = VFSError.permissionDenied(try path("to/file"))
        let copy = try await Case(
            Way(replaces: true, renamesAtomically: false), .destination,
            [.failCall(.rename, number: 2, with: refused)])
        await #expect(throws: refused) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(try await copy.destination.content("to/file") == old)
        #expect(try await copy.destination.names(in: "to") == [".file.cfmpart", "file"])
        #expect(copy.setup.saved.values.map(\.step) == [.none, .replacing, .none])
        #expect(copy.setup.saved.values.last?.tempName == copy.setup.to.components.last?.partName)
    }

    /// The new file is in its place, so the item goes on from there when the connection is back.
    @Test func aLostConnectionBeforeTheOldFileIsRemovedLeavesTheStep() async throws {
        let copy = try await Case(
            Way(replaces: true, renamesAtomically: false, moves: true), .destination,
            [.failCall(.remove, number: 1, with: .connectionLost)])
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(copy.setup.saved.values.last?.step == .replacing)
        #expect(try await copy.source.content("from/file") == new)
        try await copy.checkSuccess(try await copy.withoutFaults().run(chunkSize: chunk), "once more")
    }

    // MARK: Names

    @Test(arguments: [false, true], [false, true])
    func aSinkThatPublishesGetsNoTemporaryName(isOneFileSystem: Bool, replaces: Bool) async throws {
        let copy = try await Case(
            Way(replaces: replaces, publishesOnFinish: true, isOneFileSystem: isOneFileSystem))
        let details = try await copy.setup.run(chunkSize: chunk)
        #expect(details.tempName == nil)
        #expect(try await copy.destination.content("to/file") == new)
        #expect(try await copy.source.content("from/file") == new)
        let calls = copy.recordedDestination.calls
        let final = copy.setup.to
        let creating = calls.filter { [.openWrite, .copyWithinFileSystem].contains($0.operation) }
        #expect(creating.map(\.paths.last) == [final])
        #expect(creating[0].mode == (creating[0].operation == .openWrite ? (replaces ? .truncate : .create) : nil))
        #expect(calls.count { $0.operation == .rename } == 0)
        #expect(copy.setup.saved.values.allSatisfy { $0.tempName == nil })
        #expect(!calls.flatMap(\.paths).contains { $0.components.last?.display.contains(".cfm") == true })
    }

    @Test(arguments: [false, true])
    func theTemporaryNameIsSavedBeforeTheFileExists(isOneFileSystem: Bool) async throws {
        var copy = try await Case(Way(isOneFileSystem: isOneFileSystem))
        let existed = Recorder<Bool>()
        copy.setup.beforeSave = { [destination = copy.destination] details in
            guard details.tempName != nil else { return }
            existed.append(try await destination.content("to/.file.cfmpart") != nil)
        }
        _ = try await copy.setup.run(chunkSize: chunk)
        #expect(existed.values == [false])
        #expect(copy.setup.saved.values.first?.sourceSnapshot?.size == UInt64(new.count))
        #expect(copy.recordedDestination.calls(.openWrite).allSatisfy { $0.mode == .create })
    }

    /// The queue refuses to save for an item that has ended. Then nothing may be created.
    @Test(arguments: Way.all)
    fileprivate func nothingIsCreatedIfTheDetailsCannotBeSaved(_ way: Way) async throws {
        var copy = try await Case(way)
        copy.setup.beforeSave = { _ in throw CancellationError() }
        await #expect(throws: CancellationError.self) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(try await copy.destination.names(in: "to") == (way.replaces ? ["file"] : []))
        try await copy.checkNothingIsLost("not saved")
    }

    /// `isLate`: it appears after the item has looked for it.
    @Test(arguments: [false, true], [false, true])
    func aForeignPartialFileIsLeftAlone(isOneFileSystem: Bool, isLate: Bool) async throws {
        var copy = try await Case(Way(isOneFileSystem: isOneFileSystem))
        if isLate {
            var recorded = copy.recordedDestination
            recorded.before = { [destination = copy.destination] call in
                guard [.openWrite, .copyWithinFileSystem].contains(call.operation) else { return }
                try await destination.put(foreign, at: "to/.file.cfmpart")
            }
            copy.setup.destination = recorded
        } else {
            try await copy.destination.put(foreign, at: "to/.file.cfmpart")
        }
        let outcome = try await raised { try await copy.setup.run(chunkSize: chunk) }
        #expect(outcome.askedKind == .partialExists)
        #expect(outcome.askedName == ".file.cfmpart")
        #expect(copy.setup.item.tempName == nil)
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/.file.cfmpart") == foreign)
        #expect(try await copy.destination.names(in: "to") == [".file.cfmpart"])
    }

    /// The item is cancelled while it finds the file. The queue then saves nothing more, and discards the item with the
    /// details that it has.
    @Test func aForeignPartialFileSurvivesACancelAtTheWrongMoment() async throws {
        var copy = try await Case(Way())
        try await copy.destination.put(foreign, at: "to/.file.cfmpart")
        copy.setup.beforeSave = { [saved = copy.setup.saved] _ in
            if !saved.values.isEmpty { throw CancellationError() }
        }
        #expect(try await raised { try await copy.setup.run(chunkSize: chunk) }.askedKind == .partialExists)
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/.file.cfmpart") == foreign)
    }

    @Test func aForeignPartialFileOfALinkIsLeftAlone() async throws {
        let destination = try await fromAndTo(partSize: chunk)
        try await destination.createSymlink(at: path("from/file"), target: "elsewhere")
        try await destination.put(old, at: "to/file")
        try await destination.put(foreign, at: "to/.file.cfmpart")
        var setup = try setup(destination, destination)
        setup.kind = .symlink
        setup.policy = .overwrite
        #expect(try await raised { try await setup.run() }.askedName == ".file.cfmpart")
        #expect(try await destination.content("to/.file.cfmpart") == foreign)
        #expect(try await destination.content("to/file") == old)
    }

    @Test func aForeignOldFileIsLeftAlone() async throws {
        let copy = try await Case(Way(replaces: true, renamesAtomically: false))
        try await copy.destination.put(foreign, at: "to/.file.cfmold")
        let outcome = try await raised { try await copy.setup.run(chunkSize: chunk) }
        #expect(outcome.askedKind == .partialExists)
        #expect(outcome.askedName == ".file.cfmold")
        #expect(copy.setup.saved.values.allSatisfy { $0.step == .none })
        #expect(try await copy.destination.content("to/file") == old)
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/.file.cfmold") == foreign)
        #expect(try await copy.destination.names(in: "to") == [".file.cfmold", "file"])
    }

    @Test(arguments: [false, true])
    func theItemsOwnLeftoverIsReplaced(isOneFileSystem: Bool) async throws {
        var copy = try await Case(Way(isOneFileSystem: isOneFileSystem))
        try await copy.destination.put(foreign, at: "to/.file.cfmpart")
        copy.setup.details.tempName = copy.setup.to.components.last?.partName
        try await copy.checkSuccess(try await copy.setup.run(chunkSize: chunk), "after a leftover")
    }

    // MARK: What is refused

    @Test func aFileIsNotCopiedOntoItself() async throws {
        let recorded = RecordingFileSystem(try await fromAndTo(partSize: chunk))
        var setup = ItemCopySetup(
            source: recorded, try path("to/file"), destination: recorded, try path("to/file"))
        setup.policy = .overwrite
        #expect(try await raised { try await setup.run() } == .skip(warning: "sameFile"))
        #expect(recorded.calls.isEmpty)
        #expect(setup.saved.values.isEmpty)
    }

    @Test(arguments: [ConflictPolicy.ask, .skip, .keepBoth, .overwriteIfNewer])
    func anExistingFileIsReplacedOnlyByOverwrite(policy: ConflictPolicy) async throws {
        var copy = try await Case(Way(replaces: true))
        copy.setup.policy = policy
        let outcome = try await raised { try await copy.setup.run() }
        switch policy {
        // The source is older.
        case .skip, .overwriteIfNewer: #expect(outcome == .skip(warning: nil))
        case .keepBoth: #expect(outcome == .rename(to: try path("to/file 2")))
        default: #expect(outcome.askedKind == .fileExists)
        }
        #expect(copy.recordedSource.calls.map(\.operation) == [.stat])
        #expect(copy.recordedDestination.calls.allSatisfy { [.capabilities, .stat].contains($0.operation) })
        #expect(copy.setup.saved.values.isEmpty)
        #expect(try await copy.destination.names(in: "to") == ["file"])
        #expect(try await copy.destination.content("to/file") == old)
    }

    @Test func aDirectoryIsNotReplaced() async throws {
        var copy = try await Case(Way())
        copy.setup.policy = .overwrite
        try await copy.destination.createDirectory(copy.setup.to)
        #expect(try await raised { try await copy.setup.run() }.askedKind == .typeMismatch)
        #expect(try await copy.destination.names(in: "to") == ["file"])
    }

    @Test func aReadOnlyDestinationIsRefused() async throws {
        var copy = try await Case(Way())
        let recorded = RecordingFileSystem(copy.destination.view(capabilities: capabilities { $0.readOnly = true }))
        copy.setup.destination = recorded
        await #expect(throws: VFSError.readOnly) { _ = try await copy.setup.run() }
        #expect(recorded.calls.map(\.operation) == [.capabilities])
        #expect(recorded.calls.map(\.paths) == [[try path("to")]])
        #expect(copy.recordedSource.calls.isEmpty)
        #expect(copy.setup.saved.values.isEmpty)
    }

    @Test func aLinkIsSkippedWhereThereAreNone() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.createSymlink(at: path("from/file"), target: "elsewhere")
        let recorded = RecordingFileSystem(
            try await fromAndTo(far, capabilities { $0.symlinks = false }, partSize: chunk))
        var setup = try setup(source, recorded)
        setup.kind = .symlink
        #expect(try await raised { try await setup.run() } == .skip(warning: "symlinkSkipped"))
        #expect(recorded.calls.map(\.operation) == [.capabilities])
    }

    /// SFTPGo: the protocol has links, and only the request shows that the server makes none (protocols.md section 4.6).
    @Test(arguments: [false, true], [false, true])
    func aLinkIsSkippedWhereTheServerRefusesToMakeOne(replaces: Bool, removesSource: Bool) async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.createSymlink(at: path("from/file"), target: "elsewhere")
        let destination = try await fromAndTo(far, partSize: chunk)
        if replaces { try await destination.writeFile(path("to/file"), Data("old".utf8)) }
        var recorded = RecordingFileSystem(destination)
        recorded.unsupported = [.createSymlink]
        var setup = try setup(source, recorded)
        setup.kind = .symlink
        setup.policy = .overwrite
        setup.removesSource = removesSource
        #expect(try await raised { try await setup.run() } == .skip(warning: "symlinkSkipped"))
        #expect(recorded.calls(.createSymlink).count == 1)
        #expect(setup.item.tempName == nil)
        #expect(try await source.names(in: "from") == ["file"])
        #expect(try await destination.names(in: "to") == (replaces ? ["file"] : []))
        if replaces { #expect(try await destination.readAll(path("to/file")) == Data("old".utf8)) }
    }

    enum AfterLostCreate: CaseIterable, Sendable { case run, cancel }

    /// The server has made the temporary file, and the answer is lost. An empty one is ours: the next run goes on
    /// without a question, and a cancel removes it. What has content is not, because this item has written nothing.
    @Test(arguments: [VFSError.connectionLost, .timedOut, .cancelled], [false, true])
    func aTemporaryFileWhoseAnswerIsLostIsOursWhileItIsEmpty(error: VFSError, isFilledByOther: Bool) async throws {
        for next in AfterLostCreate.allCases {
            let (_, destination, first) = try await afterLostCreate(error)
            #expect(try await destination.names(in: "to") == [".file.cfmpart"])
            if isFilledByOther { try await destination.put(Data("other".utf8), at: "to/.file.cfmpart") }

            var second = first.again()
            second.destination = destination
            switch next {
            case .cancel:
                try await second.discard()
                #expect(try await destination.names(in: "to") == (isFilledByOther ? [".file.cfmpart"] : []))
            case .run where isFilledByOther:
                let question = try await raised { try await second.run() }
                #expect(question.askedKind == .partialExists)
                // Also after the question, a cancel leaves it alone.
                #expect(second.item.tempName == nil)
                try await second.discard()
            case .run:
                _ = try await second.run()
                #expect(try await destination.names(in: "to") == ["file"])
                #expect(try await destination.readAll(path("to/file")) == Data("new".utf8))
            }
            if isFilledByOther {
                #expect(try await destination.readAll(path("to/.file.cfmpart")) == Data("other".utf8))
            }
        }
    }

    /// Where the size is not known, nobody can tell.
    @Test func aTemporaryFileOfUnknownSizeIsAskedAbout() async throws {
        let (_, destination, first) = try await afterLostCreate(.connectionLost)

        var unsized = RecordingFileSystem(destination)
        unsized.stated = { _, entry in
            Entry(
                name: entry.name, kind: entry.kind, size: nil, modified: entry.modified, isHidden: entry.isHidden,
                backendSpecific: entry.backendSpecific)
        }
        var second = first.again()
        second.destination = unsized
        let question = try await raised { try await second.run() }
        #expect(question.askedKind == .partialExists)
        #expect(try await destination.names(in: "to") == [".file.cfmpart"])
    }

    /// Nothing says any more which version of the source the lister has seen, so what somebody else has put under the
    /// final name is not continued: its first part can be that of an older version.
    @Test func aLostCreateContinuesNoFileOfSomebodyElse() async throws {
        let (_, destination, first) = try await afterLostCreate(.connectionLost)
        try await destination.put(Data("ol".utf8), at: "to/file")
        var second = first.again()
        second.destination = destination
        second.policy = .resume
        let question = try await raised { try await second.run() }
        #expect(question.askedKind == .fileExists)
        #expect(try await destination.content("to/file") == Data("ol".utf8))
    }

    /// The server had not made the file, or it is empty. Another Mac makes one of the same name and writes to it while the
    /// next run is on its way to the removal.
    @Test(arguments: [false, true])
    func aFileThatComesDuringTheNextRunIsNotRemoved(wasMade: Bool) async throws {
        let (_, destination, first) = try await afterLostCreate(.connectionLost)
        if !wasMade { try await destination.remove(path("to/.file.cfmpart"), isDirectory: false) }
        // At the first call for the final name, which comes after the first look at the temporary one.
        let puts = Recorder<Void>()
        let final = try path("to/file")
        var late = RecordingFileSystem(destination)
        late.before = { call in
            guard call.operation == .stat, call.paths.first == final, puts.values.isEmpty else { return }
            puts.append(())
            try await destination.put(Data("other".utf8), at: "to/.file.cfmpart")
        }
        var second = first.again()
        second.destination = late
        // The policy `ask` would ask about it anyway.
        second.policy = .overwrite
        _ = try? await second.run()
        #expect(puts.values.count == 1)
        #expect(try await destination.content("to/.file.cfmpart") == Data("other".utf8))
        try await second.discard()
        #expect(try await destination.content("to/.file.cfmpart") == Data("other".utf8))
    }

    /// The next run ends before it gets to the file, with an error that is no interruption. It still knows.
    @Test func anotherFailureDoesNotMakeTheTemporaryFileOurs() async throws {
        let (source, destination, first) = try await afterLostCreate(.connectionLost)

        var unreadable = RecordingFileSystem(source)
        let refusal = VFSError.permissionDenied(first.from)
        unreadable.before = { if $0.operation == .openRead { throw refusal } }
        var second = first.again()
        second.source = unreadable
        second.destination = destination
        await #expect(throws: refusal) { _ = try await second.run() }
        try await destination.put(Data("other".utf8), at: "to/.file.cfmpart")
        try await second.again().discard()
        #expect(try await destination.content("to/.file.cfmpart") == Data("other".utf8))
    }

    /// Any other error says that the file was not made.
    @Test func aRefusedCreateForgetsTheTemporaryName() async throws {
        let source = try await fromAndTo(partSize: chunk)
        try await source.writeFile(path("from/file"), Data("new".utf8))
        let refusal = VFSError.permissionDenied(try path("to/file"))
        let first = try await setup(source, losing(refusal, of: fromAndTo(far, partSize: chunk)))
        await #expect(throws: refusal) { _ = try await first.run() }
        #expect(first.item.tempName == nil)
    }

    /// `first` has made its temporary file and got `error` for an answer.
    private func afterLostCreate(
        _ error: VFSError
    ) async throws -> (source: InMemoryFileSystem, destination: InMemoryFileSystem, first: ItemCopySetup) {
        let source = try await fromAndTo(partSize: chunk)
        try await source.writeFile(path("from/file"), Data("new".utf8))
        let destination = try await fromAndTo(far, partSize: chunk)
        let first = try setup(source, losing(error, of: destination))
        await #expect(throws: error) { _ = try await first.run() }
        return (source, destination, first)
    }

    /// Makes the file that is to be written, and answers with `error`.
    private func losing(_ error: VFSError, of destination: InMemoryFileSystem) -> RecordingFileSystem {
        var lossy = RecordingFileSystem(destination)
        lossy.before = { call in
            guard call.operation == .openWrite, let target = call.paths.first else { return }
            try await destination.writeFile(target, Data())
            throw error
        }
        return lossy
    }

    @Test(arguments: [(64 << 20, true), (64 << 20 - 1, false)] as [(UInt64, Bool)])
    func aLargeFileNeedsSpaceBeforeItIsWritten(size: UInt64, isChecked: Bool) async throws {
        let source = SyntheticFileSystem(files: [FileName(raw: Data("big".utf8)): size], seed: 1)
        let destination = try await fromAndTo(far, partSize: chunk)
        var recorded = RecordingFileSystem(destination)
        recorded.freeSpace = size - 1
        // The one that is not checked must not be copied for this test.
        recorded.unsupported = [.openWrite]
        let setup = ItemCopySetup(source: source, try path("big"), destination: recorded, try path("to/big"))
        let error = isChecked ? VFSError.insufficientSpace : .unsupported(operation: "openWrite")
        await #expect(throws: error) { _ = try await setup.run() }
        #expect(recorded.calls(.freeSpace).map(\.paths) == (isChecked ? [[try path("to")]] : []))
        #expect(recorded.calls(.openWrite).count == (isChecked ? 0 : 1))
        #expect(setup.item.tempName == nil)
        #expect(try await destination.names(in: "to").isEmpty)
    }

    /// Exactly enough is enough, and a server that cannot say how much there is is not asked.
    @Test(arguments: [false, true])
    func aLargeFileWithSpaceIsWritten(isKnown: Bool) async throws {
        let size: UInt64 = 64 << 20
        let source = SyntheticFileSystem(files: [FileName(raw: Data("big".utf8)): size], seed: 1)
        var recorded = RecordingFileSystem(
            try await fromAndTo(far, capabilities { $0.freeSpace = isKnown }, partSize: chunk))
        recorded.freeSpace = isKnown ? size : 0
        recorded.unsupported = [.openWrite]
        let setup = ItemCopySetup(source: source, try path("big"), destination: recorded, try path("to/big"))
        await #expect(throws: VFSError.unsupported(operation: "openWrite")) { _ = try await setup.run() }
        #expect(recorded.calls(.freeSpace).count == (isKnown ? 1 : 0))
    }

    // MARK: Look-ups

    @Test func theErrorOfTheDestinationWinsOverThatOfTheSource() async throws {
        var copy = try await Case(Way())
        let (from, to) = (copy.setup.from, copy.setup.to)
        var source = copy.recordedSource
        source.before = {
            if $0.operation == .stat, $0.paths == [from] { throw VFSError.permissionDenied(from) }
        }
        var destination = copy.recordedDestination
        destination.before = { if $0.operation == .stat, $0.paths == [to] { throw VFSError.connectionLost } }
        copy.setup.source = source
        copy.setup.destination = destination
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.setup.run() }
        #expect(copy.setup.saved.values.isEmpty)
    }

    /// Whether the temporary name is looked at, and for which data, is known only from the other two answers.
    @Test func theTemporaryNameIsLookedAtAfterTheFinalNameAndTheSource() async throws {
        var copy = try await Case(Way())
        copy.setup.policy = .resume
        let (atSource, atDestination) = (Gate(), Gate())
        let answered = Watched(0)
        let answeredBefore = Recorder<Int>()
        let (from, to) = (copy.setup.from, copy.setup.to)
        let temporary = try path("to/.file.cfmpart")
        var source = copy.recordedSource
        source.before = {
            guard $0.operation == .stat, $0.paths == [from] else { return }
            await atSource.pass()
            answered.update { $0 += 1 }
        }
        var destination = copy.recordedDestination
        destination.before = {
            guard $0.operation == .stat else { return }
            if $0.paths == [to] {
                await atDestination.pass()
                answered.update { $0 += 1 }
            } else if $0.paths == [temporary] {
                answeredBefore.append(answered.value)
            }
        }
        copy.setup.source = source
        copy.setup.destination = destination
        let running = Task { [setup = copy.setup] in try await setup.run(chunkSize: chunk) }
        await atDestination.reached()
        atDestination.open()
        // Time in which a look that does not wait for the source would be made.
        try await Task.sleep(for: .milliseconds(100))
        #expect(answeredBefore.values.isEmpty)
        atSource.open()
        _ = try await running.value
        #expect(answeredBefore.values.first == 2)
    }

    // MARK: Links

    @Test(arguments: [false, true], [false, true])
    func aLinkIsCopiedAsALink(replacesALink: Bool, moves: Bool) async throws {
        let (source, destination) = (
            try await fromAndTo(partSize: chunk), try await fromAndTo(far, withoutAtomicRename, partSize: chunk)
        )
        try await source.createSymlink(at: path("from/file"), target: "../no/such place")
        let recorded = RecordingFileSystem(destination)
        var setup = try setup(source, recorded)
        setup.kind = .symlink
        setup.removesSource = moves
        if replacesALink {
            setup.policy = .overwrite
            try await destination.put(foreign, at: "to/other")
            try await destination.createSymlink(at: path("to/file"), target: "other")
        }
        let details = try await setup.run()
        #expect(try await destination.target("to/file") == "../no/such place")
        #expect(try await destination.names(in: "to") == (replacesALink ? ["file", "other"] : ["file"]))
        if replacesALink { #expect(try await destination.content("to/other") == foreign) }
        #expect(
            recorded.calls(.createSymlink).map(\.paths) == [[try path(replacesALink ? "to/.file.cfmpart" : "to/file")]])
        #expect(try await source.names(in: "from") == (moves ? [] : ["file"]))
        #expect(details.tempName == nil)
        #expect(setup.control.bytesDone == 0)
    }

    @Test(arguments: [false, true])
    func aFileReplacesALinkAndNotItsTarget(renamesAtomically: Bool) async throws {
        var copy = try await Case(Way(renamesAtomically: renamesAtomically))
        copy.setup.policy = .overwrite
        try await copy.destination.put(foreign, at: "to/other")
        try await copy.destination.createSymlink(at: copy.setup.to, target: "other")
        _ = try await copy.setup.run(chunkSize: chunk)
        #expect(try await copy.destination.target("to/file") == nil)
        #expect(try await copy.destination.content("to/file") == new)
        #expect(try await copy.destination.content("to/other") == foreign)
        #expect(try await copy.destination.names(in: "to") == ["file", "other"])
    }

    /// Opening the final name to replace it would follow the link.
    @Test(arguments: [false, true], [false, true])
    func aLinkIsNotReplacedWhereTheSinkPublishes(isOneFileSystem: Bool, copiesWithin: Bool) async throws {
        let publishing = capabilities {
            $0.sinkPublishesAtomically = true
            $0.copyWithinFileSystem = copiesWithin
        }
        let destination = try await fromAndTo(far, publishing, partSize: chunk)
        let source = isOneFileSystem ? destination : try await fromAndTo(partSize: chunk)
        try await source.put(new, at: "from/file")
        try await destination.put(foreign, at: "to/other")
        try await destination.createSymlink(at: path("to/file"), target: "other")
        let recorded = RecordingFileSystem(destination)
        var setup = try setup(isOneFileSystem ? recorded : source, recorded)
        setup.policy = .overwrite
        await #expect(throws: VFSError.alreadyExists(setup.to)) { _ = try await setup.run(chunkSize: chunk) }
        #expect(recorded.calls.map(\.operation) == [.capabilities, .stat] + (isOneFileSystem ? [.stat] : []))
        #expect(try await destination.target("to/file") == "other")
        #expect(try await destination.content("to/other") == foreign)
    }

    @Test func aLinkDoesNotReplaceAFileWhereTheSinkPublishes() async throws {
        let (source, destination) = (
            try await fromAndTo(partSize: chunk), try await fromAndTo(far, publishingOnFinish, partSize: chunk)
        )
        try await source.createSymlink(at: path("from/file"), target: "elsewhere")
        try await destination.put(old, at: "to/file")
        let recorded = RecordingFileSystem(destination)
        var setup = try setup(source, recorded)
        setup.kind = .symlink
        setup.policy = .overwrite
        setup.removesSource = true
        await #expect(throws: VFSError.alreadyExists(setup.to)) { _ = try await setup.run() }
        #expect(recorded.calls.map(\.operation) == [.capabilities, .stat])
        #expect(try await destination.content("to/file") == old)
        #expect(try await source.target("from/file") == "elsewhere")
    }

    /// Reading it would copy what the link points to.
    @Test func aFileThatHasBecomeALinkIsNotCopied() async throws {
        let copy = try await Case(Way())
        try await copy.source.rename(copy.setup.from, to: path("from/other"), overwrite: false)
        try await copy.source.createSymlink(at: copy.setup.from, target: "other")
        await #expect(throws: VFSError.self) { _ = try await copy.setup.run() }
        #expect(copy.recordedSource.calls(.openRead).isEmpty)
        #expect(try await copy.destination.names(in: "to").isEmpty)
    }

    // MARK: Moves

    @Test func aSourceChangedDuringTheMoveStays() async throws {
        let copy = try await Case(Way(moves: true))
        var setup = copy.setup
        setup.source = FaultyFileSystem(
            copy.source,
            faults: [
                .hook(.read, atBytes: UInt64(chunk)) { [source = copy.source] in
                    // The same size: only the date tells.
                    try? await source.put(bytes(new.count, seed: 9), at: "from/file")
                }
            ])
        let error = await #expect(throws: VFSError.self) { _ = try await setup.run(chunkSize: chunk) }
        #expect(error?.domain == "TransferEngine")
        #expect(try await copy.source.content("from/file") == bytes(new.count, seed: 9))
        #expect(try await copy.destination.content("to/file") == new)
        // The copy is not that of this source, so the next run judges it like any other file.
        #expect(setup.saved.values.last?.step == TransferItem.Step.none)
        #expect(setup.saved.values.last?.warnings == ["sourceNotRemoved"])
        // It says so once.
        let next = setup.again()
        #expect(try await raised { try await next.run() }.askedKind == .fileExists)
        #expect(next.item.item.warnings == ["sourceNotRemoved"])
        #expect(try await copy.source.content("from/file") == bytes(new.count, seed: 9))
        #expect(try await copy.destination.content("to/file") == new)
    }

    /// The user has agreed to replace the old file, not what takes the place of the copy later.
    @Test func aDecisionToReplaceEndsWithTheCopyOfAMove() async throws {
        let copy = try await Case(
            Way(replaces: true, moves: true), .source, [.failCall(.remove, number: 1, with: .connectionLost)])
        var setup = copy.setup
        setup.policy = .ask
        setup.details.conflict = JobItem.ItemConflict(kind: .fileExists, decision: .replace)
        await #expect(throws: VFSError.connectionLost) { _ = try await setup.run(chunkSize: chunk) }
        #expect(setup.item.step == .copied)
        #expect(try await copy.destination.content("to/file") == new)
        try await copy.destination.put(foreign, at: "to/file")

        setup = setup.again()
        let error = await #expect(throws: VFSError.self) { _ = try await setup.run(chunkSize: chunk) }
        #expect(error?.domain == "TransferEngine")
        let next = setup.again()
        #expect(try await raised { try await next.run(chunkSize: chunk) }.askedKind == .fileExists)
        #expect(try await copy.source.content("from/file") == new)
        #expect(try await copy.destination.content("to/file") == foreign)
    }

    /// `size` is nil if the server does not say it.
    @Test(arguments: Way.all.filter(\.moves), [7, nil] as [UInt64?])
    fileprivate func aCopyOfAnotherSizeKeepsTheSource(_ way: Way, size: UInt64?) async throws {
        var copy = try await Case(way)
        var recorded = copy.recordedDestination
        recorded.stated = { [from = copy.setup.from] path, entry in
            path == from
                ? entry : Entry(name: entry.name, kind: .file, size: size, isHidden: false, backendSpecific: [:])
        }
        copy.setup.destination = recorded
        if way.isOneFileSystem { copy.setup.source = recorded }
        let error = await #expect(throws: VFSError.self) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(error?.domain == "TransferEngine")
        #expect(try await copy.source.content("from/file") == new)
        // Where the sink publishes, the file has its name already. One with the wrong size does not keep it.
        let final = way.publishesOnFinish ? (size == nil ? new : nil) : way.replaces ? old : nil
        #expect(try await copy.destination.content("to/file") == final)
        // One with the wrong size is of no use.
        let part = way.publishesOnFinish || size != nil ? nil : new
        #expect(try await copy.destination.content("to/.file.cfmpart") == part)
        #expect((copy.setup.item.tempName == nil) == (part == nil))
    }

    @Test func aSourceThatCannotBeRemovedStaysAndIsReported() async throws {
        var copy = try await Case(Way(moves: true))
        var recorded = copy.recordedSource
        recorded.unsupported = [.remove]
        copy.setup.source = recorded
        await #expect(throws: VFSError.unsupported(operation: "remove")) {
            _ = try await copy.setup.run(chunkSize: chunk)
        }
        #expect(copy.setup.saved.values.last?.warnings == ["sourceNotRemoved"])
        #expect(copy.setup.saved.values.last?.step == .copied)
        try await copy.checkSuccess(try await copy.withoutFaults().run(), "once it can be removed")
    }

    @Test func aLostConnectionIsNoWarning() async throws {
        let copy = try await Case(Way(moves: true), .source, [.failCall(.remove, number: 1, with: .connectionLost)])
        await #expect(throws: VFSError.connectionLost) { _ = try await copy.setup.run(chunkSize: chunk) }
        #expect(copy.setup.saved.values.last?.step == .copied)
        #expect(copy.setup.saved.values.last?.warnings == [])
    }

    @Test func aCopiedItemOnlyRemovesItsSource() async throws {
        var copy = try await Case(Way(replaces: true, moves: true))
        try await copy.destination.put(new, at: "to/file")
        let entry = try await copy.source.stat(copy.setup.from, followSymlinks: false)
        copy.setup.details.step = .copied
        copy.setup.details.sourceSnapshot = Snapshot(size: entry.size, modified: entry.modified, etag: nil)
        try await copy.checkSuccess(try await copy.setup.run(), "copied before")
        #expect(copy.recordedSource.calls.map(\.operation) == [.stat, .remove])
        #expect(copy.recordedDestination.calls.map(\.operation) == [.stat])
        // Once more, as after a crash before the end was saved.
        try await copy.checkSuccess(try await copy.setup.again().run(), "removed before")
    }

    @Test(arguments: [nil, old])
    func aCopiedItemKeepsItsSourceIfTheCopyIsNotThere(final: Data?) async throws {
        var copy = try await Case(Way(moves: true))
        if let final { try await copy.destination.put(final, at: "to/file") }
        let entry = try await copy.source.stat(copy.setup.from, followSymlinks: false)
        copy.setup.details.step = .copied
        copy.setup.details.sourceSnapshot = Snapshot(size: entry.size, modified: entry.modified, etag: nil)
        await #expect(throws: VFSError.self) { _ = try await copy.setup.run() }
        #expect(try await copy.source.content("from/file") == new)
        #expect(try await copy.destination.content("to/file") == final)
    }

    /// Two connections to one server can show the same folder. Its file must not be replaced by itself and removed.
    @Test(arguments: [(true, false), (false, false), (true, true)])
    func theOnlyCopyIsKeptWhenBothSidesAreOneFolder(renamesAtomically: Bool, publishesOnFinish: Bool) async throws {
        let server = try await fromAndTo(
            .local,
            capabilities {
                $0.atomicRename = renamesAtomically
                $0.sinkPublishesAtomically = publishesOnFinish
            }, partSize: chunk)
        try await server.put(new, at: "to/file")
        let file = try path("to/file")
        var setup = ItemCopySetup(
            source: RecordingFileSystem(server, id: .connection(UUID())), file,
            destination: RecordingFileSystem(server, id: .connection(UUID())), file)
        setup.policy = .overwrite
        setup.removesSource = true
        if publishesOnFinish {
            // Size and date say only that they can be one file.
            await #expect(throws: VFSError.alreadyExists(file)) { _ = try await setup.run(chunkSize: chunk) }
        } else {
            #expect(try await raised { try await setup.run(chunkSize: chunk) } == .skip(warning: "sameFile"))
        }
        #expect(setup.item.tempName == nil)
        #expect(try await server.content("to/file") == new)
        #expect(try await server.names(in: "to") == ["file"])
    }

    /// Two mount points of one network folder are both local, and the copy keeps the date.
    @Test(arguments: [true, false])
    func theOnlyCopyIsKeptWhenOneFileSystemShowsAFolderTwice(copiesWithin: Bool) async throws {
        let server = InMemoryFileSystem(
            id: .local, capabilities: capabilities { $0.copyWithinFileSystem = copiesWithin }, partSize: chunk)
        try await server.createDirectory(path("from"))
        try await server.createSymlink(at: path("to"), target: "from")
        try await server.put(new, at: "from/file")
        var setup = try setup(server, server)
        setup.policy = .overwrite
        setup.removesSource = true
        #expect(try await raised { try await setup.run(chunkSize: chunk) } == .skip(warning: "sameFile"))
        #expect(setup.item.tempName == nil)
        #expect(try await server.content("from/file") == new)
        #expect(try await server.names(in: "from") == ["file"])
    }

    /// Where the sink publishes there is no temporary name to see, so the size and the date have to tell.
    @Test(
        arguments: [
            (new.count, 0, .second, true, false), (new.count, 1, .second, true, false),
            (new.count, 59, .minute, true, false), (new.count, 7200, .second, false, false),
            (new.count, nil, .second, true, false), (new.count, 2, .second, true, true),
            (new.count - 1, 0, .second, true, true),
        ] as [(Int, Int64?, Timestamp.Precision, Bool, Bool)])
    func aMoveDoesNotReplaceWhatCanBeItsSource(
        size: Int, secondsLater: Int64?, precision: Timestamp.Precision, zoneKnown: Bool, isReplaced: Bool
    ) async throws {
        var copy = try await Case(Way(replaces: true, publishesOnFinish: true, moves: true))
        var recorded = copy.recordedDestination
        recorded.stated = { _, entry in
            // The one that is there before the copy.
            guard entry.size == UInt64(old.count) else { return entry }
            let modified = secondsLater.map {
                Timestamp(seconds: longAgo.seconds + $0, nanoseconds: 0, precision: precision, zoneKnown: zoneKnown)
            }
            return Entry(
                name: entry.name, kind: .file, size: UInt64(size), modified: modified, isHidden: false,
                backendSpecific: [:])
        }
        copy.setup.destination = recorded
        if isReplaced {
            try await copy.checkSuccess(try await copy.setup.run(chunkSize: chunk), "another file")
        } else {
            await #expect(throws: VFSError.alreadyExists(copy.setup.to)) {
                _ = try await copy.setup.run(chunkSize: chunk)
            }
            #expect(recorded.calls(.openWrite).isEmpty)
            #expect(try await copy.source.content("from/file") == new)
            #expect(try await copy.destination.content("to/file") == old)
        }
    }

    // MARK: Interrupted replacements

    /// Which of `.cfmold`, the final name and `.cfmpart` exist.
    struct Remains: Sendable, CustomTestStringConvertible {
        let old: Bool
        let final: Bool
        let part: Bool

        static let all = [false, true].flatMap { old in
            [false, true].flatMap { final in [false, true].map { Remains(old: old, final: final, part: $0) } }
        }

        var testDescription: String { "old \(old), final \(final), part \(part)" }

        /// Somebody has made a new file under the final name.
        var isUnclear: Bool { old && final && part }
        var isPublished: Bool { final && !part }
    }

    private static let finalContent = bytes(23, seed: 4)
    private static let partContent = bytes(29, seed: 5)

    private func interrupted(_ remains: Remains, moves: Bool = false) async throws -> Case {
        var copy = try await Case(Way(renamesAtomically: false, moves: moves))
        copy.setup.policy = .overwrite
        if remains.old { try await copy.destination.put(old, at: "to/.file.cfmold") }
        if remains.final { try await copy.destination.put(Self.finalContent, at: "to/file") }
        if remains.part { try await copy.destination.put(Self.partContent, at: "to/.file.cfmpart") }
        copy.setup.details.step = .replacing
        copy.setup.details.tempName = copy.setup.to.components.last?.partName
        return copy
    }

    private func checkUnchanged(_ copy: Case) async throws {
        #expect(try await copy.destination.content("to/.file.cfmold") == old)
        #expect(try await copy.destination.content("to/file") == Self.finalContent)
        #expect(try await copy.destination.content("to/.file.cfmpart") == Self.partContent)
    }

    @Test(arguments: Remains.all)
    func anInterruptedReplacementIsSettledByTheNextRun(_ remains: Remains) async throws {
        var copy = try await interrupted(remains)
        let partsAtSave = Recorder<Bool>()
        copy.setup.beforeSave = { [destination = copy.destination] _ in
            partsAtSave.append(try await destination.content("to/.file.cfmpart") != nil)
        }
        if remains.isUnclear {
            await #expect(throws: VFSError.alreadyExists(copy.setup.to)) { _ = try await copy.setup.run() }
            return try await checkUnchanged(copy)
        }
        let details = try await copy.setup.run(chunkSize: chunk)
        #expect(try await copy.destination.content("to/file") == (remains.isPublished ? Self.finalContent : new))
        #expect(try await copy.destination.names(in: "to") == ["file"])
        #expect(details.step == .none)
        #expect(details.tempName == nil)
        #expect(copy.recordedSource.calls(.openRead).isEmpty == remains.isPublished)
        if remains.old, !remains.final {
            // The old file is back before anything else happens.
            #expect(
                copy.recordedDestination.calls(.rename).first?.paths == [try path("to/.file.cfmold"), copy.setup.to])
        }
        if !remains.isPublished {
            // The old step goes before the temporary file: together with a missing one it would say that the old file
            // is the new one.
            #expect(copy.setup.saved.values.first?.step == TransferItem.Step.none)
            #expect(partsAtSave.values.first == remains.part)
        }
    }

    @Test(arguments: Remains.all)
    func anInterruptedReplacementIsSettledByDiscard(_ remains: Remains) async throws {
        let copy = try await interrupted(remains)
        if remains.isUnclear {
            await #expect(throws: VFSError.alreadyExists(copy.setup.to)) { try await copy.setup.discard() }
            return try await checkUnchanged(copy)
        }
        try await copy.setup.discard()
        let final = remains.final ? Self.finalContent : remains.old ? old : nil
        #expect(try await copy.destination.content("to/file") == final)
        #expect(try await copy.destination.names(in: "to") == (final == nil ? [] : ["file"]))
    }

    @Test func aMoveThatWasPublishedRemovesItsSource() async throws {
        var copy = try await interrupted(Remains(old: true, final: false, part: false), moves: true)
        try await copy.destination.put(new, at: "to/file")
        let entry = try await copy.source.stat(copy.setup.from, followSymlinks: false)
        copy.setup.details.sourceSnapshot = Snapshot(size: entry.size, modified: entry.modified, etag: nil)
        try await copy.checkSuccess(try await copy.setup.run(), "published before")
        #expect(copy.recordedSource.calls(.openRead).isEmpty)
    }

    // MARK: Stops

    /// `boundary` is a number of bytes written. At the size only the last step is left.
    @Test(arguments: Way.all.filter { !$0.isServerSide }, [0, chunk, new.count])
    fileprivate func aCancelledItemLeavesNothing(_ way: Way, boundary: Int) async throws {
        let copy = try await stopped(way, .cancel, atBytes: boundary)
        await #expect(throws: CancellationError.self) { _ = try await copy.setup.run(chunkSize: chunk) }
        try await checkDiscard(copy)
    }

    @Test(arguments: Way.all.filter { !$0.isServerSide })
    fileprivate func aPausedItemKeepsItsPartialFileUntilItIsDiscarded(_ way: Way) async throws {
        let copy = try await stopped(way, .pause, atBytes: chunk)
        await #expect(throws: CancellationError.self) { _ = try await copy.setup.run(chunkSize: chunk) }
        if way.publishesOnFinish {
            #expect(try await copy.destination.resumableWriteOffset(copy.setup.to) == UInt64(chunk))
        } else {
            #expect(try await copy.destination.content("to/.file.cfmpart") == new.prefix(chunk))
        }
        #expect(copy.setup.control.bytesDone == UInt64(chunk))
        try await checkDiscard(copy)
    }

    @Test(arguments: Way.all.filter { !$0.isServerSide })
    fileprivate func aPauseDoesNotStopTheLastStep(_ way: Way) async throws {
        let copy = try await stopped(way, .pause, atBytes: new.count)
        try await copy.checkSuccess(try await copy.setup.run(chunkSize: chunk), "paused after the last byte")
    }

    private func stopped(_ way: Way, _ stop: RunControl.Stop, atBytes boundary: Int) async throws -> Case {
        let control = RunControl(speedLimit: nil)
        var copy = try await Case(
            way, .destination, [.hook(.write, atBytes: UInt64(boundary)) { control.request(stop) }])
        copy.setup.control = control
        return copy
    }

    private func checkDiscard(_ copy: Case) async throws {
        try await copy.checkNothingIsLost("stopped")
        let final = copy.way.replaces ? old : nil
        try await copy.setup.discard()
        #expect(try await copy.destination.content("to/file") == final)
        #expect(try await copy.destination.names(in: "to") == (final == nil ? [] : ["file"]))
        #expect(try await copy.destination.resumableWriteOffset(copy.setup.to) == nil)
        #expect(try await copy.source.content("from/file") == new)
    }

    /// `copyfile` reports from a thread of its own, and cannot continue once it has returned.
    @Test(arguments: [false, true])
    func aCopyWithinTheFileSystemHoldsWhilePaused(isCancelled: Bool) async throws {
        enum Phase { case running, held, ended }
        let phase = Watched(Phase.running)
        var copy = try await Case(Way(isOneFileSystem: true))
        var recorded = copy.recordedSource
        recorded.reports = [UInt64(chunk), UInt64(2 * chunk)]
        copy.setup.source = recorded
        copy.setup.destination = recorded
        let control = RunControl(speedLimit: nil, onHold: { phase.update { $0 = .held } })
        copy.setup.control = control
        control.request(.pause)
        let task = Task { [setup = copy.setup] in
            defer { phase.update { $0 = .ended } }
            return try await setup.run(chunkSize: chunk)
        }
        await phase.wait { $0 != .running }
        #expect(phase.value == .held)
        #expect(control.isHolding)
        // As far as the copy has come.
        #expect(control.bytesDone == UInt64(chunk))

        if isCancelled {
            control.request(.cancel)
            task.cancel()
            await #expect(throws: CancellationError.self) { _ = try await task.value }
            try await checkDiscard(copy)
        } else {
            control.resume()
            try await copy.checkSuccess(try await task.value, "resumed")
            #expect(control.bytesDone == UInt64(new.count))
        }
    }

    /// An empty file has no chunk boundary at which a cancel could be noticed.
    @Test(arguments: [false, true])
    func aCancelledEmptyFileIsNotPublished(publishesOnFinish: Bool) async throws {
        let copy = try await Case(Way(publishesOnFinish: publishesOnFinish))
        try await copy.source.put(Data(), at: "from/file")
        copy.setup.control.request(.cancel)
        await #expect(throws: CancellationError.self) { _ = try await copy.setup.run() }
        #expect(try await copy.destination.content("to/file") == nil)
    }

    /// Between the two renames the final name is empty.
    @Test func aCancelledTaskFinishesTheReplacement() async throws {
        var copy = try await Case(Way(replaces: true, renamesAtomically: false))
        let running = Watched<Task<ItemDetails, any Error>?>(nil)
        var recorded = copy.recordedDestination
        recorded.before = { call in
            guard call.operation == .rename else { return }
            await running.wait { $0 != nil }
            running.value?.cancel()
            try Task.checkCancellation()
        }
        copy.setup.destination = recorded
        let task = Task { [setup = copy.setup] in try await setup.run(chunkSize: chunk) }
        running.update { $0 = task }
        try await copy.checkSuccess(try await task.value, "cancelled at the first rename")
        #expect(task.isCancelled)
        #expect(recorded.calls(.rename).count == 2)
    }
}

extension VFSError {
    fileprivate var domain: String? {
        if case .other(let domain, _, _) = self { domain } else { nil }
    }
}
