import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let content = bytes(600_000, seed: 1)
private let chunk = UInt64(ItemCopy.chunkSize)

extension TransferQueue {
    fileprivate var earlierRunEndedCleanly: Bool? { journal.previousRun?.endedCleanly }

    /// As if the queue still had something to do for a job that has ended.
    fileprivate func keepInMemory(_ job: JobID) throws {
        active[job] = ActiveJob(try #require(try journal.job(job)), expansion: nil)
    }

    fileprivate func endForTest() async { #expect(await endInOrder()) }
}

/// transfers.md section 16: the queue ends with the engine, and the next one goes on.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_EndInOrder: SchedulerFixtures {
    private func end(_ test: TestQueue) -> Task<Bool, Never> { Task { await test.queue.endInOrder() } }

    /// Every command of the queue.
    private func commands(_ queue: TransferQueue, _ job: JobID) -> [@Sendable () async throws -> Void] {
        [
            { try await queue.submit(JobSpec(operation: .delete(targets: []))) }, { try await queue.pause(job) },
            { try await queue.resume(job) }, { try await queue.cancel(job) }, { try await queue.retryFailed(job) },
            { try await queue.removeJobs([job]) }, { try await queue.reorder(job, before: nil) },
            { try await queue.raiseConflictsAgain() }, { try await queue.restore() },
            { try await queue.removeCompleted(endedBefore: .distantFuture) }, { _ = try await queue.jobs() },
            { _ = try await queue.items(of: job, page: 0) },
            {
                try await queue.resolveConflict(
                    ConflictResolution(jobID: job, itemID: 1, decision: .skip, applyToAll: false))
            },
        ]
    }

    private func isOver(_ test: TestQueue, _ job: JobID, sourceLocation: SourceLocation = #_sourceLocation) async {
        for command in commands(test.queue, job) {
            await #expect(throws: QueueHasShutDown(), sourceLocation: sourceLocation) { try await command() }
        }
    }

    // MARK: Runs

    @Test(arguments: [false, true])
    func aRunningItemIsPausedAtOnceAndGoesOnOrStaysPaused(resumes: Bool) async throws {
        let mayWrite = Watched(false)
        let performer = FakePerformer(script: { work in
            await mayWrite.wait { $0 }
            try await work.control.willWrite(1)
        })
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let id = try await first.queue.submit(spec(), items: [file("f", to: far)])
            await performer.started(1)
            let ending = end(first)
            #expect(await first.queue.wait { $0.stopping == ["f"] })
            mayWrite.update { $0 = true }
            #expect(await ending.value)
            // The performer has reacted to the pause, and not to a cancel.
            #expect(performer.now.cancelled.isEmpty && first.time.now.offset == .zero)

            let second = try await openQueue(
                in: directory, sessions: FakeSessions(), resumesInterruptedTransfers: resumes)
            #expect(await second.queue.earlierRunEndedCleanly == true)
            if !resumes {
                let job = try #require(try await second.queue.jobs().first)
                #expect(job.state == .paused && job.pauseReason == .restoredPaused)
                #expect(second.performer.now.starts.isEmpty)
                try await second.queue.resume(id)
            }
            #expect(try await second.end(of: id).state == .completed)
            await second.queue.endForTest()
        }
    }

    @Test func aPerformerThatIgnoresThePauseIsCancelledAfterOneSecond() async throws {
        let performer = FakePerformer(holds: true)
        try await withJournalDirectory { directory in
            var job: JobID?
            try await withQueue(performer: performer, directory: directory) { test in
                job = try await test.queue.submit(spec(), items: [file("f", to: far)])
                await performer.started(1)
                let ending = end(test)
                // The second of the pause, and the limit for everything.
                await test.time.waitForSleepers(2)
                test.time.advance(by: .milliseconds(999))
                for _ in 0..<100 { await Task.yield() }
                #expect(performer.now.cancelled.isEmpty)
                test.time.advance(by: .milliseconds(1))
                #expect(await ending.value)
                #expect(performer.now.cancelled.values.map { $0 } == [.pause])
                #expect(test.time.now.offset == .seconds(1))
            }
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == true)
            #expect(try await next.end(of: #require(job)).state == .completed)
            await next.queue.endForTest()
        }
    }

    @Test func aPerformerThatIgnoresTheCancelTooMakesTheEndUnclean() async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores)
        try await withJournalDirectory { directory in
            var job: JobID?
            try await withQueue(performer: performer, directory: directory) { test in
                let id = try await test.queue.submit(spec(), items: [file("f", to: far)])
                job = id
                await performer.started(1)
                let ending = end(test)
                await test.time.waitForSleepers(2)
                test.time.advance(by: .seconds(1))
                await performer.cancelled(try await test.queue.items(of: id)[0].item.id)
                test.time.advance(by: .seconds(1))
                #expect(await !ending.value)
                await isOver(test, id)
                #expect(await !test.queue.endInOrder())

                // What comes late is not saved.
                let writes = test.writes.value
                performer.releaseAll()
                await test.queue.waitUntilStopped()
                #expect(test.writes.value == writes)
            }
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == false)
            #expect(try await next.end(of: #require(job)).state == .completed)
            await next.queue.endForTest()
        }
    }

    /// `copyfile` holds in its progress call, and never returns from a pause.
    @Test(arguments: [false, true])
    func aCopyThatHoldsInPlaceEnds(isHeldBefore: Bool) async throws {
        let near = try await memory([])
        try await near.make(["from": .directory, "from/f": .file(content), "to": .directory])
        let gate = Gate()
        var recorded = RecordingFileSystem(near)
        recorded.reports = [chunk, 2 * chunk]
        recorded.before = { if $0.operation == .copyWithinFileSystem { await Task { await gate.pass() }.value } }
        let sessions = FakeSessions([recorded])
        let copy = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at("from/f"))], destinationDirectory: try .at("to")))
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: sessions, itemPerformer: DataPath())
            let id = try await first.queue.submit(copy)
            await gate.reached()
            if isHeldBefore {
                try await first.queue.pause(id)
                gate.open()
                #expect(await first.queue.wait { $0.runs.contains { $0.isHeld } })
                #expect(await !first.queue.isWorking)
                #expect(await first.queue.endInOrder())
            } else {
                let ending = end(first)
                #expect(await first.queue.wait { !$0.stopping.isEmpty })
                gate.open()
                #expect(await ending.value)
            }
            #expect(first.time.now.offset == .zero)
            #expect(try await near.content("to/f") == nil)

            let second = try await openQueue(
                in: directory, sessions: sessions, itemPerformer: DataPath(), resumesInterruptedTransfers: false)
            #expect(try await second.queue.jobs().map(\.pauseReason) == [isHeldBefore ? .user : .restoredPaused])
            // Whatever is left there belongs to the item.
            let isEmpty = try await near.tree("to").isEmpty
            #expect(try await second.queue.items(of: id).map { $0.tempName == nil } == [isEmpty])
            try await second.queue.resume(id)
            #expect(try await second.end(of: id).state == .completed)
            #expect(try await near.tree("to") == ["f": .file(content)])
            await second.queue.endForTest()
        }
    }

    // MARK: What does not run

    @Test func aListerIsStoppedAndGoesOn() async throws {
        let near = try await memory([TreeNode("a", .directory([small("x"), small("y")]))])
        let lists = Watched(false)
        let isWaiting = Watched(false)
        var recorded = RecordingFileSystem(near)
        recorded.before = {
            guard $0.operation == .stat, !lists.value else { return }
            isWaiting.update { $0 = true }
            await lists.wait { $0 }
            try Task.checkCancellation()
        }
        let server = InMemoryFileSystem(id: far)
        try await server.make(["in": .directory])
        let sessions = FakeSessions([recorded, server])
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: sessions)
            let id = try await first.queue.submit(copy("a"))
            await isWaiting.wait { $0 }
            #expect(await first.queue.isWorking)
            #expect(await first.queue.endInOrder())

            lists.update { $0 = true }
            let second = try await openQueue(in: directory, sessions: sessions)
            #expect(await second.queue.earlierRunEndedCleanly == true)
            let end = try await second.end(of: id)
            #expect(end.state == .completed && end.counters.itemsDone == 3)
            await second.queue.endForTest()
        }
    }

    @Test func anItemInBackOffGoesOn() async throws {
        let performer = FakePerformer(script: { _ in throw VFSError.connectionLost })
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let id = try await first.queue.submit(spec(), items: [file("f", to: far)])
            #expect(await first.queue.wait { $0.runs.isEmpty })
            #expect(try await first.queue.items(of: id).map(\.item.state) == [.retryWait])
            #expect(await first.queue.isWorking)
            #expect(await first.queue.endInOrder())
            #expect(first.time.now.offset == .zero && performer.now.starts.count == 1)

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(try await second.end(of: id).state == .completed)
            await second.queue.endForTest()
        }
    }

    /// The one that is under way is finished, and the next one is not begun.
    @Test func anOwedCleanUpGoesOn() async throws {
        let gate = Gate()
        let performer = FakePerformer(holds: true, script: savePart, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let id = try await first.queue.submit(spec(), items: files(2, to: far))
            try await first.items(of: id) { $0.allSatisfy { $0.tempName != nil } }
            try await first.queue.cancel(id)
            #expect(await first.queue.wait { $0.runs.isEmpty })
            await gate.reached()
            #expect(await first.queue.isWorking)
            let ending = end(first)
            #expect(await first.queue.wait { $0.isEnding })
            gate.open()
            #expect(await ending.value)
            #expect(performer.now.discards.count == 1)

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await second.queue.wait { $0.isEmpty })
            let discarded = performer.now.discards + second.performer.now.discards
            #expect(discarded.flatMap(\.items).map(\.name).sorted() == ["f0", "f1"])
            #expect(try await second.queue.items(of: id).allSatisfy { !$0.owesCleanUp })
            await second.queue.endForTest()
        }
    }

    /// Its row is all that tells of the partial data.
    @Test func aJobThatIsBeingRemovedStaysIfItsCleanUpIsCutShort() async throws {
        let gate = Gate()
        let performer = FakePerformer(
            script: { work in
                try await savePart(work)
                throw VFSError.permissionDenied(.root)
            }, discard: { _ in await gate.pass() })
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let id = try await first.queue.submit(spec(), items: files(2, to: far))
            #expect(try await first.end(of: id).state == .failed)
            #expect(await first.queue.wait { $0.isEmpty })
            let removing = Task { try await first.queue.removeJobs([id]) }
            await gate.reached()
            let ending = end(first)
            #expect(await first.queue.wait { $0.isEnding })
            gate.open()
            #expect(await ending.value)
            await #expect(throws: QueueHasShutDown()) { try await removing.value }
            #expect(first.problems.isEmpty)

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(try await second.queue.items(of: id).filter(\.owesCleanUp).count == 1)
            try await second.queue.removeJobs([id])
            #expect(second.performer.now.discards.count == 1)
            #expect(try await second.queue.jobs().isEmpty)
            await second.queue.endForTest()
        }
    }

    // MARK: Commands and events

    @Test func afterTheEndNothingIsSentOrSaved() async throws {
        let performer = FakePerformer(script: { work in
            if work.item.name == "f" { throw VFSError.connectionLost }
        })
        try await withJournalDirectory { directory in
            let test = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let done = try await test.queue.submit(spec(), items: [file("g")])
            #expect(try await test.end(of: done).state == .completed)
            let id = try await test.queue.submit(spec(), items: [file("f", to: far)])
            #expect(await test.queue.wait { $0.runs.isEmpty })
            #expect(await test.queue.endInOrder())
            let counts = { [test.events.value.count, test.changes.value.count, test.writes.value] }
            let before = counts()

            await isOver(test, id)
            await test.queue.sessionsChanged()
            await test.queue.update(EngineSettings())
            // The same answer again.
            #expect(await test.queue.endInOrder(removingCompleted: true))
            test.time.advance(by: .seconds(60))
            for _ in 0..<1000 { await Task.yield() }
            await test.queue.waitUntilStopped()
            #expect(counts() == before)
            #expect(test.problems.isEmpty)
            #expect(test.time.sleeperCount == 0)

            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == true)
            #expect(try await next.queue.jobs().map(\.id) == [done, id])
            await next.queue.endForTest()
        }
    }

    @Test func afterAHaltNothingIsMarked() async throws {
        try await withJournalDirectory { directory in
            let test = try await openQueue(
                in: directory, sessions: FakeSessions(), performer: FakePerformer(holds: true))
            let id = try await test.queue.submit(spec(), items: [file("f", to: far)])
            let hasFailed = Once()
            await test.queue.beforeEachWrite { [diskFull] in if hasFailed.first() { throw diskFull } }
            await #expect(throws: diskFull) { try await test.queue.pause(id) }
            #expect(await !test.queue.endInOrder())
            await #expect(throws: diskFull) { try await test.queue.pause(id) }
            #expect(test.problems.count == 1)
            await test.queue.waitUntilStopped()
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == false)
            await next.queue.endForTest()
        }
    }

    /// The caller of `endInOrder` learns it from the result. Without a run it is the mark that is refused.
    @Test(arguments: [false, true])
    func aJournalThatRefusesDuringTheEndMakesItUnclean(hasRun: Bool) async throws {
        let sessions = FakeSessions()
        sessions.setStatus(of: far, isConnected: hasRun)
        try await withJournalDirectory { directory in
            let test = try await openQueue(
                in: directory, sessions: sessions, performer: FakePerformer(holds: true))
            let id = try await test.queue.submit(spec(), items: [file("f", to: far)])
            if hasRun { await test.performer.started(1) }
            let hasFailed = Once()
            await test.queue.beforeEachWrite { [diskFull] in if hasFailed.first() { throw diskFull } }
            let ending = end(test)
            #expect(await test.queue.wait { $0.isEnding })
            test.performer.releaseAll()
            #expect(await !ending.value)
            #expect(test.problems.isEmpty)
            for command in commands(test.queue, id).prefix(3) {
                await #expect(throws: diskFull) { try await command() }
            }
            await test.queue.waitUntilStopped()
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == false)
            await next.queue.endForTest()
        }
    }

    @Test func aJobThatIsSubmittedDuringTheEndIsRestored() async throws {
        let performer = FakePerformer(holds: true)
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let running = try await first.queue.submit(spec(), items: [file("f", to: far)])
            await performer.started(1)
            let ending = end(first)
            #expect(await first.queue.wait { $0.stopping == ["f"] })
            let late = try await first.queue.submit(spec(), items: [file("late", to: far)])
            #expect(try await first.state(of: late) == .queued)
            performer.release(try await first.queue.items(of: running)[0].item.id)
            #expect(await ending.value)
            #expect(performer.now.starts.map(\.name) == ["f"])

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(try await second.end(of: late).state == .completed)
            await second.queue.endForTest()
        }
    }

    /// The app can give up its request.
    @Test func aCancelledCallerDoesNotCutTheEndShort() async throws {
        let performer = FakePerformer(holds: true)
        try await withJournalDirectory { directory in
            let test = try await openQueue(in: directory, sessions: FakeSessions(), performer: performer)
            let id = try await test.queue.submit(spec(), items: [file("f", to: far)])
            await performer.started(1)
            let ending = end(test)
            #expect(await test.queue.wait { $0.stopping == ["f"] })
            ending.cancel()
            performer.release(try await test.queue.items(of: id)[0].item.id)
            #expect(await ending.value)
        }
    }

    // MARK: Whether it works

    @Test func isWorkingOnlyWhileSomethingGoesOnByItself() async throws {
        let sessions = FakeSessions()
        let gate = Gate()
        let performer = FakePerformer(
            holds: true,
            script: { work in
                if work.item.name == "asks" { try findNameTaken(.fileExists, work) }
                if work.item.name == "fails" { throw VFSError.connectionLost }
                try await savePart(work)
            }, discard: { _ in await gate.pass() })
        try await withQueue(sessions: sessions, performer: performer) { test in
            let queue = test.queue
            #expect(await !queue.isWorking)

            let asking = try await queue.submit(spec(), items: [file("asks", to: far)])
            #expect(await queue.wait { $0.runs.isEmpty })
            #expect(try await queue.items(of: asking).map(\.item.state) == [.needsDecision])
            #expect(await !queue.isWorking)

            let failing = try await queue.submit(spec(), items: [file("fails", to: far)])
            #expect(await queue.wait { $0.runs.isEmpty })
            #expect(await queue.isWorking)
            // The delay goes on, but nothing follows from its end.
            try await queue.pause(failing)
            #expect(await !queue.isWorking)

            sessions.setStatus(of: further, isConnected: false)
            let waiting = try await queue.submit(spec(), items: [file("waits", to: further)])
            #expect(await !queue.isWorking)

            let running = try await queue.submit(spec(), items: [file("runs", to: far)])
            #expect(await queue.isWorking)
            try await test.item(of: running, in: .running)
            try await test.items(of: running) { $0[0].tempName != nil }
            try await queue.cancel(running)
            #expect(await queue.wait { $0.runs.isEmpty })
            await gate.reached()
            #expect(await queue.isWorking)
            gate.open()
            #expect(await queue.wait { $0.active[running] == nil })
            #expect(await !queue.isWorking)
            #expect(try await queue.items(of: waiting).map(\.item.state) == [.pending])
        }
    }

    /// `removeJobs` right after a cancel relies on this. The run is still held then.
    @Test func aHeldCopyThatIsCancelledIsWork() async throws {
        let near = try await memory([])
        try await near.make(["from": .directory, "from/f": .file(content), "to": .directory])
        let gate = Gate()
        var recorded = RecordingFileSystem(near)
        recorded.reports = [chunk, 2 * chunk]
        recorded.before = { if $0.operation == .copyWithinFileSystem { await Task { await gate.pass() }.value } }
        let copy = JobSpec(
            operation: .copy(
                sources: [SourceRef(location: try .at("from/f"))], destinationDirectory: try .at("to")))
        let sessions = FakeSessions([recorded])
        try await withJournalDirectory { directory in
            let test = try await openQueue(in: directory, sessions: sessions, itemPerformer: DataPath())
            let id = try await test.queue.submit(copy)
            await gate.reached()
            try await test.queue.pause(id)
            gate.open()
            #expect(await test.queue.wait { $0.runs.contains { $0.isHeld } })
            #expect(await !test.queue.isWorking)
            #expect(try await test.queue.worksAfterCancelling(id))
            #expect(await test.queue.wait { $0.active[id] == nil })
            #expect(await !test.queue.isWorking)
            await test.queue.endForTest()
        }
    }

    // MARK: Completed jobs

    /// One job for each end, 10 s apart: two that are completed, then one with some failures, with only failures and
    /// one that is cancelled.
    private func makeEndedJobs(_ test: TestQueue) async throws -> [JobID] {
        var jobs: [JobID] = []
        for names in [["a"], ["b"], ["c", "bad"], ["bad"]] {
            jobs.append(try await test.queue.submit(spec(), items: names.map { try file($0, to: far) }))
            try await test.end(of: jobs[jobs.count - 1])
            test.time.advance(by: .seconds(10))
        }
        sessionsLost(test)
        jobs.append(try await test.queue.submit(spec(), items: [file("d", to: far)]))
        try await test.queue.cancel(jobs[4])
        #expect(await test.queue.wait { $0.isEmpty })
        #expect(
            try await test.queue.jobs().map(\.state)
                == [.completed, .completed, .completedWithErrors, .failed, .cancelled])
        return jobs
    }

    private func sessionsLost(_ test: TestQueue) { test.sessions.setStatus(of: far, isConnected: false) }

    private var failsBad: FakePerformer {
        FakePerformer(script: { if $0.item.name == "bad" { throw VFSError.permissionDenied(.root) } })
    }

    @Test func onlyCompletedJobsOfBeforeTheLimitAreRemoved() async throws {
        try await withQueue(performer: failsBad) { test in
            let jobs = try await makeEndedJobs(test)
            func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
            // The first one ended just then.
            try await test.queue.removeCompleted(endedBefore: date(0))
            #expect(try await test.queue.jobs().map(\.id) == jobs)
            try await test.queue.removeCompleted(endedBefore: date(10))
            #expect(try await test.queue.jobs().map(\.id) == Array(jobs.dropFirst()))
            try await test.queue.keepInMemory(jobs[1])
            try await test.queue.removeCompleted(endedBefore: .distantFuture)
            #expect(try await test.queue.jobs().map(\.id) == Array(jobs.dropFirst()))
        }
    }

    @Test(arguments: [false, true])
    func theEndRemovesCompletedJobsIfAsked(removes: Bool) async throws {
        try await withJournalDirectory { directory in
            let test = try await openQueue(in: directory, sessions: FakeSessions(), performer: failsBad)
            let jobs = try await makeEndedJobs(test)
            #expect(await test.queue.endInOrder(removingCompleted: removes))
            let next = try await openQueue(in: directory, sessions: FakeSessions())
            #expect(await next.queue.earlierRunEndedCleanly == true)
            #expect(try await next.queue.jobs().map(\.id) == Array(jobs.dropFirst(removes ? 2 : 0)))
            await next.queue.endForTest()
        }
    }

    // MARK: Pages

    @Test(arguments: [0, 200, 201, 450])
    func itemsComeInPages(count: Int) async throws {
        let sessions = FakeSessions()
        sessions.setStatus(of: far, isConnected: false)
        try await withQueue(sessions: sessions) { test in
            // Those of the others are not counted.
            try await test.queue.submit(spec(), items: files(3, "before", to: far))
            let id = try await test.queue.submit(spec(), items: files(count, to: far))
            try await test.queue.submit(spec(), items: files(3, "after", to: far))
            let all = try await test.queue.items(of: id).map(\.item)
            #expect(all.count == count)
            let pages = max(1, (count + 199) / 200)
            for page in 0..<pages {
                let expected = JobItemPage(
                    items: Array(all.dropFirst(page * 200).prefix(200)), hasMore: page < pages - 1)
                #expect(try await test.queue.items(of: id, page: page) == expected)
            }
            for page in [pages, -1, .max, .min, Int.max / 200] {
                #expect(try await test.queue.items(of: id, page: page) == JobItemPage(items: [], hasMore: false))
            }
            let unknown = JobID()
            await #expect(throws: JournalError.unknownJob(unknown)) {
                _ = try await test.queue.items(of: unknown, page: 0)
            }
        }
    }
}

extension TransferQueue {
    /// In one step, so that the run cannot end in between.
    fileprivate func worksAfterCancelling(_ id: JobID) throws -> Bool {
        try cancel(id)
        return isWorking
    }
}
