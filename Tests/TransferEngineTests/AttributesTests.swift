import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let then = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
private let content = bytes(52, seed: 1)
private let dropped = ["attributesDropped"]

/// What a copy keeps of its source besides the content (transfers.md section 11).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Attributes {
    /// `/from/file` with a date and `mode` to `/to/file`. Returns the setup, and the destination that records.
    private func copy(
        mode: UInt16 = 0o640, from: (FileSystemID, Capabilities) = (.local, .inMemoryDefault),
        to: (FileSystemID, Capabilities) = (far, .inMemoryDefault), isLocked: Bool = false
    ) async throws -> (ItemCopySetup, RecordingFileSystem) {
        let source = try await fromAndTo(from.0, from.1)
        try await source.put(content, at: "from/file")
        try await source.setAttributes(path("from/file"), AttributeChanges(modified: then))
        if from.1.posixPermissions {
            try await source.setAttributes(path("from/file"), AttributeChanges(permissions: mode))
        }
        var recordedSource = RecordingFileSystem(source)
        if isLocked { recordedSource.stated = { $1.locked } }
        let recorded = RecordingFileSystem(try await fromAndTo(to.0, to.1))
        let setup = ItemCopySetup(
            source: recordedSource, try path("from/file"), destination: recorded, try path("to/file"))
        return (setup, recorded)
    }

    /// Whether the source and the destination are local.
    private static let ends = [false, true].flatMap { from in
        [false, true].map { (isFromLocal: from, isToLocal: $0) }
    }

    // MARK: The date

    private enum Means: CaseIterable, Sendable {
        case onWrite, afterwards, none

        var capabilities: Capabilities {
            TransferEngineTests.capabilities {
                $0.setModifiedOnWrite = self == .onWrite
                $0.setModified = self != .none
            }
        }
    }

    @Test(arguments: Means.allCases, [false, true])
    private func theDateIsSetAsTheDestinationCan(_ means: Means, isOn: Bool) async throws {
        var (setup, recorded) = try await copy(to: (far, means.capabilities))
        setup.asks = { $0.preserveModified = isOn }
        let details = try await setup.run()
        #expect(recorded.options.map(\.modified) == [isOn && means == .onWrite ? then : nil])
        #expect(recorded.changes == (isOn && means == .afterwards ? [AttributeChanges(modified: then)] : []))
        #expect(details.warnings == (isOn && means == .none ? dropped : []))
        let entry = try await recorded.stat(path("to/file"), followSymlinks: false)
        #expect((entry.modified == then) == (isOn && means != .none))
        // Under its final name.
        #expect(recorded.calls(.setAttributes).allSatisfy { $0.paths == [setup.to] })
    }

    @Test func aFailureAfterTheCopyIsAWarning() async throws {
        var (setup, recorded) = try await copy(to: (far, Means.afterwards.capabilities))
        recorded.unsupported = [.setAttributes]
        setup.destination = recorded
        let details = try await setup.run()
        #expect(details.warnings == dropped)
        #expect(try await recorded.content("to/file") == content)
    }

    /// The sink says that only they are missing.
    @Test func aSinkThatCannotSetTheAttributesIsAWarning() async throws {
        var (setup, recorded) = try await copy()
        recorded.afterFinish = { throw VFSError.attributesNotSet }
        setup.destination = recorded
        #expect(try await setup.run().warnings == dropped)
        #expect(try await recorded.content("to/file") == content)
        #expect(recorded.calls(.openWrite).count == 1)
    }

    /// Not as on the Mac, where the copy has them already.
    @Test(arguments: [false, true])
    func aCopyThatTheServerMakesGetsThemAfterwards(canSetDate: Bool) async throws {
        let memory = try await fromAndTo(far, capabilities { $0.setModified = canSetDate })
        try await memory.put(content, at: "from/file")
        try await memory.setAttributes(path("from/file"), AttributeChanges(permissions: 0o640))
        let recorded = RecordingFileSystem(memory)
        var setup = ItemCopySetup(
            source: recorded, try path("from/file"), destination: recorded, try path("to/file"))
        setup.asks = { $0.preservePermissions = true }
        let modified = try await memory.stat(path("from/file"), followSymlinks: false).modified
        let details = try await setup.run()
        #expect(details.wasServerSide)
        #expect(details.warnings == (canSetDate ? [] : dropped))
        #expect(
            recorded.changes == (canSetDate ? [AttributeChanges(modified: modified)] : [])
                + [AttributeChanges(permissions: 0o640)])
    }

    /// The look for the temporary name is answered from a cache, so only the date can tell that both are one file. The
    /// cache can also show the partial file of an earlier run, which has just been removed.
    @Test(arguments: [false, true])
    func aMoveThatMayReplaceItselfLeavesItsDate(showsPartialFile: Bool) async throws {
        var (setup, recorded) = try await copy()
        if showsPartialFile {
            let part = try #require(setup.to.components.last?.partName)
            for (fileSystem, folder) in [(setup.source, "from"), (setup.destination, "to")] {
                try await fileSystem.writeFile(
                    path(folder).appending(part), content.prefix(9), options: WriteOptions(mode: .create))
            }
            setup.details.tempName = part
        }
        try await recorded.put(bytes(content.count, seed: 7), at: "to/file")
        try await recorded.setAttributes(path("to/file"), AttributeChanges(modified: then))
        setup.removesSource = true
        setup.policy = .overwrite
        #expect(try await setup.run().warnings == dropped)
        #expect(recorded.options.last?.modified == nil)
        #expect(recorded.changes.count == 1)
        #expect(try await recorded.content("to/file") == content)
    }

    // MARK: Permissions

    @Test(arguments: Self.ends, [false, true])
    func permissionsAreKeptByDefaultOnlyBetweenLocalVolumes(
        ends: (isFromLocal: Bool, isToLocal: Bool), isOn: Bool
    ) async throws {
        let (isFromLocal, isToLocal) = ends
        var (setup, recorded) = try await copy(
            from: (isFromLocal ? .local : .connection(UUID()), .inMemoryDefault),
            to: (isToLocal ? .local : far, capabilities { $0.copyWithinFileSystem = false }))
        setup.asks = { $0.preservePermissions = isOn }
        #expect(try await setup.run().warnings == [])
        #expect(recorded.options.map(\.permissions) == [isOn || isFromLocal && isToLocal ? 0o640 : nil])
    }

    @Test func aDownloadedFileNeverRunsAsItsOwner() async throws {
        var (setup, recorded) = try await copy(
            mode: 0o6755, from: (far, .inMemoryDefault), to: (.local, .inMemoryDefault))
        setup.asks = { $0.preservePermissions = true }
        _ = try await setup.run()
        #expect(recorded.options.map(\.permissions) == [0o755])
        #expect(try await recorded.stat(path("to/file"), followSymlinks: false).permissions?.mode == 0o755)
    }

    /// Without the owner's bits the engine could not go on with its own file.
    @Test func aModeWithoutTheRightToWriteComesLast() async throws {
        var (setup, recorded) = try await copy(mode: 0o444)
        setup.asks = { $0.preservePermissions = true }
        #expect(try await setup.run().warnings == [])
        #expect(recorded.options.map(\.permissions) == [0o644])
        #expect(recorded.changes == [AttributeChanges(permissions: 0o444)])
        #expect(try await recorded.stat(path("to/file"), followSymlinks: false).permissions?.mode == 0o444)
    }

    @Test(arguments: [false, true])
    func aDestinationWithoutPermissions(isOn: Bool) async throws {
        var (setup, recorded) = try await copy(to: (far, capabilities { $0.posixPermissions = false }))
        setup.asks = { $0.preservePermissions = isOn }
        #expect(try await setup.run().warnings == (isOn ? dropped : []))
        #expect(recorded.options.map(\.permissions) == [nil])
    }

    // MARK: The lock

    /// The file systems in memory know no lock, so it is only asked for.
    @Test(arguments: [false, true])
    func theLockComesLastAndStaysOnTheMac(isToLocal: Bool) async throws {
        let (setup, recorded) = try await copy(
            mode: 0o444,
            to: (
                isToLocal ? .local : far,
                capabilities {
                    $0.copyWithinFileSystem = false
                    $0.setModifiedOnWrite = false
                }
            ), isLocked: true)
        _ = try await setup.run()
        var expected = [AttributeChanges(modified: then)]
        if isToLocal { expected += [AttributeChanges(permissions: 0o444), AttributeChanges(locked: true)] }
        #expect(recorded.changes == expected)
    }

    /// The file system copies everything else.
    @Test func aCloneIsOnlyLocked() async throws {
        let memory = try await fromAndTo()
        try await memory.put(content, at: "from/file")
        var recorded = RecordingFileSystem(memory)
        recorded.stated = { $1.locked }
        let setup = ItemCopySetup(
            source: recorded, try path("from/file"), destination: recorded, try path("to/file"))
        _ = try await setup.run()
        #expect(recorded.changes == [AttributeChanges(locked: true)])
    }

    // MARK: Downloads

    @Test(arguments: Self.ends, [false, true])
    func onlyWhatComesFromElsewhereToTheMacIsADownload(
        ends: (isFromLocal: Bool, isToLocal: Bool), isOn: Bool
    ) async throws {
        let (isFromLocal, isToLocal) = ends
        var (setup, recorded) = try await copy(
            from: (isFromLocal ? .local : .connection(UUID()), .inMemoryDefault),
            to: (isToLocal ? .local : far, capabilities { $0.copyWithinFileSystem = false }))
        setup.quarantinesDownloads = isOn
        _ = try await setup.run()
        #expect(recorded.options.map(\.isDownload) == [!isFromLocal && isToLocal && isOn])
    }

    /// Also out of an archive on this Mac, which needs no connection.
    @Test func theCacheDoesNotAskTheSetting() throws {
        let item = runningItem(from: try .at("from", on: far), to: try .at("to"))
        for source in [far, .archive(container: try .at("box.zip"))] {
            for (operation, isDownload) in [
                (JobSpec.Operation.fetchToCache(source: try .at("from", on: source), purpose: .preview), true),
                (.copy(sources: [], destinationDirectory: try .at("to")), false),
            ] {
                let work = ItemWork(
                    item: item, phase: .start, spec: JobSpec(operation: operation),
                    source: InMemoryFileSystem(id: source), destination: InMemoryFileSystem(),
                    control: RunControl(speedLimit: nil), save: { _ in }, quarantinesDownloads: false)
                #expect(work.isDownload == isDownload)
            }
        }
    }

    @Test func theQueueFollowsTheSetting() async throws {
        let source = try await fromAndTo(far)
        try await source.put(content, at: "from/file")
        try await source.put(content, at: "from/other")
        let recorded = RecordingFileSystem(try await fromAndTo())
        try await withDataPath(source, recorded) { test in
            for (name, isOn) in [("file", true), ("other", false)] {
                var settings = EngineSettings()
                settings.quarantinesDownloads = isOn
                await test.queue.update(settings)
                let sources = [SourceRef(location: try .at("from/\(name)", on: far))]
                let ended = try await test.run(.copy(sources: sources, destinationDirectory: .at("to")))
                #expect(ended.job.state == .completed)
            }
        }
        #expect(recorded.options.map(\.isDownload) == [true, false])
    }

    // MARK: After an interruption

    /// The run ended after the new file had its name and before the date was set. The journal says if a move can have
    /// replaced its own source.
    @Test(arguments: [(false, false), (true, false), (true, true)])
    func aReplacementThatWasInterruptedGetsTheDate(moves: Bool, leavesDate: Bool) async throws {
        var (setup, recorded) = try await copy(
            to: (
                far,
                capabilities {
                    $0.atomicRename = false
                    $0.setModifiedOnWrite = false
                }
            ))
        try await recorded.put(content, at: "to/file")
        setup.policy = .overwrite
        setup.details.step = .replacing
        setup.details.tempName = setup.to.components.last?.partName
        setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: then, etag: nil)
        setup.details.warnings = leavesDate ? dropped : []
        setup.removesSource = moves
        #expect(try await setup.run().warnings == (leavesDate ? dropped : []))
        #expect(recorded.changes == (leavesDate ? [] : [AttributeChanges(modified: then)]))
    }

    /// The new file is complete, so an error of this last step does not fail it.
    @Test func aReplacementThatWasInterruptedNeedsNoAttributes() async throws {
        var (setup, recorded) = try await copy(to: (far, capabilities { $0.atomicRename = false }))
        try await recorded.put(content, at: "to/file")
        var source = RecordingFileSystem(setup.source)
        source.before = { if $0.operation == .stat { throw VFSError.permissionDenied($0.paths[0]) } }
        setup.source = source
        setup.policy = .overwrite
        setup.details.step = .replacing
        setup.details.tempName = setup.to.components.last?.partName
        setup.details.sourceSnapshot = Snapshot(size: UInt64(content.count), modified: then, etag: nil)
        #expect(try await setup.run().warnings == dropped)
    }

    // MARK: Folders

    /// `/from/a` of nobody may write to it, after its start.
    private func startedFolder() async throws -> (Performing, InMemoryFileSystem, RecordingFileSystem) {
        let source = try await folders(["a": then])
        try await source.setAttributes(path("from/a"), AttributeChanges(permissions: 0o555))
        try await source.setAttributes(path("from/a"), AttributeChanges(modified: then))
        let recorded = RecordingFileSystem(try await fromAndTo())
        var performing = try Performing(.copy, .directory, from: (source, "from/a"), to: (recorded, "to/a"))
        performing.item.apply(try await performing.run())
        return (performing, source, recorded)
    }

    /// What failed can then be copied again.
    @Test func aFolderThatIsNotCompleteStaysWritable() async throws {
        var (performing, _, recorded) = try await startedFolder()
        performing.hasFailedChildren = true
        #expect(try await performing.run(.finish).warnings == dropped)
        #expect(recorded.changes == [AttributeChanges(modified: then)])
    }

    @Test func aFolderWhoseSourceIsAFileByNowKeepsItsMode() async throws {
        let (performing, source, recorded) = try await startedFolder()
        try await source.remove(path("from/a/file-a"))
        try await source.remove(path("from/a"))
        try await source.put(content, at: "from/a")
        #expect(try await performing.run(.finish).warnings == dropped)
        #expect(recorded.changes.isEmpty)
    }

    /// Only a lost connection or a stop ends the run: then the folder is finished again.
    @Test(arguments: [VFSError.timedOut, .serverBusy(), .connectionLost])
    func aFolderDoesNotFailForItsDate(_ error: VFSError) async throws {
        var (performing, _, recorded) = try await startedFolder()
        recorded.before = { if $0.operation == .setAttributes { throw error } }
        performing.destination = recorded
        if error == .connectionLost {
            await #expect(throws: error) { try await performing.run(.finish) }
        } else {
            #expect(try await performing.run(.finish).warnings == dropped)
        }
    }

    /// Whether the folder is moved onto itself is then not known.
    @Test(arguments: [
        VFSError.nameInvalid(""), .unsupported(operation: "createDirectory"), .permissionDenied(.root),
    ])
    func aServerThatRefusesTheMarkerFolderStillMerges(_ error: VFSError) async throws {
        let source = try await folders(["a": then])
        var recorded = RecordingFileSystem(try await fromAndTo(far))
        try await recorded.createDirectory(path("to/a"))
        let folder = try path("to/a")
        recorded.before = { if $0.operation == .createDirectory, $0.paths != [folder] { throw error } }
        var performing = try Performing(.copy, .directory, from: (source, "from/a"), to: (recorded, "to/a"))
        performing.item.removeSourceAfter = true
        performing.policy = .overwrite
        performing.remembered = [.directoryExists: .merge]
        #expect(try await performing.run().step == .none)
        #expect(recorded.calls(.createDirectory).count > 1)
    }

    @Test(arguments: [VFSError.nameInvalid(""), .permissionDenied(.root)])
    func aServerThatRefusesTheMarkerFolderStillKeepsBoth(_ error: VFSError) async throws {
        let memory = try await folders(["a": then], far)
        try await memory.createDirectory(path("to/a"))
        var recorded = RecordingFileSystem(memory)
        recorded.before = { if $0.operation == .createDirectory { throw error } }
        var performing = try Performing(.moveByRename, .directory, from: (recorded, "from/a"), to: (recorded, "to/a"))
        performing.policy = .keepBoth
        #expect(try await raised { try await performing.run() } == .rename(to: try path("to/a 2")))
    }

    /// `Foo` is made by the job and `foo` was there: on this server they are two folders.
    @Test func aFolderOfAnotherSpellingKeepsItsOwn() async throws {
        let source = try await fromAndTo()
        for place in ["from/x", "from/x/Foo", "from/y", "from/y/foo"] {
            try await source.createDirectory(path(place))
        }
        for name in 1...20 { try await source.put(content, at: "from/x/Foo/\(name)") }
        try await source.put(content, at: "from/y/foo/1")
        let recorded = RecordingFileSystem(try await fromAndTo(far))
        try await recorded.createDirectory(path("to/foo"))
        try await withDataPath(source, recorded) { test in
            let sources = try ["from/x/Foo", "from/y/foo"].map { SourceRef(location: try .at($0)) }
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(sources: sources, destinationDirectory: .at("to", on: far)),
                    conflictPolicy: .overwrite))
            if try await test.settled(job).contains(where: { $0.item.state == .needsDecision }) {
                try await test.answer(try await test.conflicts(1)[0], .merge)
            }
            #expect(try await test.ended(job).job.state == .completed)
        }
        #expect(recorded.calls(.setAttributes).map(\.paths) == [[try path("to/Foo")]])
    }

    /// `/from/<name>/...` with `/from/<name>/file` in it, all of them old.
    private func folders(_ dates: [String: Timestamp], _ id: FileSystemID = .local) async throws -> InMemoryFileSystem {
        let source = try await fromAndTo(id)
        for (name, date) in dates {
            try await source.createDirectory(path("from/\(name)"))
            try await source.put(content, at: "from/\(name)/file-\(name)")
            try await source.setAttributes(path("from/\(name)"), AttributeChanges(permissions: 0o750))
            try await source.setAttributes(path("from/\(name)"), AttributeChanges(modified: date))
        }
        return source
    }

    @Test(arguments: [false, true])
    func aFolderGetsItsDateAfterItsChildren(moves: Bool) async throws {
        let source = try await folders(["a": then])
        let recorded = RecordingFileSystem(try await fromAndTo(far))
        try await withDataPath(source, recorded) { test in
            let sources = [SourceRef(location: try .at("from/a"))]
            let ended = try await test.run(
                moves
                    ? .move(sources: sources, destinationDirectory: .at("to", on: far))
                    : .copy(sources: sources, destinationDirectory: .at("to", on: far)))
            #expect(ended.job.state == .completed)
            #expect(ended.items.allSatisfy { $0.item.warnings.isEmpty })
        }
        let folder = try path("to/a")
        #expect(try await recorded.stat(folder, followSymlinks: false).modified == then)
        #expect(recorded.calls(.setAttributes).map(\.paths) == [[folder]])
        #expect((try await source.names(in: "from") == ["a"]) == !moves)
    }

    @Test func aFolderKeepsItsPermissionsBetweenLocalVolumes() async throws {
        let source = try await folders(["a": then])
        var performing = try Performing(
            .copy, .directory, from: (source, "from/a"), to: (try await fromAndTo(), "to/a"))
        performing.item.apply(try await performing.run())
        try await performing.run(.finish)
        let entry = try await (try #require(performing.destination)).stat(path("to/a"), followSymlinks: false)
        #expect(entry.permissions?.mode == 0o750)
        #expect(entry.modified == then)
    }

    /// Two folders of the same name from different places. A folder that nobody may write to is still filled.
    @Test func theLastOfTwoFoldersWithOneDestinationSetsTheAttributes() async throws {
        let memory = try await fromAndTo(.local, capabilities { $0.copyWithinFileSystem = false })
        for place in ["from/x", "from/y"] {
            try await memory.createDirectory(path(place))
            try await memory.createDirectory(path("\(place)/a"))
            for name in 1...20 { try await memory.put(content, at: "\(place)/a/\(place.last!)\(name)") }
            let changes = AttributeChanges(modified: then, permissions: 0o555)
            try await memory.setAttributes(path("\(place)/a"), changes)
        }
        var recorded = RecordingFileSystem(memory)
        // As a disk does.
        recorded.before = { call in
            guard call.operation == .openWrite, let folder = call.paths[0].parent else { return }
            let mode = try await memory.stat(folder, followSymlinks: false).permissions?.mode
            if mode == 0o555 { throw VFSError.permissionDenied(call.paths[0]) }
        }
        let fileSystem = recorded
        try await withDataPath(fileSystem) { test in
            let sources = try ["from/x/a", "from/y/a"].map { SourceRef(location: try .at($0)) }
            let ended = try await test.run(
                .copy(sources: sources, destinationDirectory: .at("to")), policy: .overwrite)
            #expect(ended.job.state == .completed)
        }
        let folder = try await memory.stat(path("to/a"), followSymlinks: false)
        #expect(folder.permissions?.mode == 0o555)
        #expect(folder.modified == then)
        #expect(try await memory.names(in: "to/a").count == 40)
    }

    @Test func aFolderThatWasThereKeepsItsOwn() async throws {
        let source = try await folders(["a": then])
        let recorded = RecordingFileSystem(try await fromAndTo(far))
        try await recorded.createDirectory(path("to/a"))
        try await withDataPath(source, recorded) { test in
            let sources = [SourceRef(location: try .at("from/a"))]
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(sources: sources, destinationDirectory: .at("to", on: far)),
                    conflictPolicy: .overwrite))
            if let question = try await test.settled(job).first(where: { $0.item.state == .needsDecision }) {
                #expect(question.item.conflict?.kind == .directoryExists)
                try await test.answer(try await test.conflicts(1)[0], .merge)
            }
            #expect(try await test.ended(job).job.state == .completed)
        }
        #expect(recorded.calls(.setAttributes).isEmpty)
        #expect(try await recorded.content("to/a/file-a") == content)
    }
}

extension Entry {
    fileprivate var locked: Entry {
        Entry(
            name: name, kind: kind, size: size, modified: modified, permissions: permissions,
            symlinkTarget: symlinkTarget, isHidden: isHidden, backendSpecific: ["isLocked": "1"])
    }
}
