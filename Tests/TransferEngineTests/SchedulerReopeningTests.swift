import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

extension TransferQueue {
    fileprivate func pendingDirectories(of job: JobID) throws -> [PendingDirectory] {
        try journal.pendingDirectories(of: job)
    }

    fileprivate func itemsInMemory(of job: JobID) -> [String] { active[job]?.items.values.map(\.name) ?? [] }

    fileprivate func isListing(_ job: JobID) -> Bool { active[job]?.lister != nil }
}

/// A directory that cannot be renamed is copied and removed item by item, for which its job is expanded again.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SchedulerReopening: SchedulerFixtures {
    private let tree = [
        TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y")]))])), small("z"),
    ]

    private static func small(_ name: String) -> TreeNode { TreeNode(name, .file(size: 10, seed: 1)) }

    private func move(_ paths: String...) throws -> JobSpec {
        JobSpec(
            operation: .move(
                sources: try paths.map { SourceRef(location: try .at($0)) }, destinationDirectory: try .at("in")))
    }

    /// Refuses to rename a directory once `mayAnswer` is true.
    private func performer(_ mayAnswer: Watched<Bool> = Watched(true)) -> FakePerformer {
        FakePerformer { work in
            guard work.item.item.kind == .directory, work.item.item.action == .moveByRename else { return }
            await mayAnswer.wait { $0 }
            throw NeedsExpansion()
        }
    }

    /// `a` was copied with everything in it, and finished last.
    private func isCopied(_ job: JobID, in test: TestQueue) async throws {
        let end = try await test.end(of: job)
        #expect(end.state == .completed)
        #expect(end.counters.expansionComplete)
        let items = try await test.queue.items(of: job)
        #expect(end.counters.itemsTotal == items.count)
        #expect(end.counters.itemsDone == items.count)
        let copied = items.filter { $0.name != "z" }
        try #require(copied.map(\.name) == ["a", "b", "x", "y"])
        #expect(copied.allSatisfy { $0.item.action == .copy && $0.removeSourceAfter && $0.item.state == .done })
        #expect(copied.map(\.parentItemID) == [nil, copied[0].item.id, copied[0].item.id, copied[1].item.id])

        let events = test.performer.now.events.compactMap { event -> String? in
            guard case .started(let performance) = event, performance.name != "z" else { return nil }
            return "\(performance.phase) \(performance.name)"
        }
        #expect(events.prefix(2) == ["start a", "start a"])
        #expect(events.dropFirst(2).sorted() == ["finish a", "finish b", "start b", "start x", "start y"])
        #expect(events.last == "finish a")
        #expect(events.filter { $0.hasSuffix("y") || $0 == "finish b" } == ["start y", "finish b"])
        #expect(try await test.queue.pendingDirectories(of: job).isEmpty)
        #expect(await test.queue.wait { $0.isEmpty })
    }

    @Test func aDirectoryIsExpandedAfterTheExpansionWasComplete() async throws {
        let mayAnswer = Watched(false)
        let source = try await memory(tree, listBatchSize: 1)
        try await withQueue(sessions: FakeSessions([source]), performer: performer(mayAnswer)) { test in
            let job = try await test.queue.submit(move("a", "z"))
            #expect(await test.queue.wait { !$0.isListing(job) })
            #expect(try await test.queue.jobs().first?.counters.expansionComplete == true)
            mayAnswer.update { $0 = true }
            try await isCopied(job, in: test)
        }
    }

    @Test func aDirectoryIsExpandedWhileOtherSourcesAreStillLookedAt() async throws {
        let mayGoOn = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory(tree, listBatchSize: 1),
            beforeStat: { path in if path.components.last?.display == "z" { await mayGoOn.wait { $0 } } })
        try await withQueue(sessions: FakeSessions([source]), performer: performer()) { test in
            let job = try await test.queue.submit(move("a", "z"))
            try await test.items(of: job) { $0.first?.item.action == .copy }
            #expect(await test.queue.isListing(job))
            #expect(try await test.queue.pendingDirectories(of: job).map(\.depth) == [0])
            mayGoOn.update { $0 = true }
            try await isCopied(job, in: test)
        }
    }

    /// A directory that is refused before it is listed is never listed, so nothing waits for that.
    @Test func aRefusedDirectoryDoesNotStayInMemory() async throws {
        let source = try await memory(tree)
        try await withQueue(sessions: FakeSessions([source]), performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("a")), SourceRef(location: .at("z"))],
                        destinationDirectory: .at("a/b"))))
            await test.performer.started(1)
            #expect(await test.queue.wait { !$0.isListing(job) })
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.failed, .running])
            #expect(await test.queue.itemsInMemory(of: job) == ["z"])
            test.performer.releaseAll()
            #expect(try await test.end(of: job).state == .completedWithErrors)
        }
    }

    /// The performer has refused, and the run still closes its session.
    @Test(arguments: [true, false])
    func aCommandBeforeTheRunHasEnded(isPause: Bool) async throws {
        let isClosing = Watched(false)
        let mayClose = Watched(false)
        let source = try await memory(tree, listBatchSize: 1)
        let sessions = FakeSessions(
            [source],
            onClose: { _, _ in
                isClosing.update { $0 = true }
                await mayClose.wait { $0 }
            })
        try await withQueue(sessions: sessions, performer: performer()) { test in
            let job = try await test.queue.submit(move("a"))
            await isClosing.wait { $0 }
            if isPause { try await test.queue.pause(job) } else { try await test.queue.cancel(job) }
            mayClose.update { $0 = true }
            if isPause {
                let item = try await test.item(of: job, in: .paused)
                #expect(item.item.action == .copy)
                #expect(try await test.queue.pendingDirectories(of: job).count == 1)
                try await test.queue.resume(job)
                try await isCopied(job, in: test)
            } else {
                #expect(await test.queue.wait { $0.isEmpty })
                #expect(try await test.queue.items(of: job).map(\.item.action) == [.moveByRename])
                #expect(try await test.queue.pendingDirectories(of: job).isEmpty)
            }
        }
    }

    @Test func aCancelWhileTheDirectoryIsListed() async throws {
        let never = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory(tree, listBatchSize: 1),
            beforeBatch: { _, number in
                // Until the listing is cancelled.
                if number == 1 { await never.wait { $0 } }
            })
        try await withQueue(sessions: FakeSessions([source]), performer: performer()) { test in
            let job = try await test.queue.submit(move("a"))
            try await test.items(of: job) { $0.count == 2 }
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.isEmpty })
            #expect(try await test.state(of: job) == .cancelled)
            let items = try await test.queue.items(of: job)
            #expect(items.first?.item.state == .cancelled)
            #expect(items.allSatisfy { $0.item.state.isTerminal })
        }
    }

    @Test func aStoppedRenameIsTriedAgain() async throws {
        let attempts = Watched(0)
        let performer = FakePerformer { _ in
            attempts.update { $0 += 1 }
            guard attempts.value == 1 else { return }
            // Until the task is cancelled.
            await Watched(0).wait { _ in false }
            throw NeedsExpansion()
        }
        let source = try await memory(tree)
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(move("a"))
            await attempts.wait { $0 == 1 }
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(try await test.item(of: job, in: .paused).item.action == .moveByRename)
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.items(of: job).map(\.item.action) == [.moveByRename])
            #expect(attempts.value == 2)
        }
    }

    @Test func aJobThatIsNotExpandedCannotDoIt() async throws {
        try await withQueue(performer: performer()) { test in
            let planned = PlannedItem(
                kind: .directory, action: .moveByRename, source: try .at("a"), destination: try .at("in/a"))
            let job = try await test.queue.submit(spec(), items: [planned])
            #expect(try await test.end(of: job).state == .failed)
            let item = try #require(try await test.queue.items(of: job).first)
            #expect(item.item.lastError == .unsupported(operation: "rename"))
            #expect(item.item.action == .moveByRename)
        }
    }

    /// The item, the job and the directory to list are in the journal together or not at all.
    @Test func aRefusedWriteChangesNothing() async throws {
        let mayAnswer = Watched(false)
        let source = try await memory(tree)
        try await withQueue(sessions: FakeSessions([source]), performer: performer(mayAnswer)) { test in
            let job = try await test.queue.submit(move("a"))
            #expect(await test.queue.wait { !$0.isListing(job) })
            await test.queue.beforeEachWrite { throw diskFull }
            mayAnswer.update { $0 = true }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(try await test.queue.items(of: job).map(\.item.action) == [.moveByRename])
            #expect(try await test.queue.pendingDirectories(of: job).isEmpty)
            #expect(try await test.queue.jobs().first?.counters.expansionComplete == true)
            await #expect(throws: diskFull) { try await test.queue.cancel(job) }
        }
    }
}
