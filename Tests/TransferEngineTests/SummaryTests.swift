import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// What the performers and listers of a test throw as long as it says so.
private typealias Failures = Watched<[String: VFSError]>

extension Failures {
    fileprivate func check(_ name: String) throws {
        if let error = value[name] { throw error }
    }
}

/// transfers.md section 13.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Summary: SchedulerFixtures {
    private let denied = VFSError.permissionDenied(.root)

    private func summary(
        _ errors: [(VFSError, Int)] = [], warned: Int = 0, _ warnings: [String] = []
    ) -> JobSummary {
        JobSummary(
            warned: warned, frequentErrors: errors.map { JobSummary.ErrorCount(error: $0.0, count: $0.1) },
            warnings: warnings)
    }

    /// Fails as `failures` say, skips those whose name begins with `skipped` and warns of `warned`.
    private func performer(_ failures: Failures) -> FakePerformer {
        FakePerformer(
            script: { work in
                try failures.check(work.item.name)
                if work.item.name.hasPrefix("skipped") { throw ConflictOutcome.skip(warning: "left out") }
            },
            details: { work in
                var details = ItemDetails(work.item)
                if work.item.name.hasPrefix("warned") { details.warn("not dated") }
                return details
            })
    }

    // MARK: The summary

    @Test func failedSkippedAndWarnedItemsAreGrouped() async throws {
        let names = ["done", "warned", "skipped", "a", "b", "c"]
        let failures = Failures(["a": .readOnly, "b": denied, "c": denied])
        try await withJournalDirectory { directory in
            let expected = summary([(denied, 2), (.readOnly, 1)], warned: 2, ["left out", "not dated"])
            var job: JobID?
            try await withQueue(performer: performer(failures), directory: directory) { test in
                let id = try await test.queue.submit(spec(), items: names.map { try file($0) })
                job = id
                let end = try await test.end(of: id)
                #expect(end.state == .completedWithErrors)
                #expect(end.summary == expected)
                #expect(end.counters.itemsDone == 2 && end.counters.itemsSkipped == 1)
                #expect(end.counters.itemsFailed == 3)
            }
            let journal = try Journal(directory: directory, engineBuild: "2", systemBootedAt: .distantPast)
            #expect(try journal.jobs().map(\.job.id) == [job])
            #expect(try journal.jobs().map(\.job.summary) == [expected])
        }
    }

    @Test func aJobWithoutProblemsHasAnEmptySummary() async throws {
        try await withQueue { test in
            for items in [[], try files(2)] {
                let id = try await test.queue.submit(spec(), items: items)
                #expect(try await test.end(of: id).summary == summary())
            }
            // Only from its end on.
            #expect(test.changes.value.allSatisfy { ($0.summary != nil) == $0.state.isTerminal })
        }
    }

    @Test func aCancelledJobSaysWhatHadHappened() async throws {
        let performer = FakePerformer(
            holds: true,
            details: { work in
                var details = ItemDetails(work.item)
                details.warn("not dated")
                return details
            })
        try await withQueue(runningItems: 3, performer: performer) { test in
            let id = try await test.queue.submit(spec(), items: files(5))
            await performer.started(3)
            let ids = performer.now.starts.map(\.id)
            performer.release(ids[0])
            performer.fail(ids[1], with: denied)
            try await test.items(of: id) { $0[0].item.state == .done && $0[1].item.state == .failed }
            try await test.queue.cancel(id)
            let end = try await test.end(of: id)
            #expect(end.state == .cancelled)
            #expect(end.summary == summary([(denied, 1)], warned: 1, ["not dated"]))
            #expect(try await test.queue.jobs().map(\.summary) == [end.summary])
        }
    }

    @Test func aFullDiskThatWasSolvedIsNoError() async throws {
        let failures = Failures(["a": .insufficientSpace, "b": .readOnly])
        try await withQueue(runningItems: 1, performer: performer(failures)) { test in
            let id = try await test.queue.submit(spec(), items: [file("b"), file("a"), file("c")])
            await test.changes.wait { $0.contains { $0.state == .paused } }
            #expect(test.changes.value.allSatisfy { $0.summary == nil })
            failures.update { $0 = [:] }
            try await test.queue.resume(id)
            #expect(try await test.end(of: id).summary == summary([(.readOnly, 1)]))
        }
    }

    // MARK: Retry

    @Test(arguments: [false, true])
    func retryPerformsOnlyTheFailedItems(restarts: Bool) async throws {
        let names = ["done", "warned", "skipped", "a", "b"]
        let failures = Failures(["a": denied, "b": denied])
        let performer = performer(failures)
        try await withQueues(restarts: restarts, performer: performer) { test in
            let id = try await test.queue.submit(spec(), items: names.map { try file($0) })
            #expect(
                try await test.end(of: id).summary == summary([(denied, 2)], warned: 2, ["left out", "not dated"]))
            return id
        } second: { test, id in
            // Its place in the queue is before this one.
            try await test.queue.submit(spec(), items: [file("later")])
            failures.update { $0 = ["b": .readOnly] }
            let untouched = try await test.queue.items(of: id).prefix(3)
            for round in 1...2 {
                let starts = performer.now.starts.count { $0.item.item.jobID == id }
                let end = try await test.retry(id)
                #expect(end.state == .completedWithErrors)
                #expect(end.summary == summary([(.readOnly, 1)], warned: 2, ["left out", "not dated"]))
                #expect(end.counters.itemsTotal == 5 && end.counters.itemsDone == 3)
                #expect(end.counters.itemsSkipped == 1 && end.counters.itemsFailed == 1)
                #expect(end.counters.bytesDone == end.counters.bytesTotal || end.counters.bytesDone == 0)
                let again = performer.now.starts.filter { $0.item.item.jobID == id }.dropFirst(starts)
                #expect(again.map(\.name).sorted() == (round == 1 ? ["a", "b"] : ["b"]))
                #expect(again.allSatisfy { $0.item.attempts == 0 })
                #expect(try await Array(test.queue.items(of: id).prefix(3)) == Array(untouched))
            }
            failures.update { $0 = [:] }
            let end = try await test.retry(id)
            #expect(end.state == .completed)
            #expect(end.summary == summary(warned: 2, ["left out", "not dated"]))

            let queued = test.changes.value.filter { $0.id == id && $0.state == .queued }
            #expect(queued.count == 3)
            #expect(queued.allSatisfy { $0.summary == nil && $0.finishedAt == nil && $0.queuePosition == 1 })
            #expect(queued.allSatisfy { $0.counters.itemsFailed == 0 })
        }
    }

    @Test func aRetriedItemHasAllItsAttemptsAgain() async throws {
        let failures = Failures(["a": .serverBusy()])
        let performer = performer(failures)
        try await withQueue(performer: performer) { test in
            func useAttempts() async {
                for delay in [1, 2, 4, 8] {
                    await test.time.waitForSleeper()
                    test.time.advance(by: .seconds(delay))
                }
            }
            let id = try await test.queue.submit(spec(), items: [file("a")])
            await useAttempts()
            #expect(try await test.end(of: id).state == .failed)
            #expect(try await test.queue.items(of: id).map(\.attempts) == [5])
            let end = try await test.end(of: id) {
                try await test.queue.retryFailed(id)
                #expect(try await test.queue.items(of: id).map(\.attempts) == [0])
                await useAttempts()
            }
            #expect(end.state == .failed)
            #expect(performer.now.starts.map(\.item.attempts) == [0, 1, 2, 3, 4, 0, 1, 2, 3, 4])
        }
    }

    @Test func anyOtherJobStaysAsItIs() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            await #expect(throws: JournalError.self) { try await test.queue.retryFailed(JobID()) }
            let id = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            try await test.queue.retryFailed(id)
            #expect(try await test.state(of: id) == .running)
            performer.releaseAll()
            #expect(try await test.ended(id).job.state == .completed)
            let writes = test.writes.value
            try await test.queue.retryFailed(id)
            #expect(try await test.state(of: id) == .completed)
            #expect(test.writes.value == writes)

            await test.queue.beforeEachWrite { [diskFull] in throw diskFull }
            await #expect(throws: DatabaseError.self) { try await test.queue.submit(spec(), items: []) }
            await #expect(throws: DatabaseError.self) { try await test.queue.pause(test.queue.submit(spec())) }
        }
    }

    @Test func afterAHaltRetryThrows() async throws {
        let failures = Failures(["a": denied])
        try await withQueue(performer: performer(failures)) { test in
            let id = try await test.queue.submit(spec(), items: [file("a")])
            #expect(try await test.ended(id).job.state == .failed)
            await test.queue.beforeEachWrite { [diskFull] in throw diskFull }
            // The first one halts the queue.
            for _ in 1...2 {
                await #expect(throws: diskFull) { try await test.queue.retryFailed(id) }
                #expect(try await test.state(of: id) == .failed)
            }
        }
    }

    @Test(arguments: [false, true])
    func aCancelRightAfterRetryEndsTheJob(restarts: Bool) async throws {
        let failures = Failures(["a": denied])
        try await withQueues(restarts: restarts, performer: performer(failures)) { test in
            let id = try await test.queue.submit(spec(), items: [file("a"), file("warned")])
            try await test.end(of: id)
            return id
        } second: { test, id in
            let end = try await test.end(of: id) { try await test.queue.retryAndCancel(id) }
            #expect(end.state == .cancelled)
            #expect(end.summary == summary(warned: 1, ["not dated"]))
            #expect(end.counters.itemsFailed == 0)
            #expect(try await test.queue.items(of: id).map(\.item.state) == [.cancelled, .done])
        }
    }

    // MARK: The lister

    /// The file system that `failures` name cannot be reached for listings.
    private func sessions(_ failures: Failures, _ fileSystems: any FileSystem...) -> FakeSessions {
        FakeSessions(fileSystems, beforeBrowse: { try failures.check($0 == .local ? "near" : "far") })
    }

    @Test(arguments: [false, true])
    func anErrorBeforeTheFirstItemIsInTheSummary(restarts: Bool) async throws {
        let error = VFSError.protocolViolation(detail: "")
        let failures = Failures(["near": error])
        let source = try await memory([TreeNode("a", .directory([small("x")])), small("b")])
        try await withQueues(restarts: restarts, sessions: sessions(failures, source)) { test in
            let id = try await test.queue.submit(copy("a", "b"))
            let end = try await test.end(of: id)
            #expect(end.state == .failed && end.counters.expansionComplete)
            #expect(end.counters.itemsTotal == 0 && end.counters.itemsFailed == 0)
            #expect(end.summary == summary([(error, 1)]))
            return id
        } second: { test, id in
            // Still the same, and not twice.
            #expect(
                try await test.retry(id).summary == summary([(error, 1)]))
            failures.update { $0 = [:] }
            let end = try await test.retry(id)
            #expect(end.state == .completed)
            #expect(end.summary == summary())
            #expect(end.counters.itemsDone == 3 && end.counters.itemsTotal == 3)
            let queued = test.changes.value.filter { $0.state == .queued }
            #expect(queued.count == 2 && queued.allSatisfy { !$0.counters.expansionComplete })
            #expect(try await test.queue.items(of: id).map(\.name).sorted() == ["a", "b", "x"])
        }
    }

    @Test(arguments: [false, true])
    func anErrorAfterSomeSourcesLeavesNoneOutAndDoublesNone(restarts: Bool) async throws {
        let error = VFSError.protocolViolation(detail: "")
        let failures = Failures(["far": error])
        let (near, server) = (try await memory([small("a")]), try await memory([small("b"), small("c")], id: far))
        try await withQueues(restarts: restarts, sessions: sessions(failures, near, server)) { test in
            let sources = [try Location.at("a"), try .at("b", on: far), try .at("c", on: far)]
            let id = try await test.queue.submit(
                JobSpec(
                    operation: .copy(sources: sources.map { SourceRef(location: $0) }, destinationDirectory: .at("in")))
            )
            let end = try await test.end(of: id)
            #expect(end.state == .completedWithErrors)
            #expect(end.counters.itemsDone == 1 && end.counters.itemsTotal == 1 && end.counters.itemsFailed == 0)
            #expect(end.summary == summary([(error, 1)]))
            return id
        } second: { test, id in
            failures.update { $0 = [:] }
            let end = try await test.retry(id)
            #expect(end.state == .completed && end.summary == summary())
            #expect(try await test.queue.items(of: id).map(\.name) == ["a", "b", "c"])
        }
    }

    /// Sources are missing, so the job must not end as completed, although no item says so.
    @Test func aPausedJobOfAnEarlierQueueStillLacksItsSources() async throws {
        let failures = Failures(["far": .protocolViolation(detail: "")])
        let (near, server) = (try await memory([small("a")]), try await memory([small("b")], id: far))
        let performer = FakePerformer(holds: true)
        try await withJournalDirectory { directory in
            var job: JobID?
            try await withQueue(
                sessions: sessions(failures, near, server), performer: performer, directory: directory
            ) { test in
                let sources = [try Location.at("a"), try .at("b", on: far)].map { SourceRef(location: $0) }
                let id = try await test.queue.submit(
                    JobSpec(operation: .copy(sources: sources, destinationDirectory: .at("in"))))
                job = id
                await performer.started(1)
                #expect(
                    await test.queue.wait {
                        $0.active[id]?.job.expansionFailure != nil && $0.active[id]?.lister == nil
                    })
                try await test.queue.pause(id)
                await test.passPauseLimit()
                try await test.item(of: id, in: .paused)
            }
            performer.releaseAll()
            try await withQueue(
                sessions: sessions(failures, near, server), performer: performer, directory: directory,
                restores: true
            ) { test in
                let id = try #require(job)
                try await test.queue.resume(id)
                let end = try await test.end(of: id)
                #expect(end.state == .completedWithErrors)
                #expect(end.summary?.frequentErrors.map(\.error) == [.protocolViolation(detail: "")])
            }
        }
    }

    @Test(arguments: [false, true])
    func aFolderWhoseListingFailedIsListedAgain(restarts: Bool) async throws {
        let isBroken = Watched(true)
        let tree = [TreeNode("a", .directory([TreeNode("b", .directory([small("x"), small("y")])), small("z")]))]
        let source = HookedFileSystem(
            wrapped: try await memory(tree, listBatchSize: 1),
            beforeBatch: { directory, number in
                if directory.components.last?.display == "b", number == 1, isBroken.value { throw VFSError.readOnly }
            })
        try await withQueues(restarts: restarts, sessions: FakeSessions([source])) { test in
            let id = try await test.queue.submit(copy("a"))
            let end = try await test.end(of: id)
            #expect(end.state == .completedWithErrors && end.counters.expansionComplete)
            #expect(end.summary?.frequentErrors.map(\.error) == [.readOnly])
            #expect(try await test.queue.names(.failed, of: id).contains("b"))
            #expect(end.counters.itemsTotal == 4)
            return id
        } second: { test, id in
            isBroken.update { $0 = false }
            let end = try await test.retry(id)
            #expect(end.state == .completed && end.summary == summary())
            #expect(try await test.queue.items(of: id).map(\.name).sorted() == ["a", "b", "x", "y", "z"])
            #expect(try await test.queue.directoriesToList(of: id).isEmpty)
            #expect(test.changes.value.last { $0.state == .queued }?.counters.expansionComplete == false)
        }
    }

    /// Nothing is known of such a source, not even that it is a folder.
    @Test(arguments: [false, true], [false, true])
    func aSourceThatCouldNotBeLookedAtIsLookedAtAgain(restarts: Bool, deletes: Bool) async throws {
        let near = try await memory([
            TreeNode("a", .directory([small("x")])), small("b"), TreeNode("c", .directory([small("y")])),
        ])
        let server = try await memory([TreeNode("in", .directory([]))], id: far)
        let content = try await near.tree()
        let isDenied = Watched(true)
        var recorded = RecordingFileSystem(near)
        recorded.before = { [denied] call in
            if call.operation == .stat, call.paths[0].components.map(\.display) == ["a"], isDenied.value {
                throw denied
            }
        }
        try await withQueues(
            restarts: restarts, sessions: FakeSessions([recorded, server]), itemPerformer: DataPath()
        ) { test in
            let sources = [try Location.at("a"), try .at("b"), try .at("c")]
            let operation: JobSpec.Operation =
                deletes
                ? .delete(targets: sources)
                : .copy(
                    sources: sources.map { SourceRef(location: $0) }, destinationDirectory: try .at("in", on: far))
            let id = try await test.queue.submit(JobSpec(operation: operation))
            let end = try await test.end(of: id)
            #expect(end.state == .completedWithErrors && end.summary == summary([(denied, 1)]))
            #expect(end.counters.itemsTotal == 4 && end.counters.itemsDone == 3)
            // Still the same, and not twice.
            let again = try await test.retry(id)
            #expect(again.counters.itemsTotal == 4 && again.counters.itemsFailed == 1)
            #expect(again.summary == summary([(denied, 1)]))
            return id
        } second: { test, id in
            isDenied.update { $0 = false }
            let end = try await test.retry(id)
            #expect(end.state == .completed && end.summary == summary())
            #expect(end.counters.itemsTotal == 5 && end.counters.itemsDone == 5 && end.counters.itemsFailed == 0)
            #expect(try await test.queue.items(of: id).map(\.name).sorted() == ["a", "b", "c", "x", "y"])
        }
        let left = try await near.tree()
        #expect(left == (deletes ? [:] : content))
        let copied = try await server.tree("in")
        #expect(copied == (deletes ? [:] : content))
    }

    @Test(arguments: [false, true])
    func aFolderThatCouldNotBeLookedAtIsStillNotCopiedIntoItself(restarts: Bool) async throws {
        let files = try await memory([TreeNode("a", .directory([small("x"), TreeNode("in", .directory([]))]))])
        let before = try await files.tree()
        let isDenied = Watched(true)
        var recorded = RecordingFileSystem(files)
        recorded.before = { [denied] call in
            if call.operation == .stat, call.paths[0].components.map(\.display) == ["a"], isDenied.value {
                throw denied
            }
        }
        try await withQueues(restarts: restarts, sessions: FakeSessions([recorded]), itemPerformer: DataPath()) {
            test in
            let id = try await test.queue.submit(
                JobSpec(operation: .copy(sources: [SourceRef(location: .at("a"))], destinationDirectory: .at("a/in"))))
            #expect(try await test.end(of: id).summary == summary([(denied, 1)]))
            return id
        } second: { test, id in
            isDenied.update { $0 = false }
            let end = try await test.retry(id)
            #expect(end.summary == summary([(.nameInvalid("a"), 1)]))
        }
        #expect(try await files.tree() == before)
    }

    /// Only the lister sees this. Performed without it, the folder would be copied into its copy for ever.
    @Test(arguments: [false, true])
    func aFolderThatWouldGoIntoItselfStaysRefused(restarts: Bool) async throws {
        let files = try await memory([TreeNode("a", .directory([small("x"), TreeNode("in", .directory([]))]))])
        let before = try await files.tree()
        try await withQueues(
            restarts: restarts, sessions: FakeSessions([files]), itemPerformer: DataPath()
        ) { test in
            let id = try await test.queue.submit(
                JobSpec(operation: .copy(sources: [SourceRef(location: .at("a"))], destinationDirectory: .at("a/in"))))
            #expect(try await test.end(of: id).summary == summary([(.nameInvalid("a"), 1)]))
            return id
        } second: { test, id in
            try await test.queue.retryFailed(id)
            #expect(await test.queue.wait { $0.isEmpty })
            let job = try await test.queue.jobs()[0]
            #expect(job.state == .failed && job.summary == summary([(.nameInvalid("a"), 1)]))
        }
        #expect(try await files.tree() == before)
    }

    // MARK: Folders that failed because of a child

    @Test(arguments: [false, true], [false, true])
    func aFolderThatKeptAChildIsRemovedAfterRetry(restarts: Bool, moves: Bool) async throws {
        let tree = [TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y")])), small("z")]))]
        let near = try await memory(tree)
        let server = try await memory([TreeNode("to", .directory([]))], id: far)
        let content = try await near.tree()
        let isDenied = Watched(true)
        var recorded = RecordingFileSystem(near)
        recorded.before = { call in
            guard call.operation == .remove, call.paths[0].components.last?.display == "y", isDenied.value else {
                return
            }
            throw VFSError.permissionDenied(call.paths[0])
        }
        let sessions = FakeSessions([recorded, server])
        try await withQueues(restarts: restarts, sessions: sessions, itemPerformer: DataPath()) { test in
            let sources = [try Location.at("a")]
            let operation: JobSpec.Operation =
                moves
                ? .move(sources: sources.map { SourceRef(location: $0) }, destinationDirectory: try .at("to", on: far))
                : .delete(targets: sources)
            let id = try await test.queue.submit(JobSpec(operation: operation))
            let end = try await test.end(of: id)
            #expect(end.state == .completedWithErrors)
            #expect(try await test.queue.names(.failed, of: id).sorted() == ["a", "b", "y"])
            return id
        } second: { test, id in
            isDenied.update { $0 = false }
            let end = try await test.retry(id)
            #expect(end.state == .completed && end.summary == summary())
            #expect(end.counters.itemsDone == 5 && end.counters.itemsTotal == 5)
            #expect(test.conflicts.value.isEmpty)
        }
        #expect(try await near.tree() == [:])
        #expect(try await server.tree("to") == (moves ? content : [:]))
    }

    @Test(arguments: [false, true])
    func aMovedFolderWithASkippedChildKeepsItsSource(restarts: Bool) async throws {
        let near = try await memory([TreeNode("a", .directory([small("x"), small("y")]))])
        let server = try await memory([TreeNode("to", .directory([TreeNode("a", .directory([]))]))], id: far)
        let newer = Data("newer".utf8)
        try await server.put(newer, at: "to/a/x")
        let past = Timestamp(seconds: 1_000_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        try await near.setAttributes(path("a/x"), AttributeChanges(modified: past))
        let moved = try await near.tree()["a/y"]
        let skipped = try await near.tree()["a/x"]
        let isDenied = Watched(true)
        var recorded = RecordingFileSystem(near)
        recorded.before = { call in
            guard call.operation == .openRead, call.paths[0].components.last?.display == "y", isDenied.value else {
                return
            }
            throw VFSError.permissionDenied(call.paths[0])
        }
        try await withQueues(
            restarts: restarts, sessions: FakeSessions([recorded, server]), itemPerformer: DataPath()
        ) { test in
            let id = try await test.queue.submit(
                JobSpec(
                    operation: .move(
                        sources: [SourceRef(location: .at("a"))], destinationDirectory: .at("to", on: far)),
                    conflictPolicy: .overwriteIfNewer))
            try await test.end(of: id)
            #expect(try await test.queue.names(.failed, of: id) == ["a", "y"])
            #expect(try await test.queue.names(.skipped, of: id) == ["x"])
            return id
        } second: { test, id in
            isDenied.update { $0 = false }
            let end = try await test.retry(id)
            #expect(end.state == .completed)
            #expect(end.summary == summary(warned: 1, ["sourceNotRemoved"]))
        }
        #expect(try await near.tree() == ["a": .directory, "a/x": skipped])
        #expect(try await server.tree("to") == ["a": .directory, "a/x": .file(newer), "a/y": moved])
    }
}
