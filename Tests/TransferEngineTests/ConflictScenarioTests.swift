import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

// Whole jobs whose conflicts depend on each other: the real queue and `DataPath` on file systems in memory.

private typealias Tree = [String: Node]

private func text(_ content: String) -> Node { .file(Data(content.utf8)) }

extension TransferItem {
    fileprivate var sourceText: String { item.source?.path.text ?? "" }
}

extension [TransferItem] {
    fileprivate func item(_ source: String) throws -> TransferItem {
        try #require(first { $0.sourceText == source }, "\(source)")
    }

    /// By the path of the source.
    fileprivate var states: [String: JobItem.State] {
        reduce(into: [:]) { $0[$1.sourceText] = $1.item.state }
    }

    /// Of the items that have any.
    fileprivate var warnings: [String: [String]] {
        filter { !$0.item.warnings.isEmpty }.reduce(into: [:]) { $0[$1.sourceText] = $1.item.warnings }
    }

    fileprivate var errors: [String: VFSError] {
        reduce(into: [:]) { $0[$1.sourceText] = $1.item.lastError }
    }
}

extension TestQueue {
    /// The first `count` questions, by the path of the source.
    fileprivate func questions(_ count: Int, of job: JobID) async throws -> [String: Conflict] {
        let conflicts = try await conflicts(count)
        let items = try await queue.items(of: job)
        return conflicts.filter { $0.jobID == job }.reduce(into: [:]) { result, conflict in
            result[items.first { $0.item.id == conflict.itemID }?.sourceText ?? ""] = conflict
        }
    }

    /// The queue is told.
    fileprivate func setConnected(_ isConnected: Bool, _ fileSystems: Set<FileSystemID>) async {
        for id in fileSystems { sessions.setStatus(of: id, isConnected: isConnected, slots: 4) }
        await queue.sessionsChanged()
    }
}

/// How a folder gets to its destination.
private enum Way: CaseIterable, Sendable {
    case copyBetween, moveBetween
    /// On one file system, by rename.
    case rename
    /// On one file system that cannot rename out of the source folder, as between two volumes.
    case moveWithoutRename

    static let moves = [Way.moveBetween, .rename, .moveWithoutRename]

    var isMove: Bool { self != .copyBetween }
    var isOneFileSystem: Bool { self == .rename || self == .moveWithoutRename }

    func operation(_ sources: [Location], into directory: Location) -> JobSpec.Operation {
        let sources = sources.map { SourceRef(location: $0) }
        return isMove
            ? .move(sources: sources, destinationDirectory: directory)
            : .copy(sources: sources, destinationDirectory: directory)
    }
}

/// `from` with what is transferred, and `to` with what is there already.
private struct Folders {
    let way: Way
    let memoryFrom: InMemoryFileSystem
    let memoryTo: InMemoryFileSystem
    /// What the job uses. Hooks have to be set before `from` is read.
    var to: RecordingFileSystem
    private let recordedFrom: RecordingFileSystem

    var from: RecordingFileSystem { way.isOneFileSystem ? to : recordedFrom }

    init(
        _ way: Way, _ source: Tree, _ existing: Tree, _ capabilities: Capabilities = .inMemoryDefault,
        far: FileSystemID
    ) async throws {
        self.way = way
        memoryFrom = InMemoryFileSystem(id: .local)
        memoryTo = way.isOneFileSystem ? memoryFrom : InMemoryFileSystem(id: far, capabilities: capabilities)
        try await memoryFrom.make(under("from", source))
        try await memoryTo.make(under("to", existing))
        recordedFrom = RecordingFileSystem(memoryFrom)
        to = RecordingFileSystem(memoryTo)
        if way == .moveWithoutRename {
            to.before = { call in
                if call.operation == .rename, call.paths[0].components.first?.display == "from" {
                    throw VFSError.unsupported(operation: "rename")
                }
            }
        }
    }

    func operation(_ names: String...) throws -> JobSpec.Operation {
        way.operation(
            try names.map { try .at("from/\($0)", on: memoryFrom.id) }, into: try .at("to", on: memoryTo.id))
    }

    func sourceTree() async throws -> Tree { try await memoryFrom.tree("from") }
    func destinationTree() async throws -> Tree { try await memoryTo.tree("to") }
}

// MARK: Two routes

/// One server or volume, `share` of which is seen by two routes.
private enum SecondRoute: CaseIterable, Sendable {
    case connections, mountPoints, firmlink

    func locations(_ store: InMemoryFileSystem) throws -> TwoRoutes {
        switch self {
        case .connections:
            let share = try path("share")
            return TwoRoutes(
                near: .connection(to: store), far: .connection(to: store, lockedInto: share), nearPrefix: "share/",
                farPrefix: "")
        case .mountPoints:
            let mounts = AliasedFileSystem.mounts(
                of: try path("share"), in: store, at: try path("Volumes/share"), try path("Volumes/share-1"))
            return TwoRoutes(near: mounts, far: mounts, nearPrefix: "Volumes/share/", farPrefix: "Volumes/share-1/")
        case .firmlink:
            let both = AliasedFileSystem.firmlink(at: try path("System/Volumes/Data"), in: store)
            return TwoRoutes(near: both, far: both, nearPrefix: "System/Volumes/Data/share/", farPrefix: "share/")
        }
    }
}

private struct TwoRoutes {
    private(set) var near: AliasedFileSystem
    private(set) var far: AliasedFileSystem
    let nearPrefix: String
    let farPrefix: String

    var fileSystems: [any FileSystem] { near.id == far.id ? [near] : [near, far] }
    var ids: Set<FileSystemID> { [near.id, far.id] }

    /// Below `share`, as the sources are seen.
    func source(_ text: String) throws -> Location { try .at(nearPrefix + text, on: near.id) }
    /// Below `share`, as the destination is seen.
    func destination(_ text: String) throws -> Location { try .at(farPrefix + text, on: far.id) }

    mutating func before(_ hook: @escaping @Sendable (AliasedFileSystem.Call) async throws -> Void) {
        near.before = hook
        far.before = hook
    }

    func operation(move: Bool, _ sources: String..., into directory: String) throws -> JobSpec.Operation {
        let way = move ? Way.moveBetween : .copyBetween
        return way.operation(try sources.map(source), into: try destination(directory))
    }
}

private func withDataPath(_ routes: TwoRoutes, _ body: (TestQueue) async throws -> Void) async throws {
    let sessions = FakeSessions(routes.fileSystems)
    for id in routes.ids { sessions.setStatus(of: id) }
    try await withQueue(sessions: sessions, itemPerformer: DataPath(), body)
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsScenarios: SchedulerFixtures {
    private func isEmpty(_ test: TestQueue) async -> Bool { await test.queue.wait { $0.isEmpty } }

    private func store(_ share: Tree, _ change: (inout Capabilities) -> Void = { _ in }) async throws
        -> InMemoryFileSystem
    {
        let store = InMemoryFileSystem(capabilities: capabilities(change))
        try await store.make(under("share", share))
        return store
    }

    // MARK: - Merging moves

    private static let moved: Tree = [
        "top": .directory, "top/a": text("a"), "top/b": text("b"), "top/link": .link("a"),
        "top/own": .directory, "top/own/f": text("f"),
        "top/sub": .directory, "top/sub/c": text("c"), "top/sub/d": text("d"),
        "top/sub/deep": .directory, "top/sub/deep/e": text("e"),
    ]
    private static let present: Tree = [
        "top": .directory, "top/b": text("B"), "top/kept": text("K"), "top/sub": .directory,
        "top/sub/d": text("D"), "top/sub/deep": .directory, "top/sub/kept": .directory, "top/sub/kept/k": text("K"),
    ]

    /// What happens to `b` and `sub/d`, which are on both sides.
    private enum Both: CaseIterable, Sendable {
        case replacedByPolicy, skippedByPolicy, skippedByAnswer, renamedByAnswer

        var policy: ConflictPolicy {
            switch self {
            case .replacedByPolicy: .overwrite
            case .skippedByPolicy: .overwriteIfNewer
            case .skippedByAnswer, .renamedByAnswer: .ask
            }
        }

        var isSkipped: Bool { self == .skippedByPolicy || self == .skippedByAnswer }
    }

    @Test(arguments: Way.moves, Both.allCases)
    private func aMovedFolderMergesChildByChild(_ way: Way, _ both: Both) async throws {
        let folders = try await Folders(way, Self.moved, Self.present, far: far)
        let long = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        for name in ["from/top/b", "from/top/sub/d"] {
            try await folders.memoryFrom.setAttributes(path(name), AttributeChanges(modified: long))
        }
        try await withDataPath(folders.from, folders.to) { test in
            let job = try await test.queue.submit(
                JobSpec(operation: try folders.operation("top"), conflictPolicy: both.policy))
            if both.policy == .ask {
                let folder = try await test.conflicts(1)[0]
                #expect(folder.kind == .directoryExists)
                try await test.answer(folder, .merge)
                // `sub` and `deep` are not asked about.
                let questions = try await test.conflicts(3)
                #expect(questions.dropFirst().map(\.kind) == [.fileExists, .fileExists])
                try await test.answer(questions[1], both.isSkipped ? .skip : .keepBoth, applyToAll: true)
            }
            let ended = try await test.ended(job)

            #expect(ended.job.state == .completed)
            #expect(test.conflicts.value.count == (both.policy == .ask ? 3 : 0))
            let shared = ["from/top/b", "from/top/sub/d"]
            // A folder that is moved by one rename has no items below it.
            var expected = Self.moved.keys.reduce(into: [String: JobItem.State]()) { $0["from/\($1)"] = .done }
            if way == .rename { expected["from/top/own/f"] = nil }
            if both.isSkipped { for name in shared { expected[name] = .skipped } }
            #expect(ended.items.states == expected)
            let kept = [ItemWarning.sourceNotRemoved]
            #expect(ended.items.warnings == (both.isSkipped ? ["from/top": kept, "from/top/sub": kept] : [:]))
        }

        var arrived = Self.present
        for (name, node) in Self.moved where !["top/b", "top/sub/d"].contains(name) { arrived[name] = node }
        var left: Tree = [:]
        switch both {
        case .replacedByPolicy:
            arrived["top/b"] = text("b")
            arrived["top/sub/d"] = text("d")
        case .renamedByAnswer:
            arrived["top/b 2"] = text("b")
            arrived["top/sub/d 2"] = text("d")
        case .skippedByPolicy, .skippedByAnswer:
            left = ["top": .directory, "top/b": text("b"), "top/sub": .directory, "top/sub/d": text("d")]
        }
        #expect(try await folders.destinationTree() == arrived)
        #expect(try await folders.sourceTree() == left)
        if way == .rename {
            // Nothing was read or written.
            for operation in [FaultyFileSystem.Operation.openRead, .openWrite, .copyWithinFileSystem] {
                #expect(folders.to.calls(operation) == [])
            }
            #expect(folders.to.calls(.list).map(\.paths[0].text) == ["from/top", "from/top/sub", "from/top/sub/deep"])
        }
    }

    // MARK: - Keep both on a folder

    private static let large = Data(repeating: 7, count: 600_000)

    /// Several levels, and more in the first one than two batches of the lister hold.
    private static let many: Tree = {
        var tree: Tree = [
            "top": .directory, "top/0": .file(large), "top/a": .directory, "top/a/b": .directory,
            "top/a/b/c": .directory, "top/a/b/c/x": text("x"), "top/z": .directory, "top/z/y": .directory,
            "top/z/y/w": text("w"),
        ]
        for number in 1...1100 { tree["top/f\(number)"] = text("\(number)") }
        return tree
    }()
    private static let old: Tree = [
        "top": .directory, "top/0": text("old"), "top/f1": text("old"), "top/a": .directory, "top/a/b": text("old"),
    ]

    /// Lets the folder find its name taken only when the lister has saved its first batch, and lets the lister go on
    /// only when the folder has its new name.
    private func heldBack(
        _ folders: inout Folders, _ queues: Watched<TransferQueue?>
    ) -> HookedFileSystem {
        let hasBatch = Watched(false)
        let isRenamed = Watched(false)
        let target = "to/top"
        let inner = folders.to.before
        folders.to.before = { call in
            try await inner(call)
            switch (call.operation, call.paths.last?.text) {
            case (.createDirectory, target):
                while let queue = queues.value, try await queue.jobs().first?.counters.itemsTotal ?? 0 < 500 {
                    await Task.yield()
                }
                hasBatch.update { $0 = true }
            // Nobody but the folder with its new name does this.
            case (.createDirectory, target + " 2"): isRenamed.update { $0 = true }
            default: break
            }
        }
        return HookedFileSystem(
            wrapped: folders.memoryFrom,
            beforeBatch: { directory, number in
                if directory.text == "from/top", number == 1 { await isRenamed.wait { $0 } }
            })
    }

    @Test(arguments: [Way.copyBetween, .moveBetween])
    private func keepBothTakesALargeFolderToItsNewName(_ way: Way) async throws {
        var folders = try await Folders(way, Self.many, Self.old, far: far)
        let queues = Watched<TransferQueue?>(nil)
        let from = heldBack(&folders, queues)
        try await withDataPath(from, folders.to) { test in
            queues.update { $0 = test.queue }
            let ended = try await test.run(folders.operation("top"), policy: .keepBoth)

            #expect(ended.job.state == .completed)
            #expect(ended.items.count == Self.many.count)
            #expect(ended.items.allSatisfy { $0.item.state == .done })
            for item in ended.items where item.parentItemID != nil {
                #expect(item.item.destination?.path.text.hasPrefix("to/top 2/") == true)
                #expect(item.item.resultPath == nil)
            }
            #expect(try ended.items.item("from/top").item.resultPath == (try path("to/top 2")))
            #expect(test.conflicts.value == [])
        }
        try await expectBoth(folders, Self.many)
        #expect(try await folders.sourceTree() == (way.isMove ? [:] : Self.many))
    }

    /// Beside `top`, which is as it was, `top 2` holds `tree`.
    private func expectBoth(_ folders: Folders, _ tree: Tree) async throws {
        var expected = Self.old
        for (name, node) in tree { expected["top 2" + name.dropFirst("top".count)] = node }
        #expect(try await folders.destinationTree() == expected)
    }

    /// Here the item finds out first that it cannot be renamed, and only then that its name is taken.
    @Test func keepBothOfAFolderThatCannotBeRenamed() async throws {
        let folders = try await Folders(.moveWithoutRename, Self.many, Self.old, far: far)
        try await withDataPath(folders.to) { test in
            let ended = try await test.run(folders.operation("top"), policy: .keepBoth)
            #expect(ended.job.state == .completed)
        }
        try await expectBoth(folders, Self.many)
        #expect(try await folders.sourceTree() == [:])
    }

    /// In the middle of the first file, whose data is there under its temporary name.
    @Test func aCancelledKeepBothLeavesNothingUnfinished() async throws {
        var folders = try await Folders(.copyBetween, Self.many, Self.old, far: far)
        let from = heldBack(&folders, Watched(nil))
        let inFile = Gate()
        let hooked = RecordingFileSystem(
            FaultyFileSystem(folders.to, faults: [.hook(.write, atBytes: 300_000, { await inFile.pass() })]))
        try await withDataPath(from, hooked) { test in
            let job = try await test.queue.submit(
                JobSpec(operation: folders.operation("top"), conflictPolicy: .keepBoth))
            await inFile.reached()
            #expect(try await folders.memoryTo.stat(path("to/top 2/.0.cfmpart"), followSymlinks: false).kind == .file)
            try await test.queue.cancel(job)
            inFile.open()
            #expect(try await test.end(of: job).state == .cancelled)
            #expect(await isEmpty(test))
        }
        let left = try await folders.destinationTree()
        #expect(left.filter { !$0.key.hasPrefix("top 2") } == Self.old)
        let arrived = left.filter { $0.key.hasPrefix("top 2/") }
        #expect(arrived.allSatisfy { Self.many["top/" + $0.key.dropFirst("top 2/".count)] == $0.value })
        #expect(arrived["top 2/0"] == nil)
        #expect(try await folders.sourceTree() == Self.many)
    }

    // MARK: - Two spellings of one name

    /// The first of the two is found first.
    enum Spellings: CaseIterable, Sendable {
        case letterCase, form

        var names: [String] { self == .letterCase ? ["README", "Readme"] : ["cafe\u{301}", "caf\u{e9}"] }
    }

    /// Folders come before what is in them. A `Tree` would take two forms of a name for one.
    private typealias Paths = [(path: String, node: Node)]

    /// Both names, the first with `1` and the second with `2`.
    private func spelled(_ spellings: Spellings, isFolder: Bool, isNested: Bool) -> Paths {
        let prefix = isNested ? "top/" : ""
        let both = zip(spellings.names, ["1", "2"]).flatMap { name, content -> Paths in
            isFolder
                ? [(prefix + name, .directory), (prefix + name + "/in", text(content))]
                : [(prefix + name, text(content))]
        }
        return (isNested ? [("top", .directory)] : []) + both
    }

    /// Without the second name, or with `newName` in its place.
    private func onlyFirst(_ paths: Paths, _ spellings: Spellings, newName: String? = nil) -> Paths {
        let second = Data(spellings.names[1].utf8)
        return paths.compactMap { path, node in
            var components = path.split(separator: "/").map(String.init)
            guard let index = components.firstIndex(where: { Data($0.utf8) == second }) else { return (path, node) }
            guard let newName else { return nil }
            components[index] = newName
            return (components.joined(separator: "/"), node)
        }
    }

    /// Everything below `folder`, by the bytes of its path.
    private func contents(of fileSystem: InMemoryFileSystem, _ folder: String) async throws -> [Data: Node] {
        var result: [Data: Node] = [:]
        for entry in try await fileSystem.entries(path(folder)) {
            let name = folder + "/" + entry.name.display
            result[Data(name.utf8)] = try await fileSystem.node(at: path(name))
            if entry.kind == .directory {
                result.merge(try await contents(of: fileSystem, name)) { $1 }
            }
        }
        return result
    }

    private func expect(
        _ fileSystem: InMemoryFileSystem, _ folder: String, _ paths: Paths, _ comment: Comment,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let expected = paths.reduce(into: [Data: Node]()) { $0[Data("\(folder)/\($1.path)".utf8)] = $1.node }
        #expect(expected.count == paths.count, comment, sourceLocation: sourceLocation)
        #expect(try await contents(of: fileSystem, folder) == expected, comment, sourceLocation: sourceLocation)
    }

    /// The sources lie in a folder that tells the two names apart. The destination does not.
    private func withSpellings(
        _ spellings: Spellings, isFolder: Bool, isNested: Bool, isMove: Bool, existing: Tree = [:],
        _ body: (TestQueue, JobSpec.Operation, _ from: InMemoryFileSystem, _ to: InMemoryFileSystem) async throws ->
            Void
    ) async throws {
        let from = InMemoryFileSystem(id: .local)
        let to = InMemoryFileSystem(id: far, capabilities: capabilities { $0.caseSensitive = false })
        try await from.createDirectory(path("from"))
        for (name, node) in spelled(spellings, isFolder: isFolder, isNested: isNested) {
            try await from.make(["from/" + name: node])
        }
        try await to.make(under("to", existing))
        // The store does not know the forms of Unicode. So the second name leads to the first, as on APFS.
        let names = try spellings.names.map { try path((isNested ? "to/top/" : "to/") + $0) }
        let destination = AliasedFileSystem(
            to, aliases: spellings == .form ? [.init(prefix: names[1], target: names[0])] : [], route: .firmlink)
        let way = isMove ? Way.moveBetween : .copyBetween
        let operation = way.operation(
            try (isNested ? ["top"] : spellings.names).map { try .at("from/\($0)") }, into: try .at("to", on: far))
        try await withDataPath(from, destination) { try await body($0, operation, from, to) }
    }

    @Test(
        arguments: Spellings.allCases,
        [ConflictPolicy.ask, .skip, .overwrite, .overwriteIfNewer, .keepBoth, .resume])
    func onlyOneOfTwoSpellingsIsWritten(_ spellings: Spellings, _ policy: ConflictPolicy) async throws {
        for (isFolder, isNested) in [(false, false), (false, true), (true, false), (true, true)] {
            for isMove in [false, true] {
                let comment: Comment = "folder: \(isFolder), nested: \(isNested), move: \(isMove)"
                let all = spelled(spellings, isFolder: isFolder, isNested: isNested)
                try await withSpellings(spellings, isFolder: isFolder, isNested: isNested, isMove: isMove) {
                    test, operation, from, to in
                    let job = try await test.queue.submit(JobSpec(operation: operation, conflictPolicy: policy))
                    let items = try await test.settled(job)
                    let second = try #require(
                        items.first { $0.item.source?.path.components.last?.raw == Data(spellings.names[1].utf8) },
                        comment)
                    var newName: String?
                    switch policy {
                    case .skip:
                        #expect(second.item.state == .skipped, comment)
                    case .keepBoth:
                        newName = spellings.names[1] + " 2"
                        #expect(second.item.state == .done, comment)
                    case .ask, .overwrite, .overwriteIfNewer, .resume:
                        let question = try #require(test.conflicts.value.first, comment)
                        #expect(question.kind == .caseCollision, comment)
                        #expect(second.item.state == .needsDecision, comment)
                        try await expect(to, "to", onlyFirst(all, spellings), comment)
                        // Replace is not offered.
                        await #expect(throws: VFSError.unsupported(operation: "resolveConflict"), comment) {
                            try await test.answer(question, .replace)
                        }
                        try await test.answer(question, .skip)
                    }
                    #expect(try await test.ended(job).job.state == .completed, comment)
                    #expect(test.conflicts.value.count == ([.skip, .keepBoth].contains(policy) ? 0 : 1), comment)
                    try await expect(to, "to", onlyFirst(all, spellings, newName: newName), comment)
                    if !isMove { try await expect(from, "from", all, comment) }
                    // What did not arrive is still at its source.
                    if isMove, newName == nil {
                        let left = try await contents(of: from, "from").values
                        #expect(left.contains(text("2")) && !left.contains(text("1")), comment)
                    }
                }
            }
        }
    }

    /// The first one is an ordinary conflict with what was there before.
    @Test func theFirstSpellingReplacesAndTheSecondCollides() async throws {
        try await withSpellings(
            .letterCase, isFolder: false, isNested: false, isMove: false, existing: ["readme": text("old")]
        ) { test, operation, _, to in
            let job = try await test.queue.submit(JobSpec(operation: operation, conflictPolicy: .overwrite))
            _ = try await test.settled(job)
            let question = try #require(test.conflicts.value.first)
            #expect(question.kind == .caseCollision)
            #expect(try await to.tree("to") == ["README": text("1")])
            try await test.answer(question, .keepBoth)
            #expect(try await test.ended(job).job.state == .completed)
            #expect(try await to.tree("to") == ["README": text("1"), "Readme 2": text("2")])
        }
    }

    // MARK: - Partial files

    enum WayOut: CaseIterable, Sendable {
        case startOver, skip

        var decision: ConflictDecision { self == .startOver ? .startOver : .skip }
    }

    @Test(arguments: WayOut.allCases, [ConflictPolicy.ask, .overwrite, .skip])
    func aPartialFileThatIsASourceItself(_ wayOut: WayOut, _ policy: ConflictPolicy) async throws {
        let source: Tree = [".X.cfmpart": text("partial"), "X": text("whole")]
        let folders = try await Folders(
            .copyBetween, source, [:], capabilities { $0.trash = false }, far: far)
        try await withDataPath(folders.from, folders.to) { test in
            let job = try await test.queue.submit(
                JobSpec(operation: folders.operation(".X.cfmpart", "X"), conflictPolicy: policy))
            _ = try await test.settled(job)
            let question = try await test.conflicts(1)[0]
            #expect(question.kind == .partialExists)
            #expect(question.destination?.name.display == ".X.cfmpart")
            #expect(try await folders.destinationTree() == [".X.cfmpart": text("partial")])
            try await test.answer(question, wayOut.decision)

            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(try ended.items.item("from/X").item.state == (wayOut == .skip ? .skipped : .done))
            #expect(test.conflicts.value.count == 1)
        }
        #expect(
            try await folders.destinationTree()
                == (wayOut == .skip ? [".X.cfmpart": text("partial")] : ["X": text("whole")]))
        #expect(try await folders.sourceTree() == source)
    }

    /// The server has made the file, but nobody has heard of it. While it is empty it is ours, and nobody is asked. Once
    /// somebody else, perhaps another Mac with the same file, has written to it, the user is.
    @Test(arguments: WayOut.allCases, [false, true])
    func aPartialFileOfALostCallIsAskedAboutIfItHasContent(_ wayOut: WayOut, isMove: Bool) async throws {
        try await withLostCall(isMove: isMove) { folders, test, job in
            try await folders.memoryTo.put(Data("other".utf8), at: "to/.X.cfmpart")
            await test.setConnected(true, far)
            await test.passBackOff()
            let question = try await test.conflicts(1)[0]
            #expect(question.kind == .partialExists)
            try await test.answer(question, wayOut.decision)
            #expect(try await test.ended(job).job.state == .completed)
            #expect(test.conflicts.value.count == 1)
            #expect(
                try await folders.destinationTree()
                    == (wayOut == .skip ? [".X.cfmpart": text("other")] : ["X": text("whole")]))
            #expect(try await folders.sourceTree() == (isMove && wayOut == .startOver ? [:] : ["X": text("whole")]))
        }
    }

    @Test(arguments: [false, true])
    func anEmptyPartialFileOfALostCallIsTheItems(isMove: Bool) async throws {
        try await withLostCall(isMove: isMove) { folders, test, job in
            await test.setConnected(true, far)
            await test.passBackOff()
            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(test.conflicts.value.isEmpty)
            #expect(try await folders.destinationTree() == ["X": text("whole")])
            #expect(try await folders.sourceTree() == (isMove ? [:] : ["X": text("whole")]))
        }
    }

    /// What is known of the file outlives the last attempt and a Retry of the user.
    @Test func aRetryAfterLostCallsKnowsTheEmptyPartialFile() async throws {
        var folders = try await Folders(.copyBetween, ["X": text("whole")], [:], far: far)
        let isBroken = Watched(true)
        let memory = folders.memoryTo
        folders.to.before = { call in
            guard call.operation == .openWrite, isBroken.value else { return }
            try await memory.writeFile(call.paths[0], Data())
            throw VFSError.timedOut
        }
        try await withDataPath(folders.from, folders.to) { test in
            let job = try await test.queue.submit(JobSpec(operation: folders.operation("X")))
            while try await test.queue.jobs().first?.state.isTerminal != true {
                test.time.advance(by: .seconds(60))
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(try await folders.destinationTree() == [".X.cfmpart": text("")])
            isBroken.update { $0 = false }
            let end = try await test.retry(job)
            #expect(end.state == .completed)
            #expect(test.conflicts.value.isEmpty)
        }
        #expect(try await folders.destinationTree() == ["X": text("whole")])
    }

    @Test(arguments: [false, true], [false, true])
    func aCancelRemovesAPartialFileOfALostCallOnlyIfItIsEmpty(isMove: Bool, hasContent: Bool) async throws {
        try await withLostCall(isMove: isMove) { folders, test, job in
            if hasContent { try await folders.memoryTo.put(Data("other".utf8), at: "to/.X.cfmpart") }
            try await test.queue.cancel(job)
            await test.setConnected(true, far)
            // Nothing of the item is left to do.
            try await waitUntil { try await test.queue.items(of: job).allSatisfy { $0.tempName == nil } }
            #expect(test.conflicts.value.isEmpty)
            #expect(try await folders.destinationTree() == (hasContent ? [".X.cfmpart": text("other")] : [:]))
            #expect(try await folders.sourceTree() == ["X": text("whole")])
        }
    }

    /// `body` begins when the connection is lost and the job waits for it. The temporary file is there, and empty.
    private func withLostCall(
        isMove: Bool, _ body: (Folders, TestQueue, JobID) async throws -> Void
    ) async throws {
        var folders = try await Folders(
            isMove ? .moveBetween : .copyBetween, ["X": text("whole")], [:], far: far)
        let hasFailed = Watched(false)
        let sessions = Watched<FakeSessions?>(nil)
        let memory = folders.memoryTo
        folders.to.before = { [far] call in
            guard call.operation == .openWrite, !hasFailed.value else { return }
            hasFailed.update { $0 = true }
            try await memory.writeFile(call.paths[0], Data())
            sessions.value?.setStatus(of: far, isConnected: false)
            throw VFSError.connectionLost
        }
        try await withDataPath(folders.from, folders.to) { test in
            sessions.update { $0 = test.sessions }
            let job = try await test.queue.submit(JobSpec(operation: folders.operation("X")))
            _ = try await test.item(of: job, in: .waitingForConnection)
            #expect(try await folders.destinationTree() == [".X.cfmpart": text("")])
            try await body(folders, test, job)
        }
    }

    // MARK: - A folder into itself by a second route

    private static let nest: Tree = [
        "top": .directory, "top/child": .directory, "top/child/x": text("x"), "top/y": text("y"),
    ]

    @Test(arguments: SecondRoute.allCases, [false, true])
    private func aFolderIntoItselfIsRefusedAndTheJobEnds(_ route: SecondRoute, isMove: Bool) async throws {
        for directory in ["top", "top/child"] {
            let store = try await store(Self.nest)
            let before = try await store.tree()
            let made = Recorder<VFSPath>()
            var routes = try route.locations(store)
            routes.before { if $0.operation == .createDirectory { made.append($0.paths[0]) } }
            try await withDataPath(routes) { test in
                let ended = try await test.run(
                    routes.operation(move: isMove, "top", into: directory), policy: .overwrite)
                #expect(ended.job.state == .failed)
                #expect(ended.items.map(\.item.lastError) == [.nameInvalid("top")])
            }
            #expect(made.values.count == 1)
            #expect(made.values.allSatisfy(isMarker))
            #expect(try await store.tree() == before)
        }
    }

    @Test(arguments: SecondRoute.allCases)
    private func aCancelDuringTheLookUpLeavesNoMarker(_ route: SecondRoute) async throws {
        let store = try await store(Self.nest)
        let before = try await store.tree()
        let atLookUp = Gate()
        var routes = try route.locations(store)
        routes.before { call in
            guard call.operation == .stat, isMarker(call.paths[0]) else { return }
            await atLookUp.pass()
            if Task.isCancelled { throw VFSError.cancelled }
        }
        try await withDataPath(routes) { test in
            let job = try await test.queue.submit(
                JobSpec(operation: routes.operation(move: false, "top", into: "top/child")))
            await atLookUp.reached()
            #expect(try await store.tree().keys.contains { $0.hasSuffix(".cfmmark") })
            try await test.queue.cancel(job)
            #expect(try await test.end(of: job).state == .cancelled)
            #expect(await isEmpty(test))
        }
        #expect(try await store.tree() == before)
    }

    @Test(arguments: SecondRoute.allCases)
    private func aConnectionThatComesBackLeavesNoMarker(_ route: SecondRoute) async throws {
        let store = try await store(Self.nest)
        let before = try await store.tree()
        let isLost = Watched(false)
        let isBack = Watched(false)
        let sessions = Watched<FakeSessions?>(nil)
        var routes = try route.locations(store)
        let ids = routes.ids
        routes.before { call in
            guard !isBack.value else { return }
            if !isLost.value {
                guard call.operation == .stat, isMarker(call.paths[0]) else { return }
                for id in ids { sessions.value?.setStatus(of: id, isConnected: false) }
                isLost.update { $0 = true }
            }
            throw VFSError.connectionLost
        }
        try await withDataPath(routes) { test in
            sessions.update { $0 = test.sessions }
            let job = try await test.queue.submit(
                JobSpec(operation: routes.operation(move: true, "top", into: "top/child")))
            await isLost.wait { $0 }
            #expect(await test.queue.wait { $0.active[job]?.listerWaits == true })
            // It could not be removed.
            #expect(try await store.tree().count == before.count + 1)

            isBack.update { $0 = true }
            await test.setConnected(true, ids)
            #expect(try await test.end(of: job).state == .failed)
            #expect(try await test.queue.items(of: job).map(\.item.lastError) == [.nameInvalid("top")])
            #expect(await isEmpty(test))
        }
        #expect(try await store.tree() == before)
    }

    // MARK: - One file on both sides

    private static let own: Tree = [
        "file": text("only"), "link": .link("file"), "folder": .directory, "folder/file": text("only too"),
        "folder/empty": .directory,
    ]

    /// `share` into `share`, with Replace as the policy and as the answer.
    @Test(arguments: SecondRoute.allCases, [false, true])
    private func aReplaceKeepsTheOnlyCopy(_ route: SecondRoute, renamesAtomically: Bool) async throws {
        for (isMove, policy) in [(true, ConflictPolicy.overwrite), (true, .ask), (false, .overwrite)] {
            let comment: Comment = "move: \(isMove), \(String(describing: policy))"
            let store = try await store(Self.own) { $0.atomicRename = renamesAtomically }
            let before = try await store.tree()
            let routes = try route.locations(store)
            try await withDataPath(routes) { test in
                let job = try await test.queue.submit(
                    JobSpec(
                        operation: routes.operation(move: isMove, "file", "link", "folder", into: ""),
                        conflictPolicy: policy))
                if policy == .ask {
                    for (_, question) in try await test.questions(3, of: job) {
                        let isFolder = question.kind == .directoryExists
                        try await test.answer(question, isFolder ? .merge : .replace, applyToAll: true)
                    }
                }
                let ended = try await test.ended(job)

                #expect(ended.job.state == .completed, comment)
                let prefix = routes.nearPrefix
                var states: [String: JobItem.State] = [prefix + "file": .skipped, prefix + "link": .skipped]
                var same = ["file", "link"]
                if isMove {
                    // That the folder is itself is found out before its children move. What had been found below it by
                    // then is skipped with it, and says nothing.
                    states[prefix + "folder"] = .skipped
                    same.append("folder")
                    for name in ["folder/file", "folder/empty"].map({ prefix + $0 }) {
                        states[name] = ended.items.states[name].map { _ in .skipped }
                    }
                } else {
                    states[prefix + "folder"] = .done
                    states[prefix + "folder/file"] = .skipped
                    states[prefix + "folder/empty"] = .done
                    same.append("folder/file")
                }
                #expect(ended.items.states == states, comment)
                let warnings = same.reduce(into: [String: [String]]()) { $0[prefix + $1] = [ItemWarning.sameFile] }
                #expect(ended.items.warnings == warnings, comment)
                #expect(ended.items.allSatisfy { $0.tempName == nil && $0.step == .none }, comment)
            }
            #expect(try await store.tree() == before, comment)
        }
    }

    @Test(arguments: [false, true])
    func aHardLinkIsNotMovedOntoItsOtherName(renamesAtomically: Bool) async throws {
        let store = InMemoryFileSystem(capabilities: capabilities { $0.atomicRename = renamesAtomically })
        try await store.make([
            "from": .directory, "from/file": text("only"), "to": .directory, "to/file": text("only"),
        ])
        let then = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        for name in ["from/file", "to/file"] {
            try await store.setAttributes(path(name), AttributeChanges(modified: then))
        }
        let before = try await store.tree()
        var linked = AliasedFileSystem(store)
        linked.hardLinks = [[try path("from/file"), try path("to/file")]]
        try await withDataPath(linked) { test in
            let ended = try await test.run(
                .move(sources: [SourceRef(location: .at("from/file"))], destinationDirectory: .at("to")),
                policy: .overwrite)
            #expect(ended.job.state == .completed)
            #expect(ended.items.map(\.item.state) == [.skipped])
            #expect(ended.items.map(\.item.warnings) == [[ItemWarning.sameFile]])
        }
        #expect(try await store.tree() == before)
    }

    /// The rename without overwrite succeeds and does nothing, so nobody learns of it.
    @Test func aRenameOfAFileOntoItselfThatSucceedsIsDone() async throws {
        let store = InMemoryFileSystem()
        try await store.make([
            "from": .directory, "from/file": text("only"), "from/folder": .directory, "from/folder/in": text("in"),
            "to": .link("from"),
        ])
        let before = try await store.tree()
        try await withDataPath(store) { test in
            let ended = try await test.run(
                .move(
                    sources: [SourceRef(location: .at("from/file")), SourceRef(location: .at("from/folder"))],
                    destinationDirectory: .at("to")),
                policy: .overwrite)
            #expect(ended.items.map(\.item.state) == [.done, .done])
            #expect(ended.items.map(\.item.warnings) == [[], []])
        }
        #expect(try await store.tree() == before)
    }

    // MARK: - Replace Folder

    /// `x/in/x` goes up, and would replace the `x` that holds it.
    @Test(arguments: SecondRoute.allCases, [false, true])
    private func aFolderThatHoldsTheSourceStays(_ route: SecondRoute, isMove: Bool) async throws {
        for (isFile, hasTrash) in [(false, false), (false, true), (true, false), (true, true)] {
            let comment: Comment = "file: \(isFile), trash: \(hasTrash)"
            var share: Tree = ["x": .directory, "x/beside": text("beside"), "x/in": .directory]
            share.merge(isFile ? ["x/in/x": text("inner")] : ["x/in/x": .directory, "x/in/x/f": text("inner")]) { $1 }
            let store = try await store(share) { $0.trash = hasTrash }
            let before = try await store.tree()
            let routes = try route.locations(store)
            try await withDataPath(routes) { test in
                let job = try await test.queue.submit(
                    JobSpec(operation: routes.operation(move: isMove, "x/in/x", into: "")))
                let question = try await test.conflicts(1)[0]
                #expect(question.kind == (isFile ? .typeMismatch : .directoryExists), comment)
                try await test.answer(question, isFile ? .replace : .replaceFolder)
                let ended = try await test.ended(job)
                #expect(ended.job.state == .failed, comment)
                let source = try routes.source("x/in/x").path.text
                #expect(ended.items.errors[source] == .replacedHoldsSource, comment)
            }
            // Nothing is removed. A failed copy keeps its temporary file, as after every other error.
            let after = try await store.tree()
            #expect(after.filter { $0.key != "share/.x.cfmpart" } == before, comment)
            if !isFile { #expect(after == before, comment) }
        }
    }

    /// The marker of the lister lies in `box`, above the source of the first item, while that looks for its own.
    @Test(arguments: SecondRoute.allCases)
    private func theMarkerOfTheListerDoesNotRefuseAReplaceFolder(_ route: SecondRoute) async throws {
        let store = try await store([
            "box": .directory, "box/in": .directory, "box/in/x": .directory, "box/in/x/new": text("new"),
            "box/x": .directory, "box/x/old": text("old"), "other": .directory, "other/box": .directory,
            "other/box/f": text("f"),
        ]) { $0.trash = false }
        let atLookUp = Gate()
        let id = JobID()
        let marker = FolderMarker.name(for: id)
        var routes = try route.locations(store)
        // It has the name of the destination, so the lister looks there.
        let lookedAt = try routes.source("other/box").path.appending(marker)
        routes.before { call in
            if call.operation == .stat, call.paths[0] == lookedAt { await atLookUp.pass() }
        }
        try await withDataPath(routes) { test in
            try await test.queue.submit(
                JobSpec(operation: routes.operation(move: false, "box/in/x", "other/box", into: "box")), id: id)
            let question = try await test.conflicts(1)[0]
            await atLookUp.reached()
            try await test.answer(question, .replaceFolder)
            // The lister, which is held, has not listed its children yet.
            try await test.items(of: id) { $0.map(\.item.state) == [.awaitingChildren] || $0[0].item.state == .failed }
            let box = try await store.tree("share/box")
            #expect(box[marker.display] == .directory)
            #expect(box["x"] == .directory && box["x/old"] == nil)
            atLookUp.open()
            #expect(try await test.ended(id).job.state == .completed)
        }
        #expect(
            try await store.tree("share/box") == [
                "in": .directory, "in/x": .directory, "in/x/new": text("new"), "x": .directory, "x/new": text("new"),
                "box": .directory, "box/f": text("f"),
            ])
    }

    /// Of another job, or left behind.
    @Test(arguments: [Way.copyBetween, .moveBetween])
    private func theMarkerOfAnotherJobIsNotCopied(_ way: Way) async throws {
        let marker = FolderMarker.name(for: JobID()).display
        let source: Tree = [
            "d": .directory, "d/\(marker)": .directory, "d/.cfm-1.cfmmark": .directory, "d/in": .directory,
            // Only a folder can be one.
            "d/in/\(marker)": text("x"),
        ]
        let folders = try await Folders(way, source, [:], far: far)
        try await withDataPath(folders.from, folders.to) { test in
            let ended = try await test.run(folders.operation("d"))
            #expect(ended.job.state == .completed)
        }
        // A move takes it along, because the source folder could not go otherwise.
        #expect(
            try await folders.destinationTree()
                == (way.isMove ? source : source.filter { $0.key != "d/\(marker)" }))
        #expect(try await folders.sourceTree() == (way.isMove ? [:] : source))
    }

    // MARK: - A folder that another job fills

    @Test func aFolderThatAnotherJobFillsIsNotReplaced() async throws {
        let from = InMemoryFileSystem(id: .local)
        let memory = InMemoryFileSystem(id: far)
        try await from.make([
            "a": .directory, "a/x": .directory, "a/x/one": text("1"), "b": .directory, "b/x": .directory,
            "b/x/two": text("2"),
        ])
        try await memory.createDirectory(path("to"))
        // The only file of the first job waits before it gets its name.
        let gate = Gate()
        var to = RecordingFileSystem(memory)
        to.before = { call in
            if call.operation == .rename, call.paths.last?.text == "to/x/one" { await gate.pass() }
        }
        try await withDataPath(from, to) { test in
            let copy = { (source: String) in
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: try .at(source))],
                        destinationDirectory: try .at("to", on: far)))
            }
            let first = try await test.queue.submit(try copy("a/x"))
            await gate.reached()
            let second = try await test.queue.submit(try copy("b/x"))
            try await test.answer(try await test.conflicts(1)[0], .replaceFolder)
            let refused = try await test.end(of: second)
            #expect(refused.state == .failed)
            #expect(try await test.queue.items(of: second).item("b/x").item.lastError == .replacedIsInUse)

            gate.open()
            #expect(try await test.ended(first).job.state == .completed)
            #expect(try await memory.tree("to") == under("x", ["one": text("1")]))

            // Nobody writes there any more.
            let third = try await test.queue.submit(try copy("b/x"))
            try await test.answer(try await test.conflicts(2)[1], .replaceFolder)
            #expect(try await test.ended(third).job.state == .completed)
            #expect(try await memory.tree("to") == under("x", ["two": text("2")]))
        }
    }

    // MARK: - Apply to all

    @Test func anAnswerForAllDecidesTheRestOfTheJobAndNoOther() async throws {
        let source: Tree = [
            "d1": .directory, "d1/c": text("new"), "d2": .directory, "d2/c": text("new"), "d2/m": text("new"),
            "f1": text("new"), "f2": text("new"), "f3": text("new"), "m1": text("new"), "m2": .directory,
            "m2/in": text("new"), "only": text("new"),
        ]
        let existing: Tree = [
            "d1": .directory, "d1/c": text("old"), "d2": .directory, "d2/c": text("old"), "d2/m": .directory,
            "f1": text("old"), "f2": text("old"), "f3": text("old"), "m1": .directory, "m1/k": text("old"),
            "m2": text("old"),
        ]
        let folders = try await Folders(.copyBetween, source, existing, far: far)
        let operation = try folders.operation("d1", "d2", "f1", "f2", "f3", "m1", "m2", "only")
        try await withDataPath(folders.from, folders.to) { test in
            let first = try await test.queue.submit(JobSpec(operation: operation))
            let questions = try await test.questions(7, of: first)
            #expect(
                questions.mapValues(\.kind) == [
                    "from/d1": .directoryExists, "from/d2": .directoryExists, "from/f1": .fileExists,
                    "from/f2": .fileExists, "from/f3": .fileExists, "from/m1": .typeMismatch,
                    "from/m2": .typeMismatch,
                ])
            for (name, decision) in [
                ("from/f2", ConflictDecision.replace), ("from/m2", .skip), ("from/d1", .merge),
            ] {
                try await test.answer(try #require(questions[name]), decision, applyToAll: true)
            }
            let ended = try await test.ended(first)
            #expect(ended.job.state == .completed)
            // The conflicts below the folders were decided by the answers, too.
            #expect(test.conflicts.value.count == 7)
            #expect(
                ended.items.filter { $0.item.state == .skipped }.map(\.sourceText).sorted()
                    == ["from/d2/m", "from/m1", "from/m2"]
                    + (ended.items.states["from/m2/in"] == nil ? [] : ["from/m2/in"]))
            var merged = existing
            for name in ["d1/c", "d2/c", "f1", "f2", "f3", "only"] { merged[name] = text("new") }
            #expect(try await folders.destinationTree() == merged)

            // From the journal.
            let choices: [ConflictKind: ConflictDecision] = [
                .fileExists: .replace, .typeMismatch: .skip, .directoryExists: .merge,
            ]
            #expect(try await test.queue.rememberedChoices(of: first) == choices)

            let second = try await test.queue.submit(JobSpec(operation: operation))
            // `only` is there by now.
            let again = try await test.questions(15, of: second)
            #expect(again.count == 8)
            #expect(again.values.allSatisfy { $0.jobID == second })
            #expect(try await test.queue.rememberedChoices(of: second) == [:])
            #expect(try await test.queue.rememberedChoices(of: first) == choices)
            try await test.queue.cancel(second)
            #expect(await isEmpty(test))
            #expect(try await folders.destinationTree() == merged)
        }
    }

    // MARK: - An open question at scale

    @Test func anOpenQuestionAboutAVeryLargeFolderHoldsNobodyUp() async throws {
        let entries = 10_600
        let from = InMemoryFileSystem(id: .local)
        let to = InMemoryFileSystem(id: far)
        for name in ["from", "from/a", "from/b"] { try await from.createDirectory(path(name)) }
        for number in 0..<entries { try await from.put(Data("a\(number)".utf8), at: "from/a/\(number)") }
        for number in 0..<600 { try await from.put(Data("b\(number)".utf8), at: "from/b/\(number)") }
        try await to.make(["to": .directory, "to/a": .directory, "to/a/kept": text("k"), "to/b": .directory])
        let recorded = RecordingFileSystem(to)
        try await withDataPath(from, recorded) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("from/a")), SourceRef(location: .at("from/b"))],
                        destinationDirectory: .at("to", on: far))))
            let questions = try await test.questions(2, of: job)
            #expect(questions.mapValues(\.kind) == ["from/a": .directoryExists, "from/b": .directoryExists])

            try await test.answer(try #require(questions["from/b"]), .merge)
            #expect(await test.queue.wait { $0.active[job]?.job.job.counters.itemsDone == 601 && $0.runs.isEmpty })
            #expect(try await to.names(in: "to/b").count == 600)
            #expect(try await to.names(in: "to/a") == ["kept"])
            #expect(try await test.state(of: job) == .running)

            try await test.answer(try #require(questions["from/a"]), .merge)
            let ended = try await test.ended(job)
            #expect(ended.job.state == .completed)
            #expect(ended.items.count == entries + 602)
            #expect(ended.job.counters.itemsDone == entries + 602)
            #expect(Set(ended.items.map(\.item.source)).count == ended.items.count)
            #expect(test.conflicts.value.count == 2)
        }
        let copied = recorded.calls(.copyWithinFileSystem) + recorded.calls(.openWrite)
        #expect(copied.count == entries + 600)
        #expect(Set(copied.map(\.paths.last)).count == copied.count)
        var expected = try await from.tree("from")
        expected["a/kept"] = text("k")
        #expect(try await to.tree("to") == expected)
    }

    // MARK: - What a repeated move and a failed item leave

    /// The object is published, and the connection is lost before the copy is verified. Its content says that it is that of
    /// the item, so no policy has anything to judge. The date says nothing.
    @Test(
        arguments: [ConflictPolicy.ask, .skip, .overwrite, .overwriteIfNewer, .keepBoth], [false, true])
    func aRepeatedMoveThatHadPublishedIsDone(_ policy: ConflictPolicy, hasOldDate: Bool) async throws {
        var folders = try await Folders(
            .moveBetween, ["X": text("whole")], [:],
            capabilities {
                $0.sinkPublishesAtomically = true
                $0.setModifiedOnWrite = false
            }, far: far)
        let then = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await folders.memoryFrom.setAttributes(path("from/X"), AttributeChanges(modified: then))
        enum Stage { case before, published, lost }
        let stage = Watched(Stage.before)
        let sessions = Watched<FakeSessions?>(nil)
        folders.to.before = { [far] call in
            if call.operation == .finish, stage.value == .before {
                stage.update { $0 = .published }
            } else if stage.value == .published {
                stage.update { $0 = .lost }
                sessions.value?.setStatus(of: far, isConnected: false)
                throw VFSError.connectionLost
            }
        }
        try await withDataPath(folders.from, folders.to) { test in
            sessions.update { $0 = test.sessions }
            let job = try await test.queue.submit(JobSpec(operation: folders.operation("X"), conflictPolicy: policy))
            #expect(try await test.item(of: job, in: .waitingForConnection).step == .published)
            #expect(try await folders.destinationTree() == ["X": text("whole")])
            #expect(try await folders.sourceTree() == ["X": text("whole")])
            // Otherwise the object has the time of the upload.
            if !hasOldDate {
                try await folders.memoryTo.setAttributes(path("to/X"), AttributeChanges(modified: then))
            }
            await test.setConnected(true, far)
            await test.passBackOff()
            let item = try #require(try await test.ended(job).items.first)
            #expect(item.item.state == .done && item.item.lastError == nil)
            #expect(test.conflicts.value.isEmpty)
        }
        #expect(try await folders.sourceTree() == [:])
        #expect(try await folders.destinationTree() == ["X": text("whole")])
    }

    /// A retry of the first item must not take a file with that name for its own.
    @Test func aFailedItemForgetsATemporaryNameThatSomebodyElseTakesOver() async throws {
        let folders = try await Folders(
            .copyBetween, ["one": .directory, "one/X": .file(Self.large), "two": .directory, "two/X": text("second")],
            [:], capabilities { $0.trash = false }, far: far)
        let failure = VFSError.other(domain: "ConflictScenarioTests", code: 1, message: "")
        let failing = FaultyFileSystem(folders.from, faults: [.failRead(afterBytes: 300_000, with: failure)])
        let atPublishing = Gate()
        var to = folders.to
        to.before = { if $0.operation == .rename { await atPublishing.pass() } }
        try await withDataPath(failing, to) { test in
            let first = try await test.run(folders.operation("one/X"))
            #expect(first.job.state == .failed)
            #expect(first.items.map(\.item.lastError) == [failure])
            #expect(first.items.map(\.tempName?.display) == [".X.cfmpart"])
            #expect(try await folders.destinationTree().keys.sorted() == [".X.cfmpart"])

            let second = try await test.queue.submit(JobSpec(operation: folders.operation("two/X")))
            let question = try await test.conflicts(1)[0]
            #expect(question.kind == .partialExists)
            try await test.answer(question, .startOver)
            await atPublishing.reached()
            // Only the second names the file, which belongs to it.
            let rows = try await test.queue.items(of: first.job.id) + test.queue.items(of: second)
            #expect(rows.map(\.tempName?.display) == [nil, ".X.cfmpart"])
            #expect(rows.map(\.item.state) == [.failed, .running])
            #expect(try await folders.destinationTree() == [".X.cfmpart": text("second")])
            atPublishing.open()
            #expect(try await test.ended(second).job.state == .completed)
            #expect(try await test.queue.items(of: first.job.id).map(\.tempName?.display) == [nil])
        }
        #expect(try await folders.destinationTree() == ["X": text("second")])
    }
}
