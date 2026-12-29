import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

private typealias Operation = FaultyFileSystem.Operation

private let far = FileSystemID.connection(UUID())

/// The calls that make or move something to the trash.
private let creatingOrTrashing: Set<Operation> = [
    .createDirectory, .openWrite, .createSymlink, .copyWithinFileSystem, .trash,
]

private func path(_ text: String) throws -> VFSPath {
    try text.split(separator: "/").reduce(VFSPath.root) { try $0.appending(String($1)) }
}

private func capabilities(_ change: (inout Capabilities) -> Void) -> Capabilities {
    var capabilities = Capabilities.inMemoryDefault
    change(&capabilities)
    return capabilities
}

private let readOnly = capabilities { $0.readOnly = true }
private let new = Data("the new content".utf8)
private let old = Data("what was there before".utf8)
private let time = Timestamp(seconds: 981_173_106, nanoseconds: 0, precision: .second, zoneKnown: true)

/// A file system with the folders `from` and `to`.
private func memory(
    _ id: FileSystemID = .local, _ capabilities: Capabilities = .inMemoryDefault
) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(id: id, capabilities: capabilities)
    try await fileSystem.createDirectory(path("from"))
    try await fileSystem.createDirectory(path("to"))
    return fileSystem
}

extension InMemoryFileSystem {
    fileprivate func put(_ data: Data, at text: String) async throws {
        try await writeFile(path(text), data, options: WriteOptions(mode: .truncate))
    }

    /// Nil if nothing is there.
    fileprivate func content(_ text: String) async throws -> Data? {
        do { return try await readAll(path(text)) } catch VFSError.notFound { return nil }
    }

    fileprivate func exists(_ text: String) async throws -> Bool {
        do {
            _ = try await stat(path(text), followSymlinks: false)
            return true
        } catch VFSError.notFound {
            return false
        }
    }

    fileprivate func names(in text: String) async throws -> [String] {
        try await entries(path(text)).map(\.name.display)
    }
}

/// An item as the queue holds it when it starts.
private func item(
    _ action: JobItem.Action, _ kind: JobItem.Kind = .file, from: Location? = nil, to: Location? = nil,
    size: UInt64 = 0, id: JobItemID = 1
) -> TransferItem {
    TransferItem(
        item: JobItem(
            id: id, jobID: UUID(), kind: kind, action: action, source: from, destination: to, size: size,
            bytesDone: 0, state: .running, lastError: nil, conflict: nil, resultPath: nil, resultSnapshot: nil,
            wasServerSide: false, verification: .notRun, warnings: [], previousAttributes: nil))
}

/// One item with its file systems, performed directly.
private struct Performing: Sendable {
    var item: TransferItem
    var source: (any FileSystem)?
    var destination: (any FileSystem)?
    /// Only the operations on single entries read the spec.
    var operation = JobSpec.Operation.delete(targets: [])
    let control = RunControl(speedLimit: nil)
    let saved = Recorder<ItemDetails>()

    init(
        _ action: JobItem.Action, _ kind: JobItem.Kind = .file, from: (any FileSystem, String)? = nil,
        to: (any FileSystem, String)? = nil, size: UInt64 = 0
    ) throws {
        let location = { (end: (any FileSystem, String)?) in
            try end.map { Location(fileSystem: $0.0.id, path: try path($0.1)) }
        }
        item = TransferEngineTests.item(action, kind, from: try location(from), to: try location(to), size: size)
        source = from?.0
        destination = to?.0
    }

    @discardableResult
    func run(_ phase: ItemWork.Phase = .start) async throws -> ItemDetails {
        let work = ItemWork(
            item: item, phase: phase, spec: JobSpec(operation: operation), source: source, destination: destination,
            control: control, save: { [saved] in saved.append($0) })
        return try await DataPath().perform(work)
    }
}

/// A file system whose Trash does not say where an item is then.
private struct UnnamedTrash: FileSystem {
    let wrapped: InMemoryFileSystem

    var id: FileSystemID { wrapped.id }

    func trash(_ path: VFSPath) async throws -> VFSPath? {
        _ = try await wrapped.trash(path)
        return nil
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities { try await wrapped.capabilities(at: path) }
    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { wrapped.list(directory) }
    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try await wrapped.stat(path, followSymlinks: followSymlinks)
    }
    func makeName(_ display: String) async throws -> FileName { try await wrapped.makeName(display) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try await wrapped.openRead(path, offset: offset)
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        try await wrapped.openWrite(path, options: options)
    }
    func createDirectory(_ path: VFSPath) async throws { try await wrapped.createDirectory(path) }
    func remove(_ path: VFSPath) async throws { try await wrapped.remove(path) }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        try await wrapped.rename(from, to: to, overwrite: overwrite)
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        try await wrapped.setAttributes(path, changes)
    }
}

/// A file system whose `rename` of `from` says that it is not possible, as between two volumes.
private func withoutRename(of from: String, _ wrapped: InMemoryFileSystem) throws -> RecordingFileSystem {
    let from = try path(from)
    var fileSystem = RecordingFileSystem(wrapped)
    fileSystem.before = { call in
        if call.operation == .rename, call.paths.first == from { throw VFSError.unsupported(operation: "rename") }
    }
    return fileSystem
}

/// Each way to create or trash something, with a destination that refuses it.
private struct Refusal: Sendable, CustomTestStringConvertible {
    var action: JobItem.Action
    var kind: JobItem.Kind
    var capabilities: Capabilities
    var error: VFSError

    static let all: [Refusal] = [
        Refusal(action: .copy, kind: .directory, capabilities: readOnly, error: .readOnly),
        Refusal(action: .makeDirectory, kind: .directory, capabilities: readOnly, error: .readOnly),
        Refusal(action: .createFile, kind: .file, capabilities: readOnly, error: .readOnly),
        Refusal(action: .createSymlink, kind: .symlink, capabilities: readOnly, error: .readOnly),
        Refusal(
            action: .createSymlink, kind: .symlink,
            capabilities: TransferEngineTests.capabilities { $0.symlinks = false },
            error: .unsupported(operation: "createSymlink")),
        Refusal(
            action: .trash, kind: .file, capabilities: TransferEngineTests.capabilities { $0.trash = false },
            error: .unsupported(operation: "trash")),
    ]

    var testDescription: String { "\(action.rawValue) of a \(kind.rawValue): \(error)" }
}

/// A change that `InMemoryFileSystem` with these capabilities refuses.
private struct RefusedChange: Sendable, CustomTestStringConvertible {
    var field: String
    var changes: AttributeChanges
    var capabilities = Capabilities.inMemoryDefault

    static let all: [RefusedChange] = [
        RefusedChange(
            field: "modified", changes: AttributeChanges(modified: time),
            capabilities: TransferEngineTests.capabilities { $0.setModified = false }),
        RefusedChange(field: "created", changes: AttributeChanges(created: time)),
        RefusedChange(
            field: "permissions", changes: AttributeChanges(permissions: 0o600),
            capabilities: TransferEngineTests.capabilities { $0.posixPermissions = false }),
        RefusedChange(field: "owner", changes: AttributeChanges(owner: "somebody")),
        RefusedChange(field: "group", changes: AttributeChanges(group: "staff")),
        RefusedChange(field: "locked", changes: AttributeChanges(locked: true)),
        RefusedChange(field: "tags", changes: AttributeChanges(tags: ["red"])),
    ]

    var testDescription: String { field }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_DataPath {
    // MARK: Pre-flight check

    @Test(arguments: Refusal.all)
    private func nothingIsCreatedOrTrashedWhereItCannotBe(_ refusal: Refusal) async throws {
        let memory = try await memory()
        try await memory.createDirectory(path("from/entry"))
        let fileSystem = RecordingFileSystem(memory.view(capabilities: refusal.capabilities))
        let isTrash = refusal.action == .trash
        var performing = try Performing(
            refusal.action, refusal.kind, from: isTrash || refusal.action == .copy ? (fileSystem, "from/entry") : nil,
            to: isTrash ? nil : (fileSystem, "to/entry"))
        performing.operation = .createSymlink(links: [
            SymlinkSpec(at: Location(fileSystem: .local, path: try path("to/entry")), target: "elsewhere")
        ])
        await #expect(throws: refusal.error) { try await performing.run() }
        #expect(fileSystem.calls.filter { creatingOrTrashing.contains($0.operation) } == [])
        // Of the destination directory, or of what is to be trashed.
        #expect(fileSystem.calls(.capabilities).map(\.paths) == [[try path(isTrash ? "from/entry" : "to")]])
    }

    // MARK: Directories

    @Test func aCopiedDirectoryIsCreatedWithoutItsParentsBeingMade() async throws {
        let source = try await memory()
        let destination = try await memory(far)
        try await Performing(.copy, .directory, from: (source, "from"), to: (destination, "to/folder")).run()
        #expect(try await destination.stat(path("to/folder"), followSymlinks: false).kind == .directory)

        let below = try Performing(.copy, .directory, from: (source, "from"), to: (destination, "missing/folder"))
        await #expect(throws: VFSError.notFound(try path("missing/folder"))) { try await below.run() }
        #expect(try await !destination.exists("missing"))
    }

    @Test func anExistingFolderIsMergedAndNothingInItChanges() async throws {
        let source = try await memory()
        let destination = try await memory(far)
        try await destination.createDirectory(path("to/folder"))
        try await destination.put(old, at: "to/folder/kept")
        let recorded = RecordingFileSystem(destination)
        try await Performing(.copy, .directory, from: (source, "from"), to: (recorded, "to/folder")).run()
        #expect(try await destination.content("to/folder/kept") == old)
        #expect(recorded.calls.map(\.operation) == [.capabilities, .createDirectory, .stat])
    }

    @Test(arguments: [false, true])
    func aFileOrALinkInThePlaceOfAFolderStays(isLink: Bool) async throws {
        let source = try await memory()
        let destination = try await memory()
        if isLink {
            // A link to a folder is not merged into: the copies would go to its target.
            try await destination.createSymlink(at: path("to/folder"), target: "/from")
        } else {
            try await destination.put(old, at: "to/folder")
        }
        let before = try await destination.stat(path("to/folder"), followSymlinks: false)
        let performing = try Performing(.copy, .directory, from: (source, "from"), to: (destination, "to/folder"))
        await #expect(throws: VFSError.alreadyExists(try path("to/folder"))) { try await performing.run() }
        #expect(try await destination.stat(path("to/folder"), followSymlinks: false) == before)
    }

    @Test func aFolderIsNotMergedWithItself() async throws {
        let fileSystem = RecordingFileSystem(try await memory())
        var performing = try Performing(.copy, .directory, from: (fileSystem, "from"), to: (fileSystem, "from"))
        performing.item.removeSourceAfter = true
        await #expect(throws: VFSError.alreadyExists(try path("from"))) { try await performing.run() }
        #expect(fileSystem.calls == [])
    }

    @Test func onlyAMovedDirectoryIsRemovedWhenItFinishes() async throws {
        let source = try await memory()
        let destination = try await memory(far)
        try await destination.createDirectory(path("to/from"))
        let recorded = RecordingFileSystem(source)
        var performing = try Performing(.copy, .directory, from: (recorded, "from"), to: (destination, "to/from"))
        try await performing.run(.finish)
        #expect(recorded.calls == [])

        performing.item.removeSourceAfter = true
        try await performing.run(.finish)
        #expect(try await !source.exists("from"))
        #expect(try await destination.exists("to/from"))
        // Once more, after an interruption: it is gone already.
        try await performing.run(.finish)
        #expect(try await destination.exists("to/from"))
    }

    @Test func aMovedFolderWithAFailedChildStays() async throws {
        let source = try await memory()
        try await source.put(new, at: "from/failed")
        let destination = try await memory(far)
        var performing = try Performing(.copy, .directory, from: (source, "from"), to: (destination, "to"))
        performing.item.removeSourceAfter = true
        await #expect(throws: VFSError.directoryNotEmpty(try path("from"))) { try await performing.run(.finish) }
        #expect(try await source.content("from/failed") == new)
    }

    @Test func aFileThatTookThePlaceOfAMovedFolderStays() async throws {
        let source = try await memory()
        try await source.put(new, at: "from/folder")
        let destination = try await memory(far)
        var performing = try Performing(.copy, .directory, from: (source, "from/folder"), to: (destination, "to"))
        performing.item.removeSourceAfter = true
        await #expect(throws: VFSError.self) { try await performing.run(.finish) }
        #expect(try await source.content("from/folder") == new)
    }

    @Test func anEmptyFolderIsNotLostWhenBothSidesAreOne() async throws {
        let memory = try await memory()
        let other = RecordingFileSystem(memory, id: far)
        try await memory.createDirectory(path("from/empty"))
        var performing = try Performing(.copy, .directory, from: (memory, "from/empty"), to: (other, "from/empty"))
        performing.item.removeSourceAfter = true
        try await performing.run()
        try await performing.run(.finish)
        #expect(try await memory.exists("from/empty"))
    }

    // MARK: Moving

    @Test(arguments: [JobItem.Kind.file, .directory, .symlink])
    func aMoveOnOneFileSystemIsOneRename(_ kind: JobItem.Kind) async throws {
        let memory = try await memory()
        switch kind {
        case .file: try await memory.put(new, at: "from/entry")
        case .directory: try await memory.createDirectory(path("from/entry"))
        case .symlink: try await memory.createSymlink(at: path("from/entry"), target: "elsewhere")
        }
        let fileSystem = RecordingFileSystem(memory)
        let performing = try Performing(
            .moveByRename, kind, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"), size: 15)
        let details = try await performing.run()
        #expect(
            fileSystem.calls == [
                RecordingFileSystem.Call(
                    operation: .rename, paths: [try path("from/entry"), try path("to/entry")], overwrite: false)
            ])
        #expect(details.wasServerSide)
        #expect(performing.control.bytesDone == 15)
        #expect(try await memory.names(in: "from") == [])
        #expect(try await memory.names(in: "to") == ["entry"])
    }

    @Test(arguments: [JobItem.Kind.file, .symlink])
    func aRenameThatIsNotPossibleBecomesCopyVerifyRemove(_ kind: JobItem.Kind) async throws {
        let memory = try await memory()
        if kind == .symlink {
            try await memory.createSymlink(at: path("from/entry"), target: "elsewhere")
        } else {
            try await memory.put(new, at: "from/entry")
        }
        let fileSystem = try withoutRename(of: "from/entry", memory)
        let performing = try Performing(
            .moveByRename, kind, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"))
        let details = try await performing.run()
        #expect(details.step == .copied)
        #expect(try await memory.names(in: "from") == [])
        #expect(try await memory.names(in: "to") == ["entry"])
        if kind == .file { #expect(try await memory.content("to/entry") == new) }
        // The copy is looked at before the source goes.
        let operations = fileSystem.calls.map(\.operation)
        let removal = try #require(operations.lastIndex(of: .remove))
        let target = try path(kind == .symlink ? "to/entry" : "to/.entry.cfmpart")
        #expect(
            fileSystem.calls[..<removal].contains { $0.operation == .stat && $0.paths == [target] })
        #expect(fileSystem.calls(.remove).map(\.paths) == [[try path("from/entry")]])
    }

    @Test func aDirectoryThatCannotBeRenamedNeedsExpansion() async throws {
        let memory = try await memory()
        let fileSystem = try withoutRename(of: "from", memory)
        let performing = try Performing(
            .moveByRename, .directory, from: (fileSystem, "from"), to: (fileSystem, "to/from"))
        await #expect(throws: NeedsExpansion.self) { try await performing.run() }
        #expect(fileSystem.calls.map(\.operation) == [.rename])
        #expect(try await memory.exists("from"))
        #expect(try await !memory.exists("to/from"))
    }

    @Test(arguments: [false, true])
    func noOtherErrorOfARenameLeadsToACopy(targetExists: Bool) async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        var fileSystem = RecordingFileSystem(memory)
        var expected = VFSError.permissionDenied(try path("from/entry"))
        if targetExists {
            try await memory.put(old, at: "to/entry")
            expected = .alreadyExists(try path("to/entry"))
        } else {
            fileSystem.before = { [expected] in if $0.operation == .rename { throw expected } }
        }
        let performing = try Performing(.moveByRename, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"))
        await #expect(throws: expected) { try await performing.run() }
        #expect(fileSystem.calls.map(\.operation) == [.rename])
        #expect(try await memory.content("from/entry") == new)
        #expect(try await memory.content("to/entry") == (targetExists ? old : nil))
    }

    @Test(arguments: [TransferItem.Step.copied, .none])
    func aMoveThatHasStartedToCopyIsNotRenamed(_ step: TransferItem.Step) async throws {
        let memory = try await memory()
        try await memory.put(new, at: step == .copied ? "to/entry" : "from/entry")
        let fileSystem = RecordingFileSystem(memory)
        var performing = try Performing(.moveByRename, from: (fileSystem, "from/entry"), to: (fileSystem, "to/entry"))
        performing.item.step = step
        if step == .none { performing.item.tempName = try path("to/.entry.cfmpart").components.last }
        try await performing.run()
        // At most the one that publishes the temporary file.
        #expect(fileSystem.calls(.rename).allSatisfy { $0.paths.last == performing.item.item.destination?.path })
        #expect(!fileSystem.calls(.rename).contains { $0.paths.first == performing.item.item.source?.path })
        #expect(try await memory.content("to/entry") == new)
        #expect(try await memory.content("from/entry") == nil)
    }

    // MARK: Copying

    @Test func aSinkThatPublishesGetsNoTemporaryName() async throws {
        let source = try await memory()
        try await source.put(new, at: "from/entry")
        let memory = try await memory(far, capabilities { $0.sinkPublishesAtomically = true })
        let destination = RecordingFileSystem(memory)
        let performing = try Performing(.copy, from: (source, "from/entry"), to: (destination, "to/entry"))
        let details = try await performing.run()
        #expect(details.tempName == nil)
        #expect(performing.saved.values.allSatisfy { $0.tempName == nil })
        #expect(destination.calls(.openWrite).map(\.paths) == [[try path("to/entry")]])
        #expect(destination.calls(.rename) == [])
        #expect(try await memory.content("to/entry") == new)
        #expect(try await source.content("from/entry") == new)
    }

    // MARK: Deleting

    @Test(arguments: [JobItem.Kind.file, .symlink])
    func aDeleteRemovesTheEntryItself(_ kind: JobItem.Kind) async throws {
        let memory = try await memory()
        try await memory.put(old, at: "to/target")
        if kind == .symlink {
            try await memory.createSymlink(at: path("from/entry"), target: "/to/target")
        } else {
            try await memory.put(new, at: "from/entry")
        }
        let performing = try Performing(.delete, kind, from: (memory, "from/entry"))
        try await performing.run()
        #expect(try await memory.names(in: "from") == [])
        #expect(try await memory.content("to/target") == old)
        // Once more: it is gone, which is what was wanted.
        try await performing.run()
    }

    @Test func aDeletedDirectoryIsRemovedWhenItFinishes() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/child")
        let fileSystem = RecordingFileSystem(memory)
        let performing = try Performing(.delete, .directory, from: (fileSystem, "from"))
        try await performing.run()
        #expect(fileSystem.calls == [])
        await #expect(throws: VFSError.directoryNotEmpty(try path("from"))) { try await performing.run(.finish) }
        try await memory.remove(path("from/child"))
        try await performing.run(.finish)
        #expect(try await !memory.exists("from"))
        try await performing.run(.finish)
    }

    @Test func removeManyIsOneCallAndReportsEachFailure() async throws {
        let memory = try await memory()
        for name in ["one", "denied", "two"] { try await memory.put(new, at: "from/\(name)") }
        await memory.deny(try path("from/denied"))
        let fileSystem = RecordingFileSystem(memory)
        let names = ["one", "denied", "missing", "two"]
        let items = try names.enumerated().map { index, name in
            item(
                .delete, from: Location(fileSystem: .local, path: try path("from/\(name)")), id: JobItemID(index + 1))
        }
        let failed = try await DataPath().removeMany(items, on: fileSystem)
        // What is not there is deleted.
        #expect(failed == [2: .permissionDenied(try path("from/denied"))])
        #expect(
            fileSystem.calls == [
                RecordingFileSystem.Call(operation: .removeMany, paths: try names.map { try path("from/\($0)") })
            ])
        #expect(try await memory.names(in: "from") == ["denied"])
    }

    @Test func aRemoveManyThatFailsAsAWholeThrows() async throws {
        let memory = try await memory()
        var fileSystem = RecordingFileSystem(memory)
        fileSystem.before = { _ in throw VFSError.connectionLost }
        let refusing = fileSystem
        let items = [item(.delete, from: Location(fileSystem: .local, path: try path("from/one")))]
        await #expect(throws: VFSError.connectionLost) {
            _ = try await DataPath().removeMany(items, on: refusing)
        }
    }

    // MARK: Trash

    @Test func trashKeepsWhereTheItemIsThen() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        let fileSystem = RecordingFileSystem(memory)
        let details = try await Performing(.trash, from: (fileSystem, "from/entry")).run()
        let resultPath = try path(".Trash/entry")
        #expect(details.resultPath == resultPath)
        #expect(fileSystem.calls.map(\.operation) == [.capabilities, .trash])
        #expect(try await memory.content(".Trash/entry") == new)
    }

    @Test func trashWithoutAReturnedPathIsDone() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        let details = try await Performing(.trash, from: (UnnamedTrash(wrapped: memory), "from/entry")).run()
        #expect(details.resultPath == nil)
        #expect(try await !memory.exists("from/entry"))
    }

    // MARK: Single entries

    @Test(arguments: [false, true])
    func makeDirectoryNeverMerges(isFile: Bool) async throws {
        let memory = try await memory()
        try await Performing(.makeDirectory, .directory, to: (memory, "to/new")).run()
        #expect(try await memory.stat(path("to/new"), followSymlinks: false).kind == .directory)

        if isFile {
            try await memory.put(old, at: "to/taken")
        } else {
            try await memory.createDirectory(path("to/taken"))
        }
        let performing = try Performing(.makeDirectory, .directory, to: (memory, "to/taken"))
        await #expect(throws: VFSError.alreadyExists(try path("to/taken"))) { try await performing.run() }
    }

    @Test func createFileMakesAnEmptyFileWithoutATemporaryName() async throws {
        let memory = try await memory()
        let fileSystem = RecordingFileSystem(memory)
        try await Performing(.createFile, to: (fileSystem, "to/new")).run()
        #expect(try await memory.content("to/new") == Data())
        #expect(
            fileSystem.calls(.openWrite) == [
                RecordingFileSystem.Call(operation: .openWrite, paths: [try path("to/new")], mode: .create)
            ])
        #expect(fileSystem.calls(.rename) == [])
        #expect(fileSystem.openStreams == 0)
    }

    @Test func createFileOnAnExistingNameLeavesTheFileAsItWas() async throws {
        let memory = try await memory()
        try await memory.put(old, at: "to/taken")
        let performing = try Performing(.createFile, to: (memory, "to/taken"))
        await #expect(throws: VFSError.alreadyExists(try path("to/taken"))) { try await performing.run() }
        #expect(try await memory.content("to/taken") == old)
    }

    @Test func aSinkThatCannotBeFinishedIsAborted() async throws {
        var fileSystem = RecordingFileSystem(try await memory())
        fileSystem.before = { if $0.operation == .finish { throw VFSError.insufficientSpace } }
        let performing = try Performing(.createFile, to: (fileSystem, "to/new"))
        await #expect(throws: VFSError.insufficientSpace) { try await performing.run() }
        #expect(fileSystem.openStreams == 0)
    }

    @Test func createSymlinkTakesTheTargetTextOfItsOwnLink() async throws {
        let memory = try await memory()
        var performing = try Performing(.createSymlink, .symlink, to: (memory, "to/second"))
        performing.operation = .createSymlink(links: [
            SymlinkSpec(at: Location(fileSystem: .local, path: try path("to/first")), target: "one"),
            SymlinkSpec(at: Location(fileSystem: .local, path: try path("to/second")), target: "../not there/./x"),
        ])
        try await performing.run()
        #expect(try await memory.stat(path("to/second"), followSymlinks: false).symlinkTarget == "../not there/./x")
        #expect(try await memory.names(in: "to") == ["second"])
        await #expect(throws: VFSError.alreadyExists(try path("to/second"))) { try await performing.run() }
    }

    @Test(arguments: [
        (JobItem.Action.createFile, Operation.openWrite), (.createSymlink, .createSymlink),
        (.makeDirectory, .createDirectory),
    ])
    private func aRefusalOfTheBackendGoesThroughUnchanged(_ action: JobItem.Action, _ operation: Operation) async throws
    {
        var fileSystem = RecordingFileSystem(try await memory())
        fileSystem.unsupported = [operation]
        var performing = try Performing(action, to: (fileSystem, "to/new"))
        performing.operation = .createSymlink(links: [
            SymlinkSpec(at: Location(fileSystem: .local, path: try path("to/new")), target: "elsewhere")
        ])
        await #expect(throws: VFSError.unsupported(operation: operation.rawValue)) { try await performing.run() }
    }

    @Test(arguments: RefusedChange.all)
    private func aRefusedAttributeIsNamed(_ refused: RefusedChange) async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        var performing = try Performing(
            .setAttributes, from: (memory.view(capabilities: refused.capabilities), "from/entry"))
        performing.operation = .setAttributes(targets: [], changes: refused.changes)
        await #expect(throws: VFSError.unsupported(operation: refused.field)) { try await performing.run() }
    }

    @Test func thePreviousAttributesAreSavedBeforeTheChange() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        let before = try await memory.stat(path("from/entry"), followSymlinks: false)

        for changes in [
            AttributeChanges(permissions: 0o600), AttributeChanges(modified: time),
            AttributeChanges(modified: time, permissions: 0o700),
        ] {
            let entry = try await memory.stat(path("from/entry"), followSymlinks: false)
            var fileSystem = RecordingFileSystem(memory)
            let saved = Recorder<Int>()
            var performing = try Performing(.setAttributes, from: (fileSystem, "from/entry"))
            fileSystem.before = { [details = performing.saved] in
                if $0.operation == .setAttributes { saved.append(details.values.count) }
            }
            performing.source = fileSystem
            performing.operation = .setAttributes(targets: [], changes: changes)
            let details = try await performing.run()

            let expected = AttributeChanges(
                modified: changes.modified == nil ? nil : entry.modified,
                permissions: changes.permissions == nil ? nil : entry.permissions?.mode)
            #expect(saved.values == [1])
            #expect(performing.saved.values.map(\.previousAttributes) == [expected])
            #expect(details.previousAttributes == expected)
            #expect(fileSystem.calls.map(\.operation) == [.stat, .setAttributes])
        }
        let after = try await memory.stat(path("from/entry"), followSymlinks: false)
        #expect(after.permissions?.mode == 0o700)
        #expect(after.modified?.seconds == time.seconds)
        #expect(after.modified != before.modified)
    }

    @Test func thePreviousAttributesOfAnEarlierAttemptStay() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/entry")
        let fileSystem = RecordingFileSystem(memory)
        var performing = try Performing(.setAttributes, from: (fileSystem, "from/entry"))
        performing.operation = .setAttributes(targets: [], changes: AttributeChanges(permissions: 0o600))
        var earlier = ItemDetails(performing.item)
        earlier.previousAttributes = AttributeChanges(permissions: 0o755)
        performing.item.apply(earlier)
        let details = try await performing.run()
        #expect(details.previousAttributes == earlier.previousAttributes)
        #expect(fileSystem.calls.map(\.operation) == [.setAttributes])
    }

    @Test func noPreviousAttributesAreKeptOfAServer() async throws {
        let memory = try await memory(far)
        try await memory.put(new, at: "from/entry")
        let fileSystem = RecordingFileSystem(memory)
        var performing = try Performing(.setAttributes, from: (fileSystem, "from/entry"))
        performing.operation = .setAttributes(targets: [], changes: AttributeChanges(permissions: 0o600))
        let details = try await performing.run()
        #expect(details.previousAttributes == nil)
        #expect(fileSystem.calls.map(\.operation) == [.setAttributes])
    }

    @Test func aRenameIsOneRenameThatReplacesNothing() async throws {
        let memory = try await memory()
        try await memory.put(new, at: "from/one")
        try await memory.put(old, at: "from/two")
        let fileSystem = RecordingFileSystem(memory)
        let taken = try Performing(.rename, from: (fileSystem, "from/one"), to: (fileSystem, "from/two"))
        await #expect(throws: VFSError.alreadyExists(try path("from/two"))) { try await taken.run() }
        #expect(try await memory.content("from/two") == old)

        let details = try await Performing(.rename, from: (fileSystem, "from/one"), to: (fileSystem, "from/three"))
            .run()
        #expect(details.wasServerSide)
        #expect(try await memory.content("from/three") == new)
        #expect(fileSystem.calls.map(\.operation) == [.rename, .rename])
        #expect(fileSystem.calls.allSatisfy { $0.overwrite == false })

        // A rename that is not possible is not made up for.
        let refusing = try withoutRename(of: "from/two", memory)
        let performing = try Performing(.rename, from: (refusing, "from/two"), to: (refusing, "from/four"))
        await #expect(throws: VFSError.unsupported(operation: "rename")) { try await performing.run() }
        #expect(refusing.calls.map(\.operation) == [.rename])
    }
}
