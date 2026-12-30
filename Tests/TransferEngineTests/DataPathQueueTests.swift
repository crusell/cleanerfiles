import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let content = Data("the new content".utf8)
private let old = Data("what was there before".utf8)

/// The calls that make something new at a destination, or move something to the Trash.
private let creatingOrTrashing: Set<FaultyFileSystem.Operation> = [
    .createDirectory, .openWrite, .createSymlink, .copyWithinFileSystem, .trash,
]

extension TestQueue {
    /// The connection is lost or has come back, and the queue is told.
    fileprivate func setConnection(of fileSystem: any FileSystem, _ isConnected: Bool) async throws {
        try await setStatus(of: fileSystem, isConnected: isConnected, in: sessions)
        await queue.sessionsChanged()
    }
}

/// Between two file systems, or within one.
private enum Route: CaseIterable, Sendable {
    case between, within
}

/// The tree of `TreeBuilder` with what that does not make: links, an empty folder and a file of several chunks.
private func randomTree(_ seed: UInt64) -> [TreeNode] {
    let folder = TreeNode.Content.directory([
        TreeNode("empty", .directory([])), TreeNode("none", .file(size: 0, seed: 1)),
    ])
    return linked(TreeBuilder.random(seed: seed) + [TreeNode("folder", folder)])
        + [TreeNode("large", .file(size: 600_000, seed: seed))]
}

/// Adds a link to each directory that is not empty.
private func linked(_ nodes: [TreeNode]) -> [TreeNode] {
    guard !nodes.isEmpty else { return [] }
    return nodes.map { node in
        guard case .directory(let children) = node.content else { return node }
        return TreeNode(name: node.name, content: .directory(linked(children)))
    } + [TreeNode("link", .symlink(target: "../not there/./x"))]
}

/// The queue with everything that is real but the file systems: transfers.md section 6 from the submitted job to the
/// bytes at the destination.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_DataPathQueue: SchedulerFixtures {
    /// With `nodes` in `from`, and an empty `to`.
    private func folders(_ nodes: [TreeNode], id: FileSystemID = .local) async throws -> InMemoryFileSystem {
        try await memory([TreeNode("from", .directory(nodes)), TreeNode("to", .directory([]))], id: id)
    }

    /// Every entry of `from`, as the targets of one job.
    private func everything(in fileSystem: InMemoryFileSystem) async throws -> [Location] {
        try await fileSystem.entries(path("from")).map { try .at("from/\($0.name.display)", on: fileSystem.id) }
    }

    private func sources(in fileSystem: InMemoryFileSystem) async throws -> [SourceRef] {
        try await everything(in: fileSystem).map { SourceRef(location: $0) }
    }

    private func isDone(_ ended: Ended) {
        #expect(ended.job.state == .completed)
        #expect(ended.job.counters.itemsDone == ended.items.count)
        #expect(ended.items.allSatisfy { $0.item.state == .done && $0.tempName == nil })
    }

    // MARK: Copy and move

    @Test(arguments: 1...6 as ClosedRange<UInt64>, Route.allCases)
    private func aCopiedTreeArrivesByteForByte(seed: UInt64, _ route: Route) async throws {
        let from = try await folders(randomTree(seed))
        let to = route == .within ? from : try await folders([], id: far)
        let before = try await from.tree("from")
        let recorded = RecordingFileSystem(to)
        try await withDataPath(route == .within ? recorded : from, recorded) { test in
            let ended = try await test.run(
                .copy(sources: try await sources(in: from), destinationDirectory: .at("to", on: to.id)))
            isDone(ended)
            #expect(ended.items.count == before.count)
            #expect(ended.job.counters.bytesDone == ended.job.counters.bytesTotal)
        }
        #expect(try await to.tree("to") == before)
        #expect(try await from.tree("from") == before)
        // Nothing is left under a temporary name, there or anywhere else.
        #expect(try await to.tree().keys.allSatisfy { !$0.hasSuffix(".cfmpart") && !$0.hasSuffix(".cfmold") })
        #expect(recorded.openStreams == 0)
    }

    @Test(arguments: 1...6 as ClosedRange<UInt64>, Route.allCases)
    private func aMovedTreeThatCannotBeRenamedIsRemovedAfterItsCopy(seed: UInt64, _ route: Route) async throws {
        let from = try await folders(randomTree(seed))
        let to = route == .within ? from : try await folders([], id: far)
        let before = try await from.tree("from")
        let removed = Recorder<String>()
        let removedTooEarly = Recorder<String>()
        var recorded = RecordingFileSystem(from)
        recorded.before = { call in
            guard let path = call.paths.first, path.components.first?.display == "from" else { return }
            // As between two volumes. The renames at the destination, which publish the files, are possible.
            if call.operation == .rename { throw VFSError.unsupported(operation: "rename") }
            if call.operation == .remove {
                let name = String(path.text.dropFirst("from/".count))
                removed.append(name)
                // Only this one: the others are being renamed meanwhile. An error must not reach the engine, for which
                // `notFound` says that the source is gone.
                let copy = try? await to.node(at: TransferEngineTests.path("to/" + name))
                if copy != before[name] { removedTooEarly.append(name) }
            }
        }
        let fileSystem = recorded
        try await withDataPath(fileSystem, route == .within ? fileSystem : to) { test in
            let ended = try await test.run(
                .move(sources: try await sources(in: from), destinationDirectory: .at("to", on: to.id)))
            isDone(ended)
            #expect(ended.items.count == before.count)
            #expect(ended.job.counters.bytesDone == ended.job.counters.bytesTotal)
        }
        #expect(removed.values.sorted() == before.keys.sorted())
        #expect(removedTooEarly.values == [])
        #expect(try await to.tree("to") == before)
        #expect(try await from.tree("from") == [:])
        #expect(fileSystem.openStreams == 0)
    }

    @Test func aMoveOnOneFileSystemIsOneRenameAndListsNothing() async throws {
        let memory = try await folders([TreeNode("folder", .directory(randomTree(1)))])
        let before = try await memory.tree("from")
        let recorded = RecordingFileSystem(memory)
        try await withDataPath(recorded) { test in
            let ended = try await test.run(
                .move(sources: [SourceRef(location: .at("from/folder"))], destinationDirectory: .at("to")))
            isDone(ended)
            #expect(ended.items.map(\.item.wasServerSide) == [true])
        }
        #expect(
            recorded.calls(.rename) == [
                RecordingFileSystem.Call(
                    operation: .rename, paths: [try path("from/folder"), try path("to/folder")], overwrite: false)
            ])
        #expect(recorded.calls(.list) == [])
        #expect(recorded.calls.filter { creatingOrTrashing.contains($0.operation) } == [])
        #expect(try await memory.tree("to") == before)
        #expect(try await memory.tree("from") == [:])
    }

    @Test(arguments: Route.allCases)
    private func aFailedChildOfAMoveStaysWithItsFolders(_ route: Route) async throws {
        let inner = TreeNode("b", .directory([small("denied"), small("fine")]))
        let link = TreeNode("link", .symlink(target: "other"))
        let from = try await folders([
            TreeNode("a", .directory([inner, small("other"), link])), TreeNode("c", .directory([small("file")])),
        ])
        var arrived = try await from.tree("from")
        arrived["a/b/denied"] = nil
        await from.deny(try path("from/a/b/denied"))
        let to = route == .within ? from : try await folders([], id: far)
        var recorded = RecordingFileSystem(from)
        recorded.before = { call in
            if call.operation == .rename, call.paths[0].components.first?.display == "from" {
                throw VFSError.unsupported(operation: "rename")
            }
        }
        let fileSystem = recorded
        try await withDataPath(fileSystem, route == .within ? fileSystem : to) { test in
            let ended = try await test.run(
                .move(sources: try await sources(in: from), destinationDirectory: .at("to", on: to.id)))
            #expect(ended.job.state == .completedWithErrors)
            #expect(
                errors(of: ended.items) == [
                    "from/a": .directoryNotEmpty(try path("from/a")),
                    "from/a/b": .directoryNotEmpty(try path("from/a/b")),
                    "from/a/b/denied": .permissionDenied(try path("from/a/b/denied")),
                ])
        }
        #expect(try await from.tree("from") == ["a": .directory, "a/b": .directory, "a/b/denied": .unreadable])
        #expect(try await to.tree("to") == arrived)
    }

    /// As through two mount points of one network folder, between which nothing can be renamed.
    @Test func nothingIsLostByAMoveIntoTheSameFolderUnderAnotherPath() async throws {
        let inner = TreeNode("b", .directory([small("file"), TreeNode("empty", .directory([]))]))
        let link = TreeNode("link", .symlink(target: "other"))
        let folder = TreeNode("a", .directory([inner, small("other"), link]))
        let memory = try await memory([
            TreeNode("from", .directory([folder, small("beside")])), TreeNode("to", .symlink(target: "from")),
        ])
        let before = try await memory.tree()
        var recorded = RecordingFileSystem(memory)
        recorded.before = { call in
            if call.operation == .rename, call.paths[0].components.first?.display == "from" {
                throw VFSError.unsupported(operation: "rename")
            }
        }
        let fileSystem = recorded
        try await withDataPath(fileSystem) { test in
            let ended = try await test.run(
                .move(sources: try await sources(in: memory), destinationDirectory: .at("to")), policy: .overwrite)
            // Each source is found to be itself, before anything in it moves. What the lister has found below them by
            // then is skipped with them.
            #expect(ended.job.state == .completed)
            #expect(ended.items.allSatisfy { $0.item.state == .skipped })
            let sources = ended.items.filter { $0.parentItemID == nil }
            #expect(sources.map(\.name).sorted() == ["a", "beside"])
            #expect(sources.allSatisfy { $0.item.warnings == [ItemWarning.sameFile] })
        }
        #expect(try await memory.tree() == before)
    }

    /// Of the items that are not done, by the path of their source.
    private func errors(of items: [TransferItem]) -> [String: VFSError?] {
        items.filter { $0.item.state != .done }
            .reduce(into: [:]) { $0[$1.item.source?.path.text ?? ""] = .some($1.item.lastError) }
    }

    @Test(arguments: [false, true])
    func aFolderDoesNotGoIntoItsOwnSubfolder(isMove: Bool) async throws {
        let sub = TreeNode("sub", .directory([small("a")]))
        let memory = try await folders([TreeNode("folder", .directory([sub]))])
        let before = try await memory.tree()
        let recorded = RecordingFileSystem(memory)
        try await withDataPath(recorded) { test in
            let sources = [SourceRef(location: try .at("from/folder"))]
            let directory = try Location.at("from/folder/sub")
            let ended = try await test.run(
                isMove
                    ? .move(sources: sources, destinationDirectory: directory)
                    : .copy(sources: sources, destinationDirectory: directory))
            #expect(ended.job.state == .failed)
            #expect(ended.items.map(\.item.lastError) == [.nameInvalid("folder")])
        }
        #expect(recorded.calls.filter { creatingOrTrashing.contains($0.operation) || $0.operation == .rename } == [])
        #expect(try await memory.tree() == before)
    }

    // MARK: Delete

    /// 2,135 files and links in 5 folders, and a file beside them.
    private var manyFiles: [TreeNode] {
        let folders = (0..<3).map { number in
            var children = (0..<700).map { small("f\($0)") }
            children += (0..<10).map { TreeNode("link\($0)", .symlink(target: "f\($0)")) }
            if number == 1 { children.append(TreeNode("sub", .directory((0..<5).map { small("s\($0)") }))) }
            return TreeNode("d\(number)", .directory(children))
        }
        return [TreeNode("folder", .directory(folders)), small("beside")]
    }

    @Test(arguments: [true, false])
    func aDeleteUsesRemoveManyWhereTheFileSystemHasIt(bulkRemove: Bool) async throws {
        let memory = try await folders(manyFiles)
        let before = try await memory.tree().filter { $0.key != "from" && $0.key != "to" }
        let directories = Set(before.filter { $0.value == .directory }.keys)
        let entries = Set(before.keys).subtracting(directories)
        #expect(entries.count > 2000)
        let denied = "from/folder/d1/sub/s2"
        let kept = ["from/folder", "from/folder/d1", "from/folder/d1/sub"]
        await memory.deny(try path(denied))

        let everythingIsListed = Gate()
        var recorded = RecordingFileSystem(memory.view(capabilities: capabilities { $0.bulkRemove = bulkRemove }))
        // The first call waits, so that enough is ready for a full one after it.
        recorded.before = { if $0.operation == .removeMany { await everythingIsListed.pass() } }
        let fileSystem = recorded
        try await withDataPath(fileSystem, runningItems: 1) { test in
            let job = try await test.queue.submit(
                JobSpec(operation: .delete(targets: [.at("from/folder"), .at("from/beside")])))
            try await test.items(of: job) { $0.count == before.count }
            everythingIsListed.open()
            #expect(try await test.end(of: job).state == .completedWithErrors)
            var expected: [String: VFSError?] = [denied: .permissionDenied(try path(denied))]
            for folder in kept { expected[folder] = .directoryNotEmpty(try path(folder)) }
            #expect(errors(of: try await test.queue.items(of: job)) == expected)
            #expect(await test.queue.wait { $0.isEmpty })
        }

        let single = fileSystem.calls(.remove).flatMap(\.paths).map(\.text)
        let calls = fileSystem.calls(.removeMany).map(\.paths)
        if bulkRemove {
            // None is larger, and the limit was reached.
            #expect(calls.map(\.count).max() == 1000)
            #expect(calls.flatMap(\.self).map(\.text).sorted() == entries.sorted())
            #expect(single.sorted() == directories.sorted())
        } else {
            #expect(calls == [])
            #expect(single.sorted() == entries.union(directories).sorted())
        }
        #expect(Set(try await memory.tree().keys) == Set(kept + [denied, "from", "to"]))
    }

    /// Nothing can be removed, so everything is copied, and each entry says that its original stays.
    @Test func aMoveFromAWhollyReadOnlyFileSystemCopiesEverythingAndKeepsIt() async throws {
        let memory = try await folders(fileFolderAndLink)
        let before = try await memory.tree("from")
        let to = try await folders([], id: far)
        let source = memory.view(capabilities: capabilities { $0.readOnly = true })
        try await withDataPath(source, to) { test in
            let ended = try await test.run(
                .move(sources: try await sources(in: memory), destinationDirectory: .at("to", on: far)))
            #expect(ended.job.state == .failed)
            #expect(ended.items.count == 6)
            // A folder stays because what is in it does.
            for item in ended.items {
                #expect(item.item.state == .failed)
                #expect(item.item.warnings == (item.item.kind == .directory ? [] : ["sourceNotRemoved"]))
            }
        }
        #expect(try await to.tree("to") == before)
        #expect(try await memory.tree("from") == before)
    }

    enum Removal: CaseIterable, Sendable { case delete, moveToAnotherFileSystem, moveWithinItsOwn }

    /// Like a bucket of S3: the root is read-only, so the folder in it stays, and nothing in it may go. Retry is no
    /// way around that.
    @Test(arguments: Removal.allCases)
    func aFolderThatCannotGoItselfKeepsEverything(_ removal: Removal) async throws {
        let memory = InMemoryFileSystem(capabilitiesAt: { path in
            capabilities { $0.readOnly = path.components.isEmpty }
        })
        let all = memory.view(capabilities: .inMemoryDefault)
        try await TreeBuilder.build(
            [TreeNode("bucket", .directory(fileFolderAndLink)), TreeNode("other", .directory([]))], in: .root, on: all)
        let before = try await all.tree()
        let to = try await folders([], id: far)
        let recorded = RecordingFileSystem(memory)
        let sources = [SourceRef(location: try .at("bucket"))]
        let operation: JobSpec.Operation =
            switch removal {
            case .delete: .delete(targets: [try .at("bucket")])
            case .moveToAnotherFileSystem: .move(sources: sources, destinationDirectory: try .at("to", on: far))
            case .moveWithinItsOwn: .move(sources: sources, destinationDirectory: try .at("other"))
            }
        try await withDataPath(recorded, to) { test in
            let ended = try await test.run(operation)
            isRefused(ended, with: .readOnly, topLevel: 1)
            _ = try await test.retry(ended.job.id)
            isRefused(try await test.ended(ended.job.id), with: .readOnly, topLevel: 1)
        }
        let changing: Set<FaultyFileSystem.Operation> = [.list, .remove, .removeMany, .rename]
        #expect(recorded.calls.filter { changing.contains($0.operation) } == [])
        #expect(try await all.tree() == before)
        #expect(try await to.tree("to") == [:])
    }

    /// Gone before the first batch of the listing, or after it.
    @Test(arguments: [0, 1])
    func aDeleteOfAFolderThatIsGoneWhenItIsListedEndsAsDone(batch: Int) async throws {
        let memory = try await folders([
            TreeNode("folder", .directory((0..<700).map { small("f\($0)") })), small("beside"),
        ])
        let gone = try path("from/folder")
        let source = HookedFileSystem(
            wrapped: memory,
            beforeBatch: { path, number in
                guard path == gone, number == batch else { return }
                // The job deletes the files of the first batch at the same time.
                for entry in try await memory.entries(gone) {
                    do { try await memory.remove(gone.appending(entry.name)) } catch VFSError.notFound {}
                }
                try await memory.remove(gone)
                throw VFSError.notFound(gone)
            })
        try await withDataPath(source) { test in
            isDone(try await test.run(.delete(targets: [.at("from")])))
        }
        #expect(try await memory.tree() == ["to": .directory])
    }

    // MARK: Pre-flight check (transfers.md section 6.4)

    /// The job has ended as refused.
    private func isRefused(_ ended: Ended, with error: VFSError, topLevel count: Int) {
        #expect(ended.job.state == .failed)
        let top = ended.items.filter { $0.parentItemID == nil }
        #expect(top.map(\.item.lastError) == Array(repeating: error, count: count))
        #expect(ended.items.allSatisfy { $0.item.state == .failed && $0.tempName == nil })
    }

    private var fileFolderAndLink: [TreeNode] {
        let sub = TreeNode("sub", .directory([small("b")]))
        return [
            small("file"), TreeNode("folder", .directory([small("a"), sub])),
            TreeNode("link", .symlink(target: "file")),
        ]
    }

    @Test func aCopyToAReadOnlyDestinationIsRefused() async throws {
        let from = try await folders(fileFolderAndLink)
        let to = try await folders([], id: far)
        let recorded = RecordingFileSystem(to.view(capabilities: capabilities { $0.readOnly = true }))
        try await withDataPath(from, recorded) { test in
            let ended = try await test.run(
                .copy(sources: try await sources(in: from), destinationDirectory: .at("to", on: far)))
            isRefused(ended, with: .readOnly, topLevel: 3)
        }
        #expect(recorded.calls.filter { creatingOrTrashing.contains($0.operation) } == [])
        #expect(recorded.writes == 0)
        #expect(try await to.tree("to") == [:])
    }

    /// Like the root of an S3 connection, where an entry would be a bucket: only the calls themselves say so.
    @Test(arguments: Route.allCases, [false, true])
    private func aCopyToWhereNothingCanBeCreatedIsRefused(
        _ route: Route, sinkPublishesAtomically: Bool
    ) async throws {
        let from = try await folders(fileFolderAndLink)
        let to = route == .within ? from : try await folders([], id: far)
        let refusal = VFSError.unsupported(operation: "create a bucket")
        var recorded = RecordingFileSystem(
            to.view(capabilities: capabilities { $0.sinkPublishesAtomically = sinkPublishesAtomically }))
        recorded.before = { if creatingOrTrashing.contains($0.operation) { throw refusal } }
        let fileSystem = recorded
        try await withDataPath(route == .within ? fileSystem : from, fileSystem) { test in
            let ended = try await test.run(
                .copy(sources: try await sources(in: from), destinationDirectory: .at("to", on: to.id)))
            isRefused(ended, with: refusal, topLevel: 3)
        }
        let creating = fileSystem.calls.filter { creatingOrTrashing.contains($0.operation) }
        #expect(Set(creating.map(\.operation)).isSuperset(of: [.createDirectory, .openWrite, .createSymlink]))
        // None for what is in the folder.
        #expect(creating.compactMap(\.paths.last).allSatisfy { $0.components.count == 2 })
        #expect(fileSystem.writes == 0)
        #expect(fileSystem.openStreams == 0)
        #expect(try await to.tree("to") == [:])
    }

    // MARK: Single entries and Trash

    @Test func eachOperationOnSingleEntriesRuns() async throws {
        let memory = try await folders([small("file"), small("trashed")])
        let mode = try await memory.stat(path("from/file"), followSymlinks: false).permissions?.mode
        try await withDataPath(memory) { test in
            isDone(try await test.run(.makeDirectory(at: .at("to/folder"))))
            isDone(try await test.run(.createFile(at: .at("to/empty"))))
            isDone(try await test.run(.createSymlink(links: [SymlinkSpec(at: .at("to/link"), target: "../x")])))

            let changed = try await test.run(
                .setAttributes(targets: [.at("from/file")], changes: AttributeChanges(permissions: 0o600)))
            isDone(changed)
            #expect(changed.items.map(\.item.previousAttributes) == [AttributeChanges(permissions: mode)])

            let pair = RenamePair(from: FileName(raw: Data("file".utf8)), to: FileName(raw: Data("renamed".utf8)))
            isDone(try await test.run(.renameBatch(directory: .at("from"), renames: [pair])))

            let trashed = try await test.run(.trash(targets: [.at("from/trashed")]))
            isDone(trashed)
            #expect(trashed.items.map(\.item.resultPath) == [try path(".Trash/trashed")])
        }
        let file = Node.file(SeededContent(seed: 1).bytes(at: 0, count: 10))
        #expect(try await memory.tree("to") == ["folder": .directory, "empty": .file(Data()), "link": .link("../x")])
        #expect(try await memory.tree("from") == ["renamed": file])
        #expect(try await memory.tree(".Trash") == ["trashed": file])
        #expect(mode != 0o600)
        #expect(try await memory.stat(path("from/renamed"), followSymlinks: false).permissions?.mode == 0o600)
    }

    // MARK: Existing files

    @Test(arguments: Route.allCases, [ConflictPolicy.ask, .overwrite])
    private func anExistingFileIsReplacedOnlyIfTheJobSaysSo(_ route: Route, _ policy: ConflictPolicy) async throws {
        let from = try await folders([])
        try await from.put(content, at: "from/file")
        let to = route == .within ? from : try await folders([], id: far)
        try await to.put(old, at: "to/file")
        try await withDataPath(from, to) { test in
            let copy = JobSpec.Operation.copy(
                sources: try await sources(in: from), destinationDirectory: try .at("to", on: to.id))
            if policy == .overwrite { return isDone(try await test.run(copy, policy: policy)) }
            let job = try await test.queue.submit(JobSpec(operation: copy, conflictPolicy: policy))
            _ = try await test.settled(job)
            let conflict = try await test.conflicts(1)[0]
            #expect(conflict.kind == .fileExists)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.needsDecision])
            #expect(try await to.tree("to") == ["file": .file(old)])
            try await test.answer(conflict, .skip)
            #expect(try await test.ended(job).job.state == .completed)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.skipped])
        }
        #expect(try await to.tree("to") == ["file": .file(policy == .overwrite ? content : old)])
        #expect(try await from.tree("from") == ["file": .file(content)])
    }

    // MARK: Pause and cancel

    private static let largeSize = 1 << 20
    private static let stopsAt = 300_000

    /// `one` and `two` in `from`, an old `x` at the destination, a gate in the middle of each file that is written,
    /// and one before each removal at the destination.
    private func withLargeFiles(
        _ body: (_ to: RecordingFileSystem, _ inFile: Gate, _ beforeRemoval: Gate, TestQueue) async throws -> Void
    ) async throws {
        let from = try await folders([
            TreeNode("one", .file(size: UInt64(Self.largeSize), seed: 1)),
            TreeNode("two", .file(size: UInt64(Self.largeSize), seed: 2)),
        ])
        let memory = try await folders([], id: far)
        try await memory.put(old, at: "to/x")
        let (inFile, beforeRemoval) = (Gate(), Gate())
        let hook = FaultyFileSystem.Fault.hook(.write, atBytes: UInt64(Self.stopsAt), { await inFile.pass() })
        var recorded = RecordingFileSystem(FaultyFileSystem(memory, faults: [hook]))
        recorded.before = { if $0.operation == .remove { await beforeRemoval.pass() } }
        let to = recorded
        try await withDataPath(from, to) { try await body(to, inFile, beforeRemoval, $0) }
        #expect(to.openStreams == 0)
    }

    private func copyToX(_ name: String) throws -> JobSpec {
        let source = SourceRef(location: try .at("from/\(name)"), newName: FileName(raw: Data("x".utf8)))
        return JobSpec(
            operation: .copy(sources: [source], destinationDirectory: try .at("to", on: far)),
            conflictPolicy: .overwrite)
    }

    private func large(seed: UInt64) -> Node { .file(SeededContent(seed: seed).bytes(at: 0, count: Self.largeSize)) }

    /// The old file is as it was, beside an unfinished copy.
    private func hasPart(_ to: RecordingFileSystem) async throws {
        let tree = try await to.tree("to")
        #expect(tree.keys.sorted() == [".x.cfmpart", "x"])
        #expect(tree["x"] == .file(old))
        guard case .file(let part) = tree[".x.cfmpart"] else { return }
        #expect(part.count >= Self.stopsAt && part.count < Self.largeSize)
    }

    /// Pauses `job` in the middle of its file.
    private func pause(_ job: JobID, at inFile: Gate, _ to: RecordingFileSystem, in test: TestQueue) async throws {
        await inFile.reached()
        try await test.queue.pause(job)
        inFile.open()
        #expect(try await test.item(of: job, in: .paused).tempName?.display == ".x.cfmpart")
        #expect(await test.queue.wait { $0.runs.isEmpty })
        try await hasPart(to)
    }

    @Test func aPausedCopyKeepsItsPartAndIsCompleteAfterResume() async throws {
        try await withLargeFiles { to, inFile, beforeRemoval, test in
            beforeRemoval.open()
            let job = try await test.queue.submit(copyToX("one"))
            try await pause(job, at: inFile, to, in: test)
            #expect(to.calls(.remove) == [])
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await to.tree("to") == ["x": large(seed: 1)])
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test(arguments: [true, false])
    func aCancelledCopyLeavesTheOldFileBeforeOthersWriteThere(isPaused: Bool) async throws {
        try await withLargeFiles { to, inFile, beforeRemoval, test in
            let first = try await test.queue.submit(copyToX("one"))
            if isPaused { try await pause(first, at: inFile, to, in: test) } else { await inFile.reached() }
            let second = try await test.queue.submit(copyToX("two"))
            try await test.items(of: second) { $0.count == 1 }
            try await test.queue.cancel(first)

            // The clean-up has begun and cannot go on. The second has a slot, and does not start.
            await beforeRemoval.reached()
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(try await test.queue.names(.pending, of: second) == ["two"])
            #expect(to.calls(.openWrite).count == 1)
            try await hasPart(to)

            // Held back once more, to see what the first has left.
            try await test.queue.pause(second)
            beforeRemoval.open()
            #expect(await test.queue.wait { $0.claims.isEmpty })
            #expect(try await to.tree("to") == ["x": .file(old)])
            #expect(try await test.queue.items(of: first).map(\.item.state) == [.cancelled])
            #expect(try await test.queue.items(of: first).map(\.tempName) == [nil])

            inFile.open()
            try await test.queue.resume(second)
            #expect(try await test.end(of: second).state == .completed)
            #expect(try await to.tree("to") == ["x": large(seed: 2)])
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test func aResumedCopyGoesOnWhereItsPartEnds() async throws {
        try await withLargeFiles { to, inFile, beforeRemoval, test in
            beforeRemoval.open()
            let job = try await test.queue.submit(copyToX("one"))
            try await pause(job, at: inFile, to, in: test)
            let length = try #require(await to.stat(path("to/.x.cfmpart"), followSymlinks: false).size)
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(to.calls(.openWrite).map(\.mode) == [.create, .resume(at: length)])
            #expect(try await to.tree("to") == ["x": large(seed: 1)])
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    /// `one` in `from`, and a destination whose sink publishes on finish and keeps the parts of an upload.
    private func foldersForAnUpload() async throws -> (from: InMemoryFileSystem, to: InMemoryFileSystem) {
        let from = try await folders([TreeNode("one", .file(size: UInt64(Self.largeSize), seed: 1))])
        let to = try await folders([], id: far)
        return (from, to.view(capabilities: capabilities { $0.sinkPublishesAtomically = true }))
    }

    /// The item has a run, and is cancelled before it starts an upload: the clean-up must not take the one that is there.
    @Test func aCancelledCopyThatStartedNoUploadLeavesAForeignOne() async throws {
        let (from, memory) = try await foldersForAnUpload()
        let key = try path("to/x")
        let foreign = try await memory.leaveUpload(
            SeededContent(seed: 3).bytes(at: 0, count: 2 * 64 * 1024), at: "to/x", mode: .create)

        let atFinalName = Gate()
        var recorded = RecordingFileSystem(memory)
        recorded.before = { if $0.operation == .stat, $0.paths == [key] { await atFinalName.pass() } }
        let to = recorded
        try await withDataPath(from, to) { test in
            let job = try await test.queue.submit(copyToX("one"))
            await atFinalName.reached()
            try await test.item(of: job, in: .running)
            let asked = to.calls(.capabilities).count
            try await test.queue.cancel(job)
            atFinalName.open()
            #expect(await test.queue.wait { $0.isEmpty })
            // The run does not ask again: this is the clean-up, in `ItemCopy.discard`.
            #expect(to.calls(.capabilities).count > asked)
            #expect(try await !test.item(of: job, in: .cancelled).isDirectPartial)
        }
        #expect(try await memory.resumableWriteOffset(key, uploadID: foreign) == 2 * 64 * 1024)
        #expect(to.calls(.openWrite).isEmpty)
        #expect(to.openStreams == 0)
    }

    @Test(arguments: [true, false])
    func aCancelledCopyRemovesItsOwnUpload(isPaused: Bool) async throws {
        let (from, memory) = try await foldersForAnUpload()
        let key = try path("to/x")
        let foreign = try await memory.leaveUpload(
            SeededContent(seed: 3).bytes(at: 0, count: 2 * 64 * 1024), at: "to/x", mode: .create)
        let inFile = Gate()
        let hook = FaultyFileSystem.Fault.hook(.write, atBytes: UInt64(Self.stopsAt), { await inFile.pass() })
        let to = RecordingFileSystem(FaultyFileSystem(memory, faults: [hook]))
        try await withDataPath(from, to) { test in
            let job = try await test.queue.submit(copyToX("one"))
            await inFile.reached()
            // At least one part.
            #expect(to.bytesWritten >= 64 * 1024)
            if isPaused {
                try await test.queue.pause(job)
                inFile.open()
                #expect(try await test.item(of: job, in: .paused).isDirectPartial)
                #expect(await test.queue.wait { $0.runs.isEmpty })
            }
            try await test.queue.cancel(job)
            inFile.open()
            #expect(await test.queue.wait { $0.isEmpty })
            let item = try await test.item(of: job, in: .cancelled)
            #expect(!item.isDirectPartial && item.uploadID == nil)
        }
        // The second opening is the one that drops the parts, and there is none without them.
        #expect(to.calls(.openWrite).map(\.mode) == [.create, .truncate])
        let own = try #require(to.options.last?.uploadID)
        #expect(try await memory.resumableWriteOffset(key, uploadID: own) == nil)
        #expect(try await memory.resumableWriteOffset(key, uploadID: foreign) == 2 * 64 * 1024)
        #expect(try await memory.tree("to") == [:])
        #expect(to.openStreams == 0)
    }

    // MARK: A lost connection

    @Test(arguments: [false, true])
    func aConnectionLostInTheMiddleOfAReplacementLosesNoFile(isCancelled: Bool) async throws {
        let from = try await folders([])
        try await from.put(content, at: "from/x")
        let memory = try await folders([], id: far)
        try await memory.put(old, at: "to/x")
        // The second rename, and the attempt to take back the first.
        let faulty = FaultyFileSystem(
            memory.view(capabilities: capabilities { $0.atomicRename = false }),
            faults: [2, 3].map { .failCall(.rename, number: $0, with: .connectionLost) })
        let atSecondRename = Gate()
        let final = try path("to/x")
        var recorded = RecordingFileSystem(faulty)
        recorded.before = { call in
            if call.operation == .rename, call.paths[1] == final { await atSecondRename.pass() }
        }
        let to = recorded
        try await withDataPath(from, to) { test in
            let job = try await test.queue.submit(copyToX("x"))
            await atSecondRename.reached()
            try await test.setConnection(of: to, false)
            atSecondRename.open()
            let item = try await test.item(of: job, in: .waitingForConnection)

            // Both faults have fired: the final name is empty, and both files are there.
            #expect(to.calls(.rename).count == 3)
            #expect(item.step == .replacing)
            #expect(try await memory.tree("to") == [".x.cfmold": .file(old), ".x.cfmpart": .file(content)])

            if isCancelled { try await test.queue.cancel(job) }
            #expect(to.calls(.rename).count == 3)
            #expect(to.calls(.remove) == [])
            try await test.setConnection(of: to, true)
            if !isCancelled { await test.passBackOff() }
            #expect(try await test.end(of: job).state == (isCancelled ? .cancelled : .completed))
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(try await test.queue.items(of: job).map(\.step) == [.none])
            #expect(try await test.queue.items(of: job).map(\.tempName) == [nil])
        }
        #expect(try await memory.tree("to") == ["x": .file(isCancelled ? old : content)])
        #expect(to.openStreams == 0)
    }

    @Test func aCopyThatLosesItsConnectionGoesOnFromItsPart() async throws {
        let from = try await folders([TreeNode("one", .file(size: UInt64(Self.largeSize), seed: 1))])
        let memory = try await folders([], id: far)
        try await memory.put(old, at: "to/x")
        let inFile = Gate()
        let twoChunks = UInt64(2 * ItemCopy.chunkSize)
        // The third write of all, so it does not fail again in the second run.
        let faulty = FaultyFileSystem(
            memory,
            faults: [
                .hook(.write, atBytes: twoChunks, { await inFile.pass() }),
                .failCall(.write, number: 3, with: .connectionLost),
            ])
        let to = RecordingFileSystem(faulty)
        try await withDataPath(from, to) { test in
            let job = try await test.queue.submit(copyToX("one"))
            await inFile.reached()
            try await test.setConnection(of: to, false)
            inFile.open()
            try await test.item(of: job, in: .waitingForConnection)
            #expect(try await memory.stat(path("to/.x.cfmpart"), followSymlinks: false).size == twoChunks)
            #expect(try await memory.content("to/x") == old)

            try await test.setConnection(of: to, true)
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(await test.queue.wait { $0.isEmpty })
        }
        #expect(to.calls(.openWrite).map(\.mode) == [.create, .resume(at: twoChunks)])
        #expect(to.bytesWritten == UInt64(Self.largeSize))
        #expect(try await memory.tree("to") == ["x": large(seed: 1)])
        #expect(to.openStreams == 0)
    }
}
