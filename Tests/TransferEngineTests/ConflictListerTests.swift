import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let file = TreeNode("file", .file(size: 1, seed: 1))

private func folder(_ name: String, _ children: [TreeNode]) -> TreeNode { TreeNode(name, .directory(children)) }

private func named(_ names: String...) -> [TreeNode] { names.map { TreeNode($0, .file(size: 1, seed: 1)) } }

/// Lists one entry at a time.
private func slow(_ nodes: [TreeNode], id: FileSystemID = .local) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(id: id, listBatchSize: 1)
    try await TreeBuilder.build(nodes, in: .root, on: fileSystem)
    return fileSystem
}

private func job(move: Bool = false, _ sources: [Location], into directory: Location) -> TransferJob {
    let sources = sources.map { SourceRef(location: $0) }
    return newJob(
        move
            ? .move(sources: sources, destinationDirectory: directory)
            : .copy(sources: sources, destinationDirectory: directory))
}

/// Hands the consumer to a hook that was made before it.
private final class Handle: Sendable {
    private let consumer = Watched<ExpansionConsumer?>(nil)
    /// The items that are not sources.
    private let children = Watched(0)

    func set(_ consumer: ExpansionConsumer) { self.consumer.update { $0 = consumer } }

    func saved(_ handOver: ExpansionConsumer.HandOver) {
        children.update { $0 += handOver.items.count { $0.parentItemID != nil } }
    }

    /// A listing delivers its next batch before the last one is saved, so a hook has to wait for the items that it
    /// expects.
    func consumer(withChildren count: Int) async throws -> ExpansionConsumer {
        await children.wait { $0 >= count }
        return try #require(consumer.value)
    }
}

extension ExpansionConsumer {
    fileprivate func item(from source: String) throws -> TransferItem {
        let path = try path(source)
        return try #require(all.first { $0.item.source?.path == path }, "no item from \(source)")
    }

    fileprivate func ask(about source: String) throws {
        try move(item(from: source).item.id, through: [.needsDecision])
    }

    fileprivate func answer(about source: String) throws {
        try move(item(from: source).item.id, through: [.pending])
    }

    fileprivate func children(of source: String) throws -> [TransferItem] {
        let id = try item(from: source).item.id
        return all.filter { $0.parentItemID == id }
    }
}

extension TransferQueue {
    fileprivate func set(_ state: JobItem.State, ofFolder name: String, in job: JobID) throws {
        let record = try #require(active[job])
        let item = try #require(record.items.values.first { $0.name == name && $0.item.kind == .directory })
        try change(record) { try $0.update(item.item.id) { $0.state = state } }
    }

    /// What an answer will do.
    fileprivate func listAgain(_ job: JobID) throws {
        let record = try #require(active[job])
        record.expansion?.waitsForDecision = false
        startLister(of: record)
    }

    fileprivate func listerWaitsForDecision(_ job: JobID) -> Bool {
        active[job]?.lister == nil && active[job]?.expansion?.waitsForDecision == true
    }

    fileprivate func isListing(_ job: JobID) -> Bool { active[job]?.lister != nil }

    fileprivate func unlisted(_ job: JobID) throws -> Int { try journal.pendingDirectories(of: job).count }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_ConflictsLister {
    // MARK: Children follow their folder

    /// Keep both: the folder gets its new name between its first child and the second.
    @Test func childrenGoWhereTheirFolderIsByThen() async throws {
        let handle = Handle()
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", named("x", "y"))]),
            beforeBatch: { _, number in
                guard number == 1 else { return }
                let consumer = try await handle.consumer(withChildren: 1)
                let id = try await consumer.item(from: "a").item.id
                try await consumer.update(id) { $0.resultPath = try? path("in/a 2") }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job([here("a")], into: here("in")), fileSystem: provider(source),
                onHandOver: { _, handOver in handle.saved(handOver) })
            handle.set(consumer)
            try await consumer.run()
            #expect(
                try await consumer.children(of: "a").map(\.item.destination)
                    == [here("in/a/x"), here("in/a 2/y")])
            try await consumer.checkComplete()
        }
    }

    // MARK: A merging move

    private static let merged = [
        folder("a", [folder("deep", [file]), file, TreeNode("link", .symlink(target: "file"))])
    ]

    /// Links are not judged here, because a rename keeps them.
    @Test func theChildrenOfAMergingMoveAreRenamed() async throws {
        var withoutLinks = Capabilities.inMemoryDefault
        withoutLinks.symlinks = false
        let source = try await memory(Self.merged).view(capabilities: withoutLinks)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: true, [here("a")], into: here("in")),
                fileSystem: provider(source),
                onHandOver: { consumer, handOver in
                    guard let first = handOver.items.first, first.parentItemID == nil else { return }
                    #expect(throws: Never.self) {
                        try consumer.copyInstead(first.item.id)
                        try consumer.update(first.item.id) {
                            $0.conflict = JobItem.ItemConflict(kind: .directoryExists, decision: .merge)
                        }
                    }
                })
            try await consumer.run()
            let children = try await consumer.children(of: "a")
            #expect(children.map(\.item.source) == (try ["a/deep", "a/file", "a/link"].map(here)))
            #expect(children.map(\.item.destination) == (try ["in/a/deep", "in/a/file", "in/a/link"].map(here)))
            #expect(
                children.allSatisfy {
                    $0.item.action == .moveByRename && !$0.removeSourceAfter && $0.item.state == .pending
                })
            // A folder moves as a whole.
            #expect(await consumer.all.count == 4)
            try await consumer.checkComplete()
        }
    }

    /// Between two file systems nothing can be renamed.
    @Test func theChildrenOfAMergeBetweenFileSystemsAreCopiedAndRemoved() async throws {
        let source = try await memory(Self.merged)
        let destination = try await memory([], id: far)
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job(move: true, [here("a")], into: .at("in", on: far)),
                fileSystem: provider(source, destination),
                onHandOver: { consumer, handOver in
                    guard let first = handOver.items.first, first.parentItemID == nil else { return }
                    #expect(throws: Never.self) {
                        try consumer.update(first.item.id) {
                            $0.conflict = JobItem.ItemConflict(kind: .directoryExists, decision: .merge)
                        }
                    }
                })
            try await consumer.run()
            #expect(await consumer.all.count == 5)
            #expect(await consumer.all.allSatisfy { $0.item.action == .copy && $0.removeSourceAfter })
            try await consumer.checkComplete()
        }
    }

    // MARK: Folders that wait for a decision

    /// `moment` is the batch of the listing before which the question comes up; -1 is before the listing, and 2 is
    /// its end. The first child is saved at once and the second only at the end.
    @Test(arguments: [-1, 0, 1, 2])
    func anUndecidedFolderGetsNoMoreChildren(moment: Int) async throws {
        let handle = Handle()
        let isAnswered = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", named("x", "y")), folder("b", [folder("c", [file])]), file]),
            beforeBatch: { directory, number in
                guard number == moment, directory == (try path("a")), !isAnswered.value else { return }
                try await handle.consumer(withChildren: min(number, 1)).ask(about: "a")
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job([here("a"), here("b"), here("file")], into: here("in")),
                fileSystem: provider(source),
                onHandOver: { consumer, handOver in
                    handle.saved(handOver)
                    guard moment == -1, consumer.items.count == 1, !handOver.items.isEmpty else { return }
                    #expect(throws: Never.self) { try consumer.ask(about: "a") }
                })
            handle.set(consumer)
            try await consumer.run()

            // The rest is listed to the end.
            #expect(await consumer.waitsForDecision)
            #expect(await !consumer.job.job.counters.expansionComplete)
            let undecided = try await consumer.item(from: "a")
            #expect(undecided.item.state == .needsDecision)
            #expect(try await consumer.unlisted() == [undecided.item.id])
            #expect(try await consumer.children(of: "a").count == (moment > 0 ? 1 : 0))
            #expect(try await consumer.item(from: "file").item.state == .pending)
            #expect(try await consumer.item(from: "b/c/file").item.state == .pending)
            try await consumer.checkAgreement()

            // Without an answer nothing more comes, and nothing twice.
            let count = await consumer.items.count
            try await consumer.run()
            #expect(await consumer.items.count == count)
            #expect(await consumer.waitsForDecision)

            isAnswered.update { $0 = true }
            try await consumer.answer(about: "a")
            try await consumer.run()
            #expect(await !consumer.waitsForDecision)
            #expect(try await consumer.children(of: "a").map(\.item.source) == [here("a/x"), here("a/y")])
            try await consumer.checkComplete()
        }
    }

    /// Every child is saved already when the question comes up.
    @Test func anUndecidedFolderIsNotListedAlsoWithoutMoreChildren() async throws {
        let handle = Handle()
        let isAnswered = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", named("x"))]),
            beforeBatch: { _, number in
                if number == 1, !isAnswered.value {
                    try await handle.consumer(withChildren: 1).ask(about: "a")
                }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job([here("a")], into: here("in")), fileSystem: provider(source),
                onHandOver: { _, handOver in handle.saved(handOver) })
            handle.set(consumer)
            try await consumer.run()
            #expect(await consumer.items.count == 2)
            #expect(try await consumer.unlisted().count == 1)
            #expect(await consumer.waitsForDecision)

            isAnswered.update { $0 = true }
            try await consumer.answer(about: "a")
            try await consumer.run()
            #expect(await consumer.items.count == 2)
            try await consumer.checkComplete()
        }
    }

    @Test func aFolderBelowAnUndecidedOneWaitsToo() async throws {
        let handle = Handle()
        let isAnswered = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", [folder("b", named("x", "y")), folder("c", [file])])]),
            beforeBatch: { directory, number in
                if number == 1, directory == (try path("a/b")), !isAnswered.value {
                    try await handle.consumer(withChildren: 3).ask(about: "a")
                }
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job([here("a")], into: here("in")), fileSystem: provider(source),
                onHandOver: { _, handOver in handle.saved(handOver) })
            handle.set(consumer)
            try await consumer.run()
            #expect(await consumer.waitsForDecision)
            #expect(await consumer.sourcePaths == (try ["a", "a/b", "a/c", "a/b/x"].map(path)))
            #expect(
                try await consumer.unlisted()
                    == [consumer.item(from: "a/b").item.id, consumer.item(from: "a/c").item.id])

            isAnswered.update { $0 = true }
            try await consumer.answer(about: "a")
            try await consumer.run()
            #expect(
                await consumer.sourcePaths == (try ["a", "a/b", "a/c", "a/b/x", "a/b/y", "a/c/file"].map(path)))
            try await consumer.checkComplete()
        }
    }

    @Test func anUndecidedFolderDoesNotFail() async throws {
        let handle = Handle()
        let isAnswered = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", named("x"))]),
            beforeBatch: { directory, _ in
                if isAnswered.value { return }
                try await handle.consumer(withChildren: 0).ask(about: "a")
                throw VFSError.permissionDenied(directory)
            })
        try await withJournalDirectory { directory in
            let consumer = try ExpansionConsumer(
                journalIn: directory, job: job([here("a")], into: here("in")), fileSystem: provider(source),
                onHandOver: { _, handOver in handle.saved(handOver) })
            handle.set(consumer)
            try await consumer.run()
            #expect(try await consumer.item(from: "a").item.state == .needsDecision)
            #expect(try await consumer.unlisted().count == 1)

            isAnswered.update { $0 = true }
            try await consumer.answer(about: "a")
            try await consumer.run()
            #expect(try await consumer.children(of: "a").count == 1)
            try await consumer.checkComplete()
        }
    }

    // MARK: In the queue

    /// Nothing runs, because the destination is not connected. `asked` is the folder whose listing brings up the
    /// question about `a`.
    @Test(arguments: ["a", "a/b"])
    func theQueueDoesNotStartTheListerBeforeTheAnswer(asked: String) async throws {
        let listings = Watched(0)
        let queues = Watched<TransferQueue?>(nil)
        let source = HookedFileSystem(
            wrapped: try await slow([folder("a", [folder("b", [file])]), folder("c", [file])]),
            beforeBatch: { directory, number in
                guard number == 0 else { return }
                listings.update { $0 += 1 }
                guard directory == (try path(asked)), let queue = queues.value else { return }
                let job = try #require(try await queue.jobs().first)
                try await queue.set(.needsDecision, ofFolder: "a", in: job.id)
            })
        let sessions = FakeSessions([source, try await memory([], id: far)])
        sessions.setStatus(of: far, isConnected: false)
        try await withQueue(sessions: sessions) { test in
            queues.update { $0 = test.queue }
            let job = try await test.queue.submit(
                job([here("a"), here("c")], into: there("in")).job.spec)
            #expect(await test.queue.wait { $0.listerWaitsForDecision(job) })
            #expect(try await test.queue.items(of: job).contains { $0.item.source == (try? here("c/file")) })
            #expect(try await test.queue.unlisted(job) == 1)
            #expect(try await test.queue.jobs().first?.counters.expansionComplete == false)

            let before = listings.value
            try await test.queue.pause(job)
            try await test.queue.resume(job)
            #expect(await test.queue.listerWaitsForDecision(job))
            #expect(listings.value == before)

            queues.update { $0 = nil }
            try await test.queue.set(.pending, ofFolder: "a", in: job)
            try await test.queue.listAgain(job)
            #expect(await test.queue.wait { !$0.isListing(job) })
            #expect(try await test.queue.jobs().first?.counters.expansionComplete == true)
            #expect(try await test.queue.items(of: job).count == 5)
            #expect(try await test.queue.unlisted(job) == 0)
        }
    }

    /// The rename of `a` turns out to be impossible while the lister waits for the answer about `c`.
    @Test func aFolderThatJoinsMeanwhileIsListed() async throws {
        let mayAnswer = Watched(false)
        let queues = Watched<TransferQueue?>(nil)
        let local = try await slow([folder("a", named("x", "y"))])
        let away = HookedFileSystem(
            wrapped: try await slow([folder("c", [file])], id: far),
            beforeBatch: { _, number in
                guard number == 0, let queue = queues.value else { return }
                let job = try #require(try await queue.jobs().first)
                try await queue.set(.needsDecision, ofFolder: "c", in: job.id)
            })
        let performer = FakePerformer { work in
            guard work.item.name == "a", work.item.item.action == .moveByRename else { return }
            await mayAnswer.wait { $0 }
            throw NeedsExpansion()
        }
        // One slot, which `a` has, so that `c` is still pending when it is listed.
        try await withQueue(runningItems: 1, sessions: FakeSessions([local, away]), performer: performer) { test in
            queues.update { $0 = test.queue }
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .move(
                        sources: [SourceRef(location: .at("a")), SourceRef(location: .at("c", on: far))],
                        destinationDirectory: .at("in"))))
            #expect(await test.queue.wait { $0.listerWaitsForDecision(job) })
            mayAnswer.update { $0 = true }
            try await test.items(of: job) { items in items.count { $0.parentItemID != nil } == 2 }
            #expect(await test.queue.wait { $0.listerWaitsForDecision(job) })
            #expect(try await test.queue.unlisted(job) == 1)
        }
    }
}
