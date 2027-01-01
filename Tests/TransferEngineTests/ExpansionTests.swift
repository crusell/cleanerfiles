import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

private func files(_ count: Int) -> [TreeNode] {
    (0..<count).map { TreeNode(name($0), .file(size: 0, seed: 1)) }
}

/// Sorts like the number.
private func name(_ number: Int) -> String {
    String(String(number + 100_000).dropFirst())
}

/// The destination of `copyJob`. Nothing is there, and nothing writes to it.
private let away = InMemoryFileSystem(id: far)

private func copyJob(_ sources: [Location]) throws -> TransferJob {
    newJob(.copy(sources: sources.map { SourceRef(location: $0) }, destinationDirectory: try there("in")))
}

/// Every entry below `directory`, breadth-first. A second walk, written without the engine.
private func walk(_ directory: VFSPath, on fileSystem: any FileSystem) async throws -> [(path: VFSPath, entry: Entry)] {
    var result: [(VFSPath, Entry)] = []
    var directories = [directory]
    while !directories.isEmpty {
        let next = directories.removeFirst()
        for entry in try await fileSystem.entries(next) {
            let path = try next.appending(entry.name)
            result.append((path, entry))
            if entry.kind == .directory { directories.append(path) }
        }
    }
    return result
}

private struct ForeignError: Error {
    let secret = "raw server text"
}

/// Holds each `stat` until the test lets it answer.
private final class StatGate: Sendable {
    /// One element for each call that waits: finish it and the call answers. A cancelled call answers by itself.
    let calls: AsyncStream<AsyncStream<Void>.Continuation>
    private let arrival: AsyncStream<AsyncStream<Void>.Continuation>.Continuation
    private let inFlight = Mutex((now: 0, most: 0))

    init() {
        (calls, arrival) = AsyncStream.makeStream()
    }

    /// The most calls that waited at one time.
    var most: Int { inFlight.withLock { $0.most } }

    func pass() async {
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        inFlight.withLock {
            $0.now += 1
            $0.most = max($0.most, $0.now)
        }
        defer { inFlight.withLock { $0.now -= 1 } }
        arrival.yield(answer)
        for await _ in answered {}
    }

    /// Answers `count` calls one at a time, the newest first. The first is alone; then each answer waits until `window`
    /// calls wait, or all that are left.
    func answer(_ count: Int, window: Int) async throws {
        var calls = calls.makeAsyncIterator()
        try #require(await calls.next()).finish()
        var held: [AsyncStream<Void>.Continuation] = []
        var asked = 1
        while asked < count || !held.isEmpty {
            while held.count < window, asked < count {
                held.append(try #require(await calls.next()))
                asked += 1
            }
            held.removeLast().finish()
        }
    }
}

extension ExpansionConsumer {
    fileprivate func item(_ text: String) throws -> TransferItem {
        let source = try path(text)
        return try #require(all.first { $0.item.source?.path == source }, "no item for \(text)")
    }

    /// The directories that the journal has still to list.
}

// The time limit only ends a test that hangs; nothing here depends on time.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Expansion {
    // MARK: One item per entry

    @Test(arguments: [1, 2, 3, 4, 5] as [UInt64])
    func everyEntryBecomesOneItem(seed: UInt64) async throws {
        let tree =
            TreeBuilder.random(seed: seed) + [
                TreeNode("empty", .directory([])),
                TreeNode(
                    "links",
                    .directory([
                        TreeNode("dangling", .symlink(target: "nowhere")),
                        TreeNode("deep", .directory([TreeNode("file", .file(size: 7, seed: 1))])),
                        TreeNode("to deep", .symlink(target: "deep")),
                    ])),
            ]
        let source = try await memory([TreeNode("top", .directory(tree))])
        let expected = try await walk(.root, on: source)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]),
                fileSystem: provider(source, InMemoryFileSystem(id: far)))
            try await consumer.run()

            let items = await consumer.all
            #expect(items.map(\.item.source) == expected.map { Location(fileSystem: .local, path: $0.path) })
            let ids = Dictionary(uniqueKeysWithValues: items.map { ($0.item.source?.path, $0.item.id) })
            for (item, (path, entry)) in zip(items, expected) {
                let kind: JobItem.Kind =
                    switch entry.kind {
                    case .directory: .directory
                    case .symlink: .symlink
                    case .file, .other: .file
                    }
                #expect(item.item.kind == kind)
                #expect(item.item.action == .copy)
                #expect(item.item.state == .pending)
                #expect(item.parentItemID == (path.components.count == 1 ? nil : ids[path.parent]))
                #expect(
                    item.item.destination
                        == Location(
                            fileSystem: far,
                            path: try VFSPath(components: [FileName(raw: Data("in".utf8))] + path.components)))
                #expect(item.item.size == (kind == .file ? entry.size : 0))
                #expect(item.sourceSnapshot == Snapshot(size: entry.size, modified: entry.modified, etag: nil))
                #expect(!item.removeSourceAfter)
            }
            try await consumer.checkComplete()
        }
    }

    /// The root of a file system has no name of its own. It goes to another file system: on its own it would be
    /// copied into itself.
    @Test(arguments: ["a", ""])
    func aNewNameIsUsedForTheDestinationOnly(source path: String) async throws {
        let source = try await memory([TreeNode("a", .directory(files(1)))])
        let job = newJob(
            .copy(
                sources: [SourceRef(location: try here(path), newName: FileName(raw: Data("b".utf8)))],
                destinationDirectory: path.isEmpty ? try there("in") : try here("in")))
        let below = path.isEmpty ? ["", "/a", "/a/\(name(0))"] : ["", "/\(name(0))"]
        let sources = try below.map { try here(path + $0) }
        let destinations = try below.map { path.isEmpty ? try there("in/b" + $0) : try here("in/b" + $0) }
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job, fileSystem: provider(source, InMemoryFileSystem(id: far)))
            try await consumer.run()
            #expect(await consumer.all.map(\.item.source) == sources)
            #expect(await consumer.all.map(\.item.destination) == destinations)
        }
    }

    // MARK: Symbolic links

    private static let linkTree = [
        TreeNode(
            "top",
            .directory([
                TreeNode("dir", .directory([TreeNode("file", .file(size: 1, seed: 1))])),
                TreeNode("to dir", .symlink(target: "dir")),
                TreeNode("up", .symlink(target: "..")),
            ])),
        TreeNode("top link", .symlink(target: "top")),
    ]

    @Test func linksAreNeverFollowed() async throws {
        let source = try await memory(Self.linkTree)
        let asked = Recorder<VFSPath>()
        let destination = HookedFileSystem(
            wrapped: InMemoryFileSystem(id: far), beforeCapabilities: { asked.append($0) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top"), here("top link")]),
                fileSystem: provider(source, destination))
            try await consumer.run()
            #expect(
                await consumer.sourcePaths
                    == (try ["top", "top link", "top/dir", "top/to dir", "top/up", "top/dir/file"].map(path)))
            #expect(await consumer.all.allSatisfy { $0.item.state == .pending })
            #expect(asked.values == [try path("in")])
        }
    }

    @Test(arguments: [true, false])
    func linksAreSkippedWhereTheDestinationHasNone(isMove: Bool) async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.symlinks = false
        let source = try await memory(Self.linkTree)
        let sources = [try here("top"), try here("top link")]
        let job =
            isMove
            ? newJob(.move(sources: sources.map { SourceRef(location: $0) }, destinationDirectory: try there("in")))
            : try copyJob(sources)
        let destination = InMemoryFileSystem(id: far, capabilities: capabilities)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job, fileSystem: provider(source, destination))
            try await consumer.run()
            #expect(await consumer.items.count == 6)
            for item in await consumer.all {
                let isLink = item.item.kind == .symlink
                #expect(item.item.state == (isLink ? .skipped : .pending))
                #expect(item.item.warnings == (isLink ? ["symlinkSkipped"] : []))
            }
            #expect(await consumer.job.job.counters.itemsSkipped == 3)
            try await consumer.checkComplete()
        }
    }

    @Test func aLinkIsDeletedLikeAFile() async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.symlinks = false
        let tree = try await memory(Self.linkTree)
        let asked = Recorder<VFSPath>()
        let source = HookedFileSystem(
            wrapped: tree.view(capabilities: capabilities), beforeCapabilities: { asked.append($0) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(.delete(targets: [try here("top"), try here("top link")])),
                fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.items.count == 6)
            #expect(
                await consumer.all.allSatisfy {
                    $0.item.state == ($0.item.kind == .directory ? .awaitingChildren : .pending)
                        && $0.item.action == .delete && $0.item.destination == nil
                })
            // Only whether the folder itself can go, which is asked of the folder that holds it.
            #expect(asked.values == [.root])
        }
    }

    /// A folder needs it, because a second route could lead from the destination into the source.
    @Test func aJobOfFilesDoesNotWaitForItsDestination() async throws {
        let source = try await memory(files(3))
        try await withJournalDirectory { directory in
            // The provider has no destination, so asking for it would fail.
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<3).map { try here(name($0)) }), fileSystem: provider(source))
            try await consumer.run()
            #expect(await consumer.items.count == 3)
        }
    }

    // MARK: Back-pressure

    @Test func theListerStopsAbove10000PendingItemsAndContinuesBelow5000() async throws {
        let source = try await memory([TreeNode("top", .directory(files(16_500)))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            let run = await consumer.start()
            defer { run.cancel() }

            try #require(await consumer.listerWaits(1))
            #expect((10_001...10_500).contains(await consumer.pendingItems))
            let before = await consumer.handOvers.count

            await consumer.setPendingItems(5_000)
            try #require(await consumer.listerWaits(2))
            #expect(await consumer.handOvers.count == before)

            await consumer.setPendingItems(4_999)
            try #require(await consumer.listerWaits(3))
            #expect(await consumer.handOvers.count > before)
            #expect((10_001...10_500).contains(await consumer.pendingItems))

            await consumer.setPendingItems(0)
            try await run.value
            #expect(
                await consumer.sourcePaths == (try [path("top")] + (0..<16_500).map { try path("top/\(name($0))") }))
            #expect(await consumer.handOvers.allSatisfy { $0.pending <= 10_500 && $0.items.count <= 500 })
        }
    }

    @Test func theListerStopsAlsoForSources() async throws {
        let source = try await memory(files(10_600))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<10_600).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            let run = await consumer.start()
            defer { run.cancel() }
            try #require(await consumer.listerWaits(1))
            #expect((10_001...10_500).contains(await consumer.pendingItems))
            #expect(await !consumer.job.job.counters.expansionComplete)

            await consumer.setPendingItems(0)
            try await run.value
            #expect(await consumer.sourcePaths == (try (0..<10_600).map { try path(name($0)) }))
            #expect(await consumer.handOvers.allSatisfy { $0.items.count <= 500 })
        }
    }

    @Test func cancellingEndsTheWait() async throws {
        let source = try await memory([TreeNode("top", .directory(files(10_600)))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            let run = await consumer.start()
            try #require(await consumer.listerWaits(1))
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(await !consumer.job.job.counters.expansionComplete)
            #expect(await consumer.items.count <= 10_501)
            try await consumer.checkAgreement()
        }
    }

    // MARK: Order and size of the batches

    @Test func theFirstSourceIsHandedOverBeforeTheSecondIsRead() async throws {
        let log = Recorder<String>()
        let source = HookedFileSystem(
            wrapped: try await memory(files(4)), beforeStat: { log.append("stat \($0.components[0].display)") },
            beforeCapabilities: { log.append("capabilities \($0.components[0].display)") })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<4).map { try here(name($0)) }),
                fileSystem: provider(source, away),
                onHandOver: { _, handOver in
                    log.append("items \(handOver.items.compactMap(\.item.source?.path.components[0].display))")
                })
            try await consumer.run()
            #expect(
                log.values.prefix(3) == ["stat \(name(0))", "items \([name(0)])", "capabilities \(name(1))"])
            // The others are asked for at the same time, in any order.
            #expect(Set(log.values.dropFirst(3).prefix(3)) == Set((1...3).map { "stat \(name($0))" }))
            #expect(log.values.dropFirst(6) == ["items \([name(1), name(2), name(3)])", "items []"])
        }
    }

    @Test func theFirstChildrenAreHandedOverBeforeTheListingEnds() async throws {
        let (arrivals, arrival) = AsyncStream.makeStream(of: Void.self)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(files(3)))]),
            beforeBatch: { _, number in
                // The listing goes on only when the consumer has the first children.
                if number == 1 { for await _ in arrivals { break } }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { _, handOver in
                    if handOver.items.contains(where: { $0.parentItemID != nil }) { arrival.yield() }
                })
            try await consumer.run()
            #expect(await consumer.handOvers.map(\.items.count) == [1, 3, 0, 0])
            #expect(await consumer.handOvers.map { $0.listed != nil } == [false, false, true, false])
        }
    }

    @Test(arguments: [10, 700, 2_000])
    func childrenComeInBatchesOf500(listBatchSize: Int) async throws {
        let source = InMemoryFileSystem(listBatchSize: listBatchSize)
        try await TreeBuilder.build([TreeNode("top", .directory(files(1_700)))], in: .root, on: source)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            try await consumer.run()
            let expected = listBatchSize == 10 ? [1, 10, 500, 500, 500, 190, 0] : [1, 500, 500, 500, 200, 0]
            #expect(await consumer.handOvers.map(\.items.count) == expected)
            #expect(await consumer.items.count == 1_701)
            try await consumer.checkComplete()
        }
    }

    @Test func totalsAreEstimatesUntilTheLastHandOver() async throws {
        let source = try await memory([TreeNode("top", .directory(TreeBuilder.random(seed: 9)))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            try await consumer.run()
            let counters = await consumer.handOvers.map(\.job.job.counters)
            #expect(counters.count > 2)
            #expect(counters.dropLast().allSatisfy { !$0.expansionComplete && $0.totalsAreEstimates })
            #expect(counters.last?.expansionComplete == true)
            #expect(counters.last?.totalsAreEstimates == false)
            #expect(await consumer.handOvers.last?.items.isEmpty == true)
            try await consumer.checkComplete()

            // Nothing is left to do.
            try await consumer.run()
            #expect(await consumer.handOvers.count == counters.count)
        }
    }

    // MARK: The journal first

    @Test func theJournalHoldsABatchBeforeItIsHandedOver() async throws {
        let source = try await memory([TreeNode("top", .directory(files(3) + [TreeNode("sub", .directory([]))]))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    do {
                        try consumer.checkAgreement()
                        let unlisted = try consumer.unlisted()
                        #expect(handOver.items.filter(\.isExpanded).allSatisfy { unlisted.contains($0.item.id) })
                        if let listed = handOver.listed { #expect(!unlisted.contains(listed)) }
                    } catch {
                        Issue.record(error)
                    }
                })
            try await consumer.run()
            #expect(await consumer.handOvers.count == 5)
        }
    }

    @Test func nothingIsHandedOverIfTheJournalRefuses() async throws {
        let source = try await memory(files(1))
        let job = try copyJob([here(name(0))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job, isKnown: false, fileSystem: provider(source, away))
            await #expect(throws: JournalError.unknownJob(job.job.id)) { try await consumer.run() }
            #expect(await consumer.handOvers.isEmpty)
        }
    }

    // MARK: Several sources at once

    @Test(arguments: [(0, 1), (1, 1), (8, 8), (100, 16)])
    func theOtherSourcesAreAskedForInAWindow(limit: Int, window: Int) async throws {
        var capabilities = Capabilities.inMemoryDefault
        capabilities.maxConcurrentOperations = limit
        let gate = StatGate()
        let tree = try await memory(files(40))
        let source = HookedFileSystem(
            wrapped: tree.view(capabilities: capabilities), beforeStat: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<40).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            let run = await consumer.start()
            defer { run.cancel() }
            try await gate.answer(40, window: window)
            try await run.value
            #expect(gate.most == window)
            #expect(await consumer.sourcePaths == (try (0..<40).map { try path(name($0)) }))
            try await consumer.checkComplete()
        }
    }

    /// The path may be gone or refused, which fails one source and not the job.
    @Test(arguments: [VFSError.notFound(.root), .permissionDenied(.root)])
    func sourcesAreAskedForOneByOneWithoutCapabilities(error: VFSError) async throws {
        let gate = StatGate()
        let asked = Recorder<VFSPath>()
        let source = HookedFileSystem(
            wrapped: try await memory(files(4)), beforeStat: { _ in await gate.pass() },
            beforeCapabilities: {
                asked.append($0)
                throw error
            })
        let sources = [name(0), "missing", name(1), name(2), name(3)]
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob(sources.map { try here($0) }), fileSystem: provider(source, away))
            let run = await consumer.start()
            defer { run.cancel() }
            try await gate.answer(5, window: 1)
            try await run.value
            #expect(gate.most == 1)
            #expect(asked.values == [try path("missing")])
            #expect(await consumer.sourcePaths == (try sources.map(path)))
            #expect(await consumer.all.map(\.item.state) == [.pending, .failed, .pending, .pending, .pending])
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [VFSError.connectionLost, .timedOut, .cancelled])
    func capabilitiesThatFailWithTheConnectionEndTheRun(error: VFSError) async throws {
        let once = Once()
        let source = HookedFileSystem(
            wrapped: try await memory(files(4)), beforeCapabilities: { _ in if once.first() { throw error } })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<4).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            await #expect(throws: error) { try await consumer.run() }
            #expect(await consumer.sourcePaths == [try path(name(0))])
            #expect(await !consumer.job.job.counters.expansionComplete)

            try await consumer.run()
            #expect(await consumer.sourcePaths == (try (0..<4).map { try path(name($0)) }))
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [1, 2])
    func capabilitiesAreNotAskedForOneSource(count: Int) async throws {
        let asked = Recorder<VFSPath>()
        let source = HookedFileSystem(wrapped: try await memory(files(count)), beforeCapabilities: { asked.append($0) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<count).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.items.count == count)
            #expect(asked.values.isEmpty)
        }
    }

    @Test func capabilitiesAreAskedOncePerFileSystem() async throws {
        let asked = Recorder<Location>()
        let local = HookedFileSystem(
            wrapped: try await memory(files(1_200)),
            beforeCapabilities: { asked.append(Location(fileSystem: .local, path: $0)) })
        let remote = HookedFileSystem(
            wrapped: try await memory(files(4), id: far),
            beforeCapabilities: { asked.append(Location(fileSystem: far, path: $0)) })
        let sources =
            try [here(name(0)), there(name(0)), there(name(1))] + (1..<1_200).map { try here(name($0)) }
            + [there(name(2)), there(name(3))]
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(.delete(targets: sources)), fileSystem: provider(local, remote))
            try await consumer.run()
            #expect(await consumer.all.map(\.item.source) == sources)
            #expect(asked.values == [try there(name(0)), try here(name(1))])
            try await consumer.checkComplete()
        }
    }

    @Test func cancellingEndsTheAskingForSources() async throws {
        let gate = StatGate()
        let source = HookedFileSystem(wrapped: try await memory(files(40)), beforeStat: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<40).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            let run = await consumer.start()
            defer { run.cancel() }
            var calls = gate.calls.makeAsyncIterator()
            try #require(await calls.next()).finish()
            for _ in 0..<8 { _ = try #require(await calls.next()) }
            run.cancel()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(gate.most == 8)
            #expect(await consumer.items.count == 1)
            try await consumer.checkAgreement()
        }
    }

    // MARK: Sources that fail

    @Test func aSourceThatCannotBeReadFailsAlone() async throws {
        let source = HookedFileSystem(
            wrapped: try await memory(files(4)),
            beforeStat: { path in
                if path.components[0].display == name(1) { throw VFSError.permissionDenied(path) }
                if path.components[0].display == name(2) { throw ForeignError() }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("missing")] + (0..<4).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            try await consumer.run()
            let items = await consumer.all
            #expect(items.map(\.item.state) == [.failed, .pending, .failed, .failed, .pending])
            #expect(items[0].item.lastError == .notFound(try path("missing")))
            #expect(items[2].item.lastError == .permissionDenied(try path(name(1))))
            guard case .other(_, _, let message) = items[3].item.lastError else {
                Issue.record("\(String(describing: items[3].item.lastError))")
                return
            }
            #expect(message.isEmpty)
            #expect(items[0].sourceSnapshot == nil)
            #expect(items[0].item.kind == .file)
            #expect(items[0].item.destination == (try there("in/missing")))
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [true, false])
    func theRootWithoutANewNameIsRefused(isCopy: Bool) async throws {
        let stats = Recorder<VFSPath>()
        let source = HookedFileSystem(wrapped: try await memory(files(2)), beforeStat: { stats.append($0) })
        let sources = [try here(name(0)), try here(""), try here(name(1))]
        let job = isCopy ? try copyJob(sources) : newJob(.delete(targets: sources))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            let items = await consumer.all
            #expect(items.map(\.item.state) == [.pending, .failed, .pending])
            #expect(items[1].item.lastError == .nameInvalid(""))
            #expect(items[1].item.destination == nil)
            #expect(items[1].sourceSnapshot == nil)
            #expect(stats.values == [try path(name(0)), try path(name(1))])
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [100, 700], [VFSError.timedOut, .connectionLost])
    func aRetryableErrorAmongTheSourcesLosesNone(index: Int, error: VFSError) async throws {
        // The calls are counted from 1.
        let source = FaultyFileSystem(
            try await memory(files(1_200)), faults: [.failCall(.stat, number: index + 1, with: error)])
        let paths = try (0..<1_200).map { try path(name($0)) }
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob((0..<1_200).map { try here(name($0)) }),
                fileSystem: provider(source, away))
            await #expect(throws: error) { try await consumer.run() }
            let first = await consumer.sourcePaths
            #expect(first == Array(paths.prefix(index < 501 ? 1 : 501)))
            #expect(await !consumer.job.job.counters.expansionComplete)

            try await consumer.run()
            #expect(await consumer.sourcePaths == paths)
            try await consumer.checkComplete()
        }
    }

    // MARK: Directories that fail

    @Test func aDirectoryThatDisappearsFailsOnlyItsOwnSubtree() async throws {
        let sub = TreeNode.Content.directory([TreeNode("sub", .directory(files(2)))])
        let tree = try await memory([
            TreeNode("top", .directory([TreeNode("a", sub), TreeNode("gone", sub), TreeNode("z", sub)]))
        ])
        let gone = try path("top/gone")
        let source = HookedFileSystem(
            wrapped: tree,
            beforeBatch: { path, number in
                if path == gone, number == 0 { try await tree.removeTree(gone) }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            try await consumer.run()
            let failed = await consumer.all.filter { $0.item.state == .failed }
            #expect(failed.map(\.item.source) == [try here("top/gone")])
            #expect(failed.map(\.item.lastError) == [.notFound(gone)])
            // Everything that is still there, and the directory that is not.
            let expected = try await walk(.root, on: tree).map(\.path) + [gone]
            #expect(await Set(consumer.sourcePaths) == Set(expected))
            #expect(await consumer.items.count == expected.count)
            try await consumer.checkComplete()
        }
    }

    @Test func aDirectoryThatFailsHalfwayKeepsTheChildrenItHas() async throws {
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(files(700)))]),
            beforeBatch: { path, number in
                if number == 1 { throw VFSError.permissionDenied(path) }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            try await consumer.run()
            #expect(try await consumer.item("top").item.state == .failed)
            // The other 200 were found too, but not saved.
            #expect(await consumer.items.count == 501)
            #expect(await consumer.pendingItems == 500)
            try await consumer.checkComplete()
        }
    }

    @Test func aNameThatCannotBePartOfAPathFailsItsDirectory() async throws {
        let tree = [
            TreeNode("a", .directory([TreeNode("bad", .file(size: 1, seed: 1))])), TreeNode("b", .directory([])),
        ]
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(tree))]),
            listed: { entry in
                guard entry.name.display == "bad" else { return entry }
                return Entry(
                    name: FileName(raw: Data("../bad".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.sourcePaths == (try ["top", "top/a", "top/b"].map(path)))
            #expect(try await consumer.item("top/a").item.lastError == .nameInvalid("../bad"))
            #expect(try await consumer.item("top/b").item.state == .pending)
            try await consumer.checkComplete()
        }
    }

    /// Except `needsDecision`: then the directory is left as it is.
    @Test(
        arguments: [
            [], [.running], [.running, .awaitingChildren], [.running, .verifying], [.running, .paused],
            [.running, .waitingForConnection], [.running, .retryWait],
        ] as [[JobItem.State]])
    func aDirectoryFailsFromEveryStateThatItCanBeIn(states: [JobItem.State]) async throws {
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(files(3)))]),
            beforeBatch: { path, number in
                if number == 1 { throw VFSError.permissionDenied(path) }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let top = handOver.items.first, top.isExpanded, top.item.state == .pending else { return }
                    #expect(throws: Never.self) { try consumer.move(top.item.id, through: states) }
                })
            try await consumer.run()
            let top = try await consumer.item("top")
            #expect(top.item.state == .failed)
            #expect(top.item.lastError == .permissionDenied(try path("top")))
            let handOver = try #require(await consumer.handOvers.first { $0.listed != nil })
            #expect(handOver.items == [top])
            #expect(handOver.listed == top.item.id)
            #expect(await consumer.items.count == 4)
            #expect(await consumer.job.job.counters.pendingDecisions == 0)
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [JobItem.State.skipped, .cancelled, .failed])
    func aDirectoryThatHasEndedIsNotListed(state: JobItem.State) async throws {
        let listed = Recorder<VFSPath>()
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory(files(1))), TreeNode("b", .directory(files(1)))]),
            beforeBatch: { path, _ in listed.append(path) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("a"), here("b")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let first = handOver.items.first, first.item.source?.path == (try? path("a")) else { return }
                    #expect(throws: Never.self) { try consumer.move(first.item.id, through: [state]) }
                })
            try await consumer.run()
            #expect(await consumer.sourcePaths == (try ["a", "b", "b/\(name(0))"].map(path)))
            #expect(try await consumer.item("a").item.state == state)
            #expect(Set(listed.values) == [try path("b")])
            try await consumer.checkComplete()
        }
    }

    @Test func aDirectoryThatIsSkippedWhileItsListingFailsStaysSkipped() async throws {
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(files(1)))]),
            beforeBatch: { path, number in
                if number == 1 { throw VFSError.permissionDenied(path) }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let parent = handOver.items.first?.parentItemID else { return }
                    #expect(throws: Never.self) { try consumer.move(parent, through: [.skipped]) }
                })
            try await consumer.run()
            #expect(try await consumer.item("top").item.state == .skipped)
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [JobItem.State.skipped, .cancelled, .failed], [100, 5_000])
    func aDirectoryThatEndsWhileItIsListedGetsNoMoreChildren(state: JobItem.State, listBatchSize: Int) async throws {
        let source = InMemoryFileSystem(listBatchSize: listBatchSize)
        try await TreeBuilder.build(
            [TreeNode("a", .directory(files(1_700))), TreeNode("b", .directory(files(1)))], in: .root, on: source)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("a"), here("b")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let parent = handOver.items.first?.parentItemID,
                        consumer.currentItem(parent).item.source?.path == (try? path("a"))
                    else { return }
                    #expect(throws: Never.self) { try consumer.move(parent, through: [state]) }
                })
            try await consumer.run()
            let first = min(listBatchSize, 500)
            #expect(await consumer.handOvers.map(\.items.count) == [1, 1, first, 0, 1, 0, 0])
            #expect(try await consumer.item("a").item.state == state)
            try await consumer.checkComplete()
        }
    }

    // DirectoryOrder does not let this happen. If it does, no children are lost.
    @Test func aDirectoryThatIsDoneBeforeItsListingIsStillListed() async throws {
        let source = try await memory([TreeNode("top", .directory(files(3)))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let top = handOver.items.first, top.isExpanded else { return }
                    #expect(throws: Never.self) { try consumer.move(top.item.id, through: [.running, .done]) }
                })
            try await consumer.run()
            #expect(await consumer.items.count == 4)
            #expect(try await consumer.item("top").item.state == .done)
            try await consumer.checkComplete()
        }
    }

    @Test func aFailedListingOfADirectoryThatIsDoneEndsTheRun() async throws {
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("top", .directory(files(3)))]),
            beforeBatch: { path, _ in throw VFSError.permissionDenied(path) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    guard let top = handOver.items.first else { return }
                    #expect(throws: Never.self) { try consumer.move(top.item.id, through: [.running, .done]) }
                })
            await #expect(throws: TransitionError.item(from: .done, to: .failed)) { try await consumer.run() }
            #expect(await !consumer.job.job.counters.expansionComplete)
            try await consumer.checkAgreement()
        }
    }

    // MARK: Interrupted and continued

    @Test(arguments: [
        VFSError.connectionLost, .timedOut, .serverBusy(), .authenticationFailed(reason: ""), .hostKeyRejected,
        .certificateRejected(reason: ""), .hostNotFound("host"), .connectionRefused, .cancelled,
    ])
    func anErrorOfTheConnectionLosesNothing(error: VFSError) async throws {
        let tree = try await memory([
            TreeNode("top", .directory(files(700) + [TreeNode("sub", .directory(files(2)))])),
            TreeNode("zeta", .directory(files(2))),
        ])
        let once = Once()
        let top = try path("top")
        let source = HookedFileSystem(
            wrapped: tree,
            beforeBatch: { path, number in
                if path == top, number == 1, once.first() { throw error }
            })
        let expected = try await walk(.root, on: tree).map(\.path)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top"), here("zeta")]), fileSystem: provider(source, away))
            await #expect(throws: error) { try await consumer.run() }
            #expect(await consumer.items.count == 502)
            #expect(await consumer.all.allSatisfy { $0.item.state == .pending })
            #expect(await !consumer.job.job.counters.expansionComplete)

            try await consumer.run()
            #expect(await consumer.sourcePaths == expected)
            try await consumer.checkComplete()
        }
    }

    @Test func aCancelledRunContinuesWithANewJournal() async throws {
        let source = try await memory([
            TreeNode("top", .directory(files(700) + [TreeNode("sub", .directory(files(2)))]))
        ])
        let expected = try await walk(.root, on: source).map(\.path)
        let job = try copyJob([here("top")])
        try await withJournalDirectory { directory in
            let first = try ExpansionConsumer(
                journalIn: directory, job: job, fileSystem: provider(source, away),
                onHandOver: { consumer, handOver in
                    if handOver.items.count == 500 { consumer.cancel() }
                })
            let run = await first.start()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(await first.items.count == 501)
            try await first.checkAgreement()

            let second = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            #expect(await second.items.count == 501)
            try await second.run()
            #expect(await second.sourcePaths == expected)
            try await second.checkComplete()
        }
    }

    @Test func aListingThatEndsBecauseOfACancellationIsNotComplete() async throws {
        let source = try await memory([TreeNode("top", .directory(files(3)))])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, away),
                onHandOver: { consumer, _ in consumer.cancel() })
            let run = await consumer.start()
            await #expect(throws: CancellationError.self) { try await run.value }
            #expect(await consumer.handOvers.count == 1)
            #expect(try await consumer.unlisted() == [try await consumer.item("top").item.id])
        }
    }

    // MARK: Errors that are final

    @Test func anOperationThatIsNotBuiltYetIsRefused() async throws {
        let operations: [JobSpec.Operation] = [
            .makeDirectory(at: try here("a")), .createFile(at: try here("a")), .createSymlink(links: []),
            .renameBatch(directory: try here("a"), renames: []),
            .setAttributes(targets: [try here("a")], changes: AttributeChanges()),
            .syncExecution(plan: SyncPlanID(), overrides: []),
            .fetchToCache(source: try here("a"), purpose: .preview),
            .uploadEditedFile(
                cachedFile: "a", destination: try there("a"),
                baseline: Snapshot(size: nil, modified: nil, etag: nil), ifRemoteChanged: .ask),
        ]
        for operation in operations {
            try await withJournalDirectory { directory in
                let consumer = try ExpansionConsumer(
                    journalIn: directory, job: newJob(operation), fileSystem: provider())
                let error = await #expect(throws: VFSError.self) { try await consumer.run() }
                guard case .unsupported = error else {
                    Issue.record("\(String(describing: error))")
                    return
                }
                #expect(await consumer.handOvers.isEmpty)
                #expect(await !consumer.job.job.counters.expansionComplete)
            }
        }
    }

    @Test func aDestinationThatCannotBeAskedAboutLinksEndsTheRun() async throws {
        let source = try await memory(Self.linkTree)
        let destination = HookedFileSystem(
            wrapped: InMemoryFileSystem(id: far), beforeCapabilities: { throw VFSError.permissionDenied($0) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: copyJob([here("top")]), fileSystem: provider(source, destination))
            await #expect(throws: VFSError.permissionDenied(try path("in"))) { try await consumer.run() }
            #expect(await consumer.sourcePaths == [try path("top")])
            #expect(try await consumer.item("top").item.state == .pending)
            #expect(await !consumer.job.job.counters.expansionComplete)
            try await consumer.checkAgreement()
        }
    }

    // MARK: Move, trash and delete

    @Test(arguments: [true, false])
    func aRenameAndATrashDoNotExpand(isMove: Bool) async throws {
        let source = try await memory([TreeNode("a", .directory(files(3))), TreeNode("b", .file(size: 5, seed: 1))])
        let targets = [try here("a"), try here("b")]
        let job = newJob(
            isMove
                ? .move(sources: targets.map { SourceRef(location: $0) }, destinationDirectory: try here("in"))
                : .trash(targets: targets))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            let items = await consumer.all
            #expect(items.map(\.item.source) == targets)
            #expect(items.allSatisfy { $0.item.action == (isMove ? .moveByRename : .trash) && !$0.removeSourceAfter })
            #expect(items.map(\.item.destination) == (isMove ? [try here("in/a"), try here("in/b")] : [nil, nil]))
            try await consumer.checkComplete()
        }
    }

    @Test func aMoveToAnotherFileSystemCopiesAndRemoves() async throws {
        let source = try await memory([TreeNode("a", .directory(files(3)))])
        let job = newJob(.move(sources: [SourceRef(location: try here("a"))], destinationDirectory: try there("in")))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.items.count == 4)
            #expect(await consumer.all.allSatisfy { $0.item.action == .copy && $0.removeSourceAfter })
        }
    }

    @Test(arguments: [1, 2, 3] as [UInt64])
    func aDeleteFinishesADirectoryAfterItsChildren(seed: UInt64) async throws {
        let source = try await memory(TreeBuilder.random(seed: seed) + Self.linkTree)
        let targets = try await source.entries(.root).map {
            Location(fileSystem: .local, path: try VFSPath.root.appending($0.name))
        }
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(.delete(targets: targets)), mode: .eager,
                fileSystem: provider(source, away))
            try await consumer.run()
            let finished = await consumer.finished
            #expect(await finished.count == consumer.items.count)
            let positions = Dictionary(uniqueKeysWithValues: finished.enumerated().map { ($1.item.id, $0) })
            for (position, item) in finished.enumerated() {
                if let parent = item.parentItemID { #expect(try #require(positions[parent]) > position) }
            }
            for item in finished { try await source.remove(try #require(item.item.source).path) }
            #expect(try await source.entries(.root).isEmpty)
            try await consumer.checkComplete()
        }
    }

    @Test(arguments: [ExpansionConsumer.Mode.eager, .whenListerWaits])
    func aDeleteOfManyEmptyDirectoriesDoesNotStop(mode: ExpansionConsumer.Mode) async throws {
        let source = try await memory([
            TreeNode("top", .directory((0..<10_600).map { TreeNode(name($0), .directory([])) }))
        ])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(.delete(targets: [try here("top")])), mode: mode,
                fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.finished.count == 10_601)
            #expect(await consumer.finished.last?.item.source == (try here("top")))
            #expect(await !consumer.listerWaits(1))
            try await consumer.checkComplete()
        }
    }

    // MARK: A folder that cannot go itself

    private static let bucketTree = [
        TreeNode(
            "bucket",
            .directory([
                TreeNode("file", .file(size: 3, seed: 1)),
                TreeNode("folder", .directory([TreeNode("inner", .file(size: 4, seed: 2))])),
            ]))
    ]

    /// Such a folder is copied, with the warning that the original stays, like a file beside it.
    @Test func aMoveFromAWhollyReadOnlyFileSystemIsExpandedAsBefore() async throws {
        let source = try await memory(Self.bucketTree).view(capabilities: capabilities { $0.readOnly = true })
        let job = newJob(
            .move(sources: [SourceRef(location: try here("bucket"))], destinationDirectory: try there("in")))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            let items = await consumer.all
            let expected = try ["bucket", "bucket/file", "bucket/folder", "bucket/folder/inner"].map(path)
            #expect(items.compactMap(\.item.source?.path) == expected)
            #expect(items.allSatisfy { $0.item.action == .copy && $0.removeSourceAfter })
            #expect(items.allSatisfy { $0.item.state == .pending && $0.sourceSnapshot != nil })
            try await consumer.checkComplete()
        }
    }

    /// Like the root of an S3 connection: a folder in it is a bucket, which cannot be removed although what is in it can.
    private func bucketed() async throws -> InMemoryFileSystem {
        let fileSystem = InMemoryFileSystem(capabilitiesAt: { path in
            capabilities { $0.readOnly = path.components.isEmpty }
        })
        try await TreeBuilder.build(
            Self.bucketTree + [
                TreeNode("other", .directory([TreeNode("folder", .directory(files(1)))])),
                TreeNode("loose", .file(size: 1, seed: 1)),
            ], in: .root, on: fileSystem.view(capabilities: .inMemoryDefault))
        return fileSystem
    }

    enum Removal: CaseIterable { case delete, moveToAnotherFileSystem, moveWithinItsOwn }

    @Test(arguments: Removal.allCases)
    func aFolderThatCannotGoItselfIsRefusedBeforeItIsListed(_ removal: Removal) async throws {
        let bucketed = try await bucketed()
        let before = try await walk(.root, on: bucketed).map(\.path)
        let listed = Recorder<VFSPath>()
        let source = HookedFileSystem(wrapped: bucketed, beforeBatch: { path, _ in listed.append(path) })
        let bucket = try here("bucket")
        let sources = [SourceRef(location: bucket)]
        let operation: JobSpec.Operation =
            switch removal {
            case .delete: .delete(targets: [bucket])
            case .moveToAnotherFileSystem: .move(sources: sources, destinationDirectory: try there("in"))
            case .moveWithinItsOwn: .move(sources: sources, destinationDirectory: try here("other"))
            }
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(operation), fileSystem: provider(source, away))
            try await consumer.run()
            let items = await consumer.all
            #expect(items.map(\.item.source) == [bucket])
            #expect(items.map(\.item.state) == [.failed])
            #expect(items.map(\.item.lastError) == [.readOnly])
            #expect(items.map(\.item.kind) == [.directory])
            // So that Retry looks at it again, and does not take it for one that only has to be listed.
            #expect(items.map(\.sourceSnapshot) == [nil])
            try await consumer.checkComplete()
        }
        #expect(listed.values == [])
        #expect(try await walk(.root, on: bucketed).map(\.path) == before)
    }

    @Test func aRefusedSourceDoesNotStopTheOthers() async throws {
        let source = try await bucketed()
        let job = newJob(.delete(targets: [try here("bucket"), try here("other/folder"), try here("loose")]))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            let paths = try ["bucket", "other/folder", "loose", "other/folder/\(name(0))"].map(path)
            #expect(await consumer.sourcePaths == paths)
            #expect(await consumer.all.map(\.item.state) == [.failed, .awaitingChildren, .pending, .pending])
            try await consumer.checkComplete()
        }
    }

    /// A copy removes nothing, and a folder below a bucket goes like any other.
    @Test(arguments: [true, false])
    func onlyTheFolderThatStaysIsRefused(isCopy: Bool) async throws {
        let source = try await bucketed()
        let job = try isCopy ? copyJob([here("bucket")]) : newJob(.delete(targets: [here("bucket/folder")]))
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(journalIn: directory, job: job, fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.items.count == (isCopy ? 4 : 2))
            #expect(await consumer.all.allSatisfy { $0.item.state != .failed })
            try await consumer.checkComplete()
        }
    }

    /// The source was looked at, but it is not known whether it can go.
    @Test func aFolderWhoseCapabilitiesFailIsNotListed() async throws {
        let listed = Recorder<VFSPath>()
        let bucket = try path("bucket")
        let source = HookedFileSystem(
            wrapped: try await bucketed(),
            beforeCapabilities: { path in
                if path == bucket { throw VFSError.permissionDenied(path) }
            },
            beforeBatch: { path, _ in listed.append(path) })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: newJob(.delete(targets: [try here("bucket")])),
                fileSystem: provider(source, away))
            try await consumer.run()
            #expect(await consumer.all.map(\.item.lastError) == [.permissionDenied(bucket)])
            #expect(await consumer.all.map(\.sourceSnapshot) == [nil])
            try await consumer.checkComplete()
        }
        #expect(listed.values == [])
    }

    // MARK: A folder that is gone when it is listed

    /// Gone before the first batch, or after it. A delete has nothing left to do with what it has not seen; a copy
    /// has not got it, and says so.
    @Test(arguments: [0, 1], [true, false])
    func aFolderThatIsGoneWhenItIsListed(batch: Int, isDelete: Bool) async throws {
        let tree = try await memory([TreeNode("top", .directory([TreeNode("gone", .directory(files(700)))]))])
        let gone = try path("top/gone")
        let source = HookedFileSystem(
            wrapped: tree,
            beforeBatch: { path, number in
                guard path == gone, number == batch else { return }
                try await tree.removeTree(gone)
                throw VFSError.notFound(gone)
            })
        let job = try isDelete ? newJob(.delete(targets: [here("top")])) : copyJob([here("top")])
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job, mode: isDelete ? .eager : .idle,
                fileSystem: provider(source, away))
            try await consumer.run()
            // The first batch of children was saved.
            #expect(await consumer.items.count == (batch == 0 ? 2 : 502))
            let failed = await consumer.all.filter { $0.item.state == .failed }
            if isDelete {
                #expect(failed == [])
                #expect(await consumer.finished.count == consumer.items.count)
            } else {
                #expect(try await consumer.item("top/gone").item.lastError == .notFound(gone))
                #expect(try await consumer.item("top/gone").item.state == .failed)
            }
            try await consumer.checkComplete()
        }
    }
}
