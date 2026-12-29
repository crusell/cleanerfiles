import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private let far = FileSystemID.connection(UUID())

private func path(_ text: String) throws -> VFSPath {
    try text.split(separator: "/").reduce(VFSPath.root) { try $0.appending(String($1)) }
}

private func here(_ text: String) throws -> Location {
    Location(fileSystem: .local, path: try path(text))
}

private func there(_ text: String) throws -> Location {
    Location(fileSystem: far, path: try path(text))
}

private func newJob(_ operation: JobSpec.Operation) -> TransferJob {
    TransferJob(
        id: JobID(), spec: JobSpec(operation: operation), queuePosition: 1, groupID: nil,
        createdAt: Date(timeIntervalSinceReferenceDate: 0))
}

private func job(move: Bool, _ sources: [Location], into directory: Location) -> TransferJob {
    let sources = sources.map { SourceRef(location: $0) }
    return newJob(
        move
            ? .move(sources: sources, destinationDirectory: directory)
            : .copy(sources: sources, destinationDirectory: directory))
}

private func withJournalDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("expansion-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

private func memory(
    _ nodes: [TreeNode], id: FileSystemID = .local, capabilities: Capabilities = .inMemoryDefault
) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(id: id, capabilities: capabilities)
    try await TreeBuilder.build(nodes, in: .root, on: fileSystem)
    return fileSystem
}

private func provider(_ all: any FileSystem...) -> @Sendable (FileSystemID) async throws -> any FileSystem {
    { id in try #require(all.first { $0.id == id }) }
}

private let file = TreeNode("file", .file(size: 1, seed: 1))

/// `top` and what leads into it, and names that only look as if they did.
private let tree = [
    TreeNode("top", .directory([TreeNode("child", .directory([TreeNode("grand", .directory([file]))])), file])),
    TreeNode("topmost", .directory([])),
    TreeNode("other", .directory([file])),
    TreeNode("link", .symlink(target: "top/child")),
    TreeNode(
        "deep",
        .directory([
            TreeNode("relative", .symlink(target: "../top/child")),
            TreeNode("absolute", .symlink(target: "/top/child")),
        ])),
    TreeNode("loop", .symlink(target: "loop")),
]

private var ignoringCase: Capabilities {
    var capabilities = Capabilities.inMemoryDefault
    capabilities.caseSensitive = false
    return capabilities
}

extension ExpansionConsumer {
    fileprivate var all: [TransferItem] { items.values.sorted { $0.item.id < $1.item.id } }

    fileprivate var sourcePaths: [VFSPath] { all.compactMap(\.item.source?.path) }

    fileprivate func checkComplete(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(job.job.counters.expansionComplete, sourceLocation: sourceLocation)
        #expect(try journal.pendingDirectories(of: job.job.id).isEmpty, sourceLocation: sourceLocation)
        #expect(try journal.jobs() == [job], sourceLocation: sourceLocation)
        #expect(try journal.items(of: job.job.id) == all, sourceLocation: sourceLocation)
        #expect(job.job.counters.itemsTotal == items.count, sourceLocation: sourceLocation)
        #expect(
            job.job.counters.itemsFailed == all.count { $0.item.state == .failed }, sourceLocation: sourceLocation)
    }
}

/// The only source is refused, and nothing below it is listed.
private func expectRefused(
    move: Bool, _ source: String, into directory: String, on fileSystem: any FileSystem,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    let listed = Recorder<VFSPath>()
    try await withJournalDirectory { journal in
        let consumer = try ExpansionConsumer(
            journalIn: journal, job: job(move: move, [here(source)], into: here(directory)),
            fileSystem: provider(fileSystem),
            onHandOver: { _, handOver in
                for item in handOver.items where item.parentItemID != nil { listed.append(item.item.source!.path) }
            })
        try await consumer.run()
        let items = await consumer.all
        #expect(items.map(\.item.state) == [.failed], sourceLocation: sourceLocation)
        #expect(
            items.map(\.item.lastError) == [.nameInvalid(try path(source).components.last!.display)],
            sourceLocation: sourceLocation)
        #expect(listed.values == [], sourceLocation: sourceLocation)
        try await consumer.checkComplete(sourceLocation: sourceLocation)
    }
}

/// Every source is accepted: no item has failed.
private func expectAllowed(
    move: Bool, _ source: String, into directory: String, on fileSystem: any FileSystem,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await withJournalDirectory { journal in
        let consumer = try ExpansionConsumer(
            journalIn: journal, job: job(move: move, [here(source)], into: here(directory)),
            fileSystem: provider(fileSystem))
        try await consumer.run()
        let states = await consumer.all.map(\.item.state)
        #expect(!states.isEmpty && !states.contains(.failed), sourceLocation: sourceLocation)
        try await consumer.checkComplete(sourceLocation: sourceLocation)
    }
}

// The time limit only ends a test that hangs; nothing here depends on time.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ExpansionIntoItself {
    // MARK: A directory into itself

    @Test(
        arguments: [
            ("top", "top"), ("top", "top/child"), ("top", "top/child/grand"),
            // Through a link in the destination.
            ("top", "link"), ("top", "link/grand"), ("top", "deep/relative/grand"), ("top", "deep/absolute"),
            // Through a link above the source.
            ("link/grand", "top/child/grand"),
        ], [false, true])
    func aDirectoryIsNotPutIntoItself(places: (source: String, directory: String), move: Bool) async throws {
        try await expectRefused(move: move, places.source, into: places.directory, on: memory(tree))
    }

    @Test(
        arguments: [
            // Its own parent, as Duplicate with a new name does.
            ("top", ""), ("top/child", "top"),
            // Only the same letters.
            ("top", "topmost"), ("top/child", "other"),
            // A link that leads to itself ends the walk after 40 hops.
            ("top", "loop"),
        ], [false, true])
    func aDirectoryCanGoElsewhere(places: (source: String, directory: String), move: Bool) async throws {
        try await expectAllowed(move: move, places.source, into: places.directory, on: memory(tree))
    }

    /// The root holds every directory, whatever new name it is given.
    @Test(arguments: [false, true])
    func theRootIsNotPutIntoItsOwnFileSystem(move: Bool) async throws {
        let sources = [SourceRef(location: try here(""), newName: FileName(raw: Data("new".utf8)))]
        let operation: JobSpec.Operation =
            move
            ? .move(sources: sources, destinationDirectory: try here("topmost"))
            : .copy(sources: sources, destinationDirectory: try here("topmost"))
        let fileSystem = try await memory(tree)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(operation), fileSystem: provider(fileSystem))
            try await consumer.run()
            #expect(await consumer.all.map(\.item.lastError) == [.nameInvalid("")])
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: ["TOP", "TOP/child", "Top/Child/grand"], [false, true])
    func otherCaseIsTheSameWhereCaseIsIgnored(directory: String, move: Bool) async throws {
        let fileSystem = try await memory(tree, capabilities: ignoringCase)
        try await expectRefused(move: move, "top", into: directory, on: fileSystem)
    }

    @Test(arguments: [false, true])
    func otherCaseIsAnotherDirectoryWhereCaseCounts(move: Bool) async throws {
        let fileSystem = try await memory(
            tree + [TreeNode("TOP", .directory([TreeNode("child", .directory([]))]))])
        try await expectAllowed(move: move, "top", into: "TOP/child", on: fileSystem)
    }

    @Test(arguments: [false, true])
    func theOtherSourcesOfTheJobAreExpanded(move: Bool) async throws {
        let fileSystem = try await memory(tree)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: move, [here("top"), here("other")], into: here("top/child")),
                fileSystem: provider(fileSystem))
            try await consumer.run()
            let items = await consumer.all
            #expect(
                await consumer.sourcePaths
                    == (try (move ? ["top", "other"] : ["top", "other", "other/file"]).map(path)))
            #expect(items.map(\.item.lastError).prefix(2) == [.nameInvalid("top"), nil])
            #expect(items.dropFirst().allSatisfy { $0.item.state == .pending })
            try await consumer.checkComplete()
        }
    }

    // MARK: What it costs

    @Test func filesLinksAndOtherFileSystemsAreNotResolved() async throws {
        let asked = Recorder<VFSPath>()
        let near = HookedFileSystem(
            wrapped: try await memory(tree), beforeStat: { asked.append($0) },
            beforeCapabilities: { asked.append($0) })
        let away = try await memory([], id: far)
        for (sources, directory) in try [
            ([here("link")], here("top/child")), ([here("top/file")], here("top/child")),
            ([here("top")], there("in")),
        ] {
            let before = asked.values.count
            try await withJournalDirectory { journal in
                // A move, so that the link on one file system is not asked about links at the destination.
                let consumer = try ExpansionConsumer(
                    journalIn: journal, job: job(move: true, sources, into: directory),
                    fileSystem: provider(near, away))
                try await consumer.run()
            }
            // The `stat` of the source itself.
            #expect(asked.values.dropFirst(before).first == sources[0].path)
            #expect(asked.values.dropFirst(before).count == 1)
        }
    }

    @Test func theDestinationIsResolvedOnce() async throws {
        let asked = Recorder<VFSPath>()
        let fileSystem = HookedFileSystem(wrapped: try await memory(tree), beforeStat: { asked.append($0) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: false, [here("top"), here("other")], into: here("topmost")),
                fileSystem: provider(fileSystem))
            try await consumer.run()
            #expect(asked.values.count == 3)
            #expect(asked.values.count { $0 == (try? path("topmost")) } == 1)
        }
    }

    /// The second `stat` is the first one of the walk: an error that says nothing about the source ends the run.
    @Test func anErrorOfTheConnectionWhileResolvingEndsTheRun() async throws {
        let fileSystem = FaultyFileSystem(
            try await memory(tree), faults: [.failCall(.stat, number: 2, with: .connectionLost)])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: false, [here("top")], into: here("top/child")),
                fileSystem: provider(fileSystem))
            await #expect(throws: VFSError.connectionLost) { try await consumer.run() }
            #expect(await consumer.items.isEmpty)
            try await consumer.run()
            #expect(await consumer.all.map(\.item.lastError) == [.nameInvalid("top")])
            try await consumer.checkComplete()
        }
    }

    // MARK: Directories that join while the lister runs

    @Test func aDirectoryThatIsToBeCopiedInsteadIsListed() async throws {
        let fileSystem = try await memory(tree)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: true, [here("other"), here("top/file")], into: here("topmost")),
                fileSystem: provider(fileSystem),
                onHandOver: { consumer, handOver in
                    guard let first = handOver.items.first, first.item.source == (try? here("other")) else { return }
                    #expect(throws: Never.self) { try consumer.copyInstead(first.item.id) }
                })
            try await consumer.run()
            #expect(await consumer.sourcePaths == (try ["other", "top/file", "other/file"].map(path)))
            let child = try #require(await consumer.all.last)
            #expect(child.item.action == .copy)
            #expect(child.removeSourceAfter)
            #expect(child.item.destination == (try here("topmost/other/file")))
            try await consumer.checkComplete()
        }
    }

    /// The last directory that was to be listed is that of the source on the other file system.
    @Test func aDirectoryThatJoinsDuringTheLastListingIsListedToo() async throws {
        let listed = Recorder<VFSPath>()
        let renamed = try here("other")
        let (consumers, handOut) = AsyncStream.makeStream(of: ExpansionConsumer.self)
        let near = HookedFileSystem(
            wrapped: try await memory(tree), beforeBatch: { path, number in if number == 0 { listed.append(path) } })
        let away = HookedFileSystem(
            wrapped: try await memory([TreeNode("c", .directory([file]))], id: far),
            beforeBatch: { path, number in
                if number == 0 { listed.append(path) }
                // Before the end of the listing.
                guard number == 1 else { return }
                for await consumer in consumers {
                    let other = try #require(await consumer.all.first { $0.item.source == renamed })
                    try await consumer.copyInstead(other.item.id)
                    break
                }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: true, [renamed, there("c")], into: here("topmost")),
                fileSystem: provider(near, away))
            handOut.yield(consumer)
            try await consumer.run()
            #expect(await consumer.sourcePaths == (try ["other", "c", "c/file", "other/file"].map(path)))
            #expect(listed.values == (try ["c", "other"].map(path)))
            try await consumer.checkComplete()
        }
    }
}
