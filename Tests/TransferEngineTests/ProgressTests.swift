import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// What the queue reports of its jobs (transfers.md section 12).
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Progress: SchedulerFixtures {
    // MARK: Bytes and running items

    @Test func bytesOfARunningAndOfAFinishedItemCountOnce() async throws {
        let performer = FakePerformer(holds: true, script: { $0.control.didWrite(400) })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(3))
            await performer.started(3)
            try await test.untilSent { $0.bytesDone == 1200 && $0.runningItems.count == 3 }
            performer.release(performer.now.starts[0].id)
            try await test.untilSent { $0.itemsDone == 1 && $0.runningItems.count == 2 }
            let neverAbove = test.sent.allSatisfy { $0.bytesDone <= 1200 }
            #expect(neverAbove)
            #expect(test.sent.last?.bytesDone == 1200)
            #expect(test.sent.last?.bytesTotal == 3 << 20)
            #expect(test.sent.last?.itemsTotal == 3)
            #expect(test.sent.last?.totalsAreEstimates == false)
            performer.releaseAll()
            for start in performer.now.starts { performer.release(start.id) }
            try await test.end(of: job)
        }
    }

    /// The journal gets the results of a batch only when its run ends.
    @Test func theFinishedItemsOfABatchCountWhileItRuns() async throws {
        let performer = FakePerformer(holds: true, script: { $0.control.didWrite(1000) })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(3, size: 1000))
            await performer.started(1)
            try await test.untilSent { $0.bytesDone == 1000 }
            performer.release(performer.now.starts[0].id)
            await performer.started(2)
            try await test.untilSent { $0.bytesDone == 2000 && $0.runningItems.map(\.name.display) == ["f1"] }
            #expect(test.sent.last?.itemsDone == 0)
            #expect(test.sent.last?.runningItems.first?.size == 1000)
            #expect(test.sent.last?.runningItems.first?.state == .running)
            performer.releaseAll()
            for start in performer.now.starts { performer.release(start.id) }
            #expect(try await test.end(of: job).counters.bytesDone == 3000)
            #expect(test.sent.map(\.bytesDone) == test.sent.map(\.bytesDone).sorted())
        }
    }

    @Test func atMostFiveRunningItemsInTheOrderInWhichTheyStarted() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 8, performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(7))
            await performer.started(7)
            try await test.untilSent { $0.runningItems.count == 5 }
            #expect(test.sent.last?.runningItems.map(\.name.display) == ["f0", "f1", "f2", "f3", "f4"])
            let atMostFive = test.sent.allSatisfy { $0.runningItems.count <= 5 }
            #expect(atMostFive)
            try await test.queue.cancel(job)
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test func aVerifyingItemSaysSo() async throws {
        let performer = FakePerformer(holds: true, script: { $0.control.isVerifying = true })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.untilSent { $0.runningItems.first?.state == .verifying }
            performer.release(performer.now.starts[0].id)
            try await test.end(of: job)
        }
    }

    @Test(arguments: [JobItem.Action.delete, .trash], [false, true])
    func aRemovalEndsWithAllItsBytes(action: JobItem.Action, inOneCall: Bool) async throws {
        let sessions = FakeSessions()
        sessions.setStatus(of: far, canRemoveMany: inOneCall)
        let planned = try files(3, from: far, size: 500).map {
            PlannedItem(kind: .file, action: action, source: $0.source, size: $0.size)
        }
        try await withQueue(sessions: sessions, reportsEvents: true) { test in
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: planned)
            let ended = try await test.end(of: job)
            #expect(ended.counters.bytesDone == 1500)
            #expect(ended.counters.bytesTotal == 1500)
            #expect(try await test.queue.items(of: job).map(\.item.bytesDone) == [500, 500, 500])
            #expect(test.stateChanges(of: job).last?.counters.bytesDone == 1500)
        }
    }

    // MARK: Rate

    @Test func aThousandItemsInASecondAreAtMostTenProgressEventsInAnySecond() async throws {
        let surroundings = Watched<(TransferQueue, ManualClock)?>(nil)
        let performer = FakePerformer(script: { work in
            work.control.didWrite(10)
            if let (queue, time) = surroundings.value { await queue.pass(time, .milliseconds(1)) }
        })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            surroundings.update { $0 = (test.queue, test.time) }
            let job = try await test.queue.submit(spec(), items: files(1000))
            try await test.end(of: job)
            #expect(await test.queue.wait { $0.isEmpty })
            let times = test.events.value.filter { if case .jobProgress = $0.event { true } else { false } }.map(\.at)
            #expect(test.time.now.offset == .seconds(1))
            #expect(times.count >= 5)
            let isLimited = zip(times, times.dropFirst(10)).allSatisfy { $1 - $0 >= .seconds(1) }
            #expect(isLimited)
            guard case .jobStateChanged(let last)? = test.events.value.last?.event else {
                Issue.record("the last event is not a state change")
                return
            }
            #expect(last.state == .completed)
            #expect(last.counters.bytesDone == 10_000)
            #expect(last.counters.itemsDone == 1000)
            #expect(last.summary != nil)
            #expect(test.time.sleeperCount == 0)
        }
    }

    // MARK: Revision

    /// Other queues of this process count too, so the numbers have gaps.
    @Test func aListedJobIsBetweenTheChangesBeforeAndAfterIt() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let jobs = [
                try await test.queue.submit(spec(), items: files(1, "a")),
                try await test.queue.submit(spec(), items: files(1, "b")),
            ]
            await performer.started(2)
            let before = test.revisions
            let listed = try await test.queue.jobs()
            // Both items are held and no time passes.
            #expect(test.revisions == before)
            performer.releaseAll()
            for start in performer.now.starts { performer.release(start.id) }
            for job in jobs { try await test.end(of: job) }

            let all = test.revisions
            let after = all.dropFirst(before.count)
            #expect(before.count >= 2 && after.count >= 2)
            #expect(zip(all, all.dropFirst()).allSatisfy { $0 < $1 })
            #expect(listed.map(\.id) == jobs)
            for job in listed {
                #expect(before.allSatisfy { $0 <= job.revision })
                #expect(after.allSatisfy { $0 > job.revision })
            }
        }
    }

    @Test func theNextQueueOfTheProcessGoesOnWithHigherRevisions() async throws {
        try await withJournalDirectory { directory in
            let first = try await openQueue(in: directory, sessions: FakeSessions())
            try await first.end(of: first.queue.submit(spec(), items: files(1, "a")))
            let listed = try #require(try await first.queue.jobs().first)
            #expect(await first.queue.endInOrder())
            let last = try #require(first.revisions.last)
            #expect(last > 0 && listed.revision >= last)

            let second = try await openQueue(in: directory, sessions: FakeSessions())
            let again = try #require(try await second.queue.jobs().first)
            #expect(again.id == listed.id && again.revision >= listed.revision)
            try await second.end(of: second.queue.submit(spec(), items: files(1, "b")))
            #expect(!second.revisions.isEmpty)
            #expect(second.revisions.allSatisfy { $0 > again.revision })
        }
    }

    // MARK: Speed

    @Test func aSteadyCopyHasASpeedAndATimeLeft() async throws {
        let control = Watched<RunControl?>(nil)
        let performer = FakePerformer(holds: true, script: { work in control.update { $0 = work.control } })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1, size: 10_000_000))
            await performer.started(1)
            await test.time.waitForSleeper()
            for _ in 0..<60 {
                control.value?.didWrite(100_000)
                await test.pass()
                await test.time.waitForSleeper()
            }
            let progress = try #require(test.sent.last)
            #expect(progress.bytesDone == 6_000_000)
            let speed = try #require(progress.bytesPerSecond)
            #expect(speed > 900_000 && speed < 1_100_000)
            let left = try #require(progress.secondsLeft)
            #expect(left > 3.5 && left < 4.5)
            performer.release(performer.now.starts[0].id)
            try await test.end(of: job)
        }
    }

    @Test func aCopyWithinAFileSystemThatReportsItsBytesHasASpeed() async throws {
        let control = Watched<RunControl?>(nil)
        let performer = FakePerformer(holds: true, script: { work in control.update { $0 = work.control } })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            await test.time.waitForSleeper()
            for step in 1...10 {
                control.value?.didCopy(upTo: UInt64(step) * 50_000)
                await test.pass()
                await test.time.waitForSleeper()
            }
            #expect(test.sent.last?.bytesDone == 500_000)
            #expect((test.sent.last?.bytesPerSecond ?? 0) > 400_000)
            performer.release(performer.now.starts[0].id)
            try await test.end(of: job)
        }
    }

    @Test func aCloneCountsAtOnceAndHasNoSpeed() async throws {
        let performer = FakePerformer(
            holds: true, script: { if $0.item.name == "f0" { $0.control.bytesDone = $0.item.item.size } })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            await performer.started(2)
            try await test.untilSent { $0.bytesDone == 1 << 20 }
            performer.release(try #require(performer.now.starts.first { $0.name == "f0" }).id)
            try await test.untilSent { $0.itemsDone == 1 }
            #expect(test.sent.last?.bytesDone == 1 << 20)
            let hasNoSpeed = test.sent.allSatisfy { ($0.bytesPerSecond ?? 0) == 0 && $0.secondsLeft == nil }
            #expect(hasNoSpeed)
            performer.release(try #require(performer.now.starts.first { $0.name == "f1" }).id)
            try await test.end(of: job)
        }
    }

    /// An item of a batch that starts and ends between two samples.
    @Test func theBytesBetweenTwoSamplesCountForTheSpeed() async throws {
        let performer = FakePerformer(holds: true, script: { $0.control.didWrite(100_000) })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(3, size: 100_000))
            await performer.started(1)
            performer.release(performer.now.starts[0].id)
            await performer.started(2)
            performer.release(performer.now.starts[1].id)
            await performer.started(3)
            await test.time.waitForSleeper()
            await test.pass()
            await test.time.waitForSleeper()
            // 0.1 s have passed.
            #expect(test.sent.last?.bytesPerSecond == 3_000_000)
            performer.release(performer.now.starts[2].id)
            try await test.end(of: job)
        }
    }

    @Test func bytesSentAgainCountForTheSpeedButNotTwice() async throws {
        let performer = FakePerformer(
            holds: true,
            script: { work in
                // A second attempt starts again from zero.
                work.control.bytesDone = 0
                work.control.didWrite(500_000)
            })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            try await test.untilSent { $0.bytesDone == 500_000 }
            let id = performer.now.starts[0].id
            performer.fail(id, with: VFSError.connectionLost)
            await performer.wait { $0.starts.count == 1 && $0.inFlight == 0 }
            while performer.now.starts.count < 2 {
                try Task.checkCancellation()
                await test.pass()
                for _ in 0..<100 { await Task.yield() }
            }
            let before = test.time.now.offset
            try await test.untilSent { _ in test.events.value.last.map { $0.at > before } == true }
            let neverTwice = test.sent.allSatisfy { $0.bytesDone <= 500_000 }
            #expect(neverTwice)
            let last = try #require(test.events.value.last { if case .jobProgress = $0.event { true } else { false } })
            let elapsed = last.at / .seconds(1)
            #expect(elapsed < 5)
            #expect(abs((test.sent.last?.bytesPerSecond ?? 0) * elapsed - 1_000_000) < 1)
            performer.release(id)
            try await test.end(of: job)
        }
    }

    // MARK: State changes

    /// The terminal event of a job of one item whose action is `action`, from `from/a` and to `to/a`.
    @Test(arguments: [
        (JobItem.Action.copy, ["to"]), (.moveByRename, ["from", "to"]), (.delete, ["from"]), (.trash, ["from"]),
        (.rename, ["from", "to"]),
    ])
    func theChangedDirectoriesOfAnOperation(action: JobItem.Action, expected: [String]) async throws {
        var planned = try file("a")
        planned.action = action
        if action == .delete || action == .trash { planned.destination = nil }
        try await withQueue(reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: [planned])
            try await test.end(of: job)
            let directories = try expected.map { try Location.at($0) }
            #expect(test.stateChanges(of: job).last?.changedDirectories == directories)
        }
    }

    @Test func theDirectoryOfAFailedItemHasPerhapsChanged() async throws {
        let performer = FakePerformer(script: { _ in throw VFSError.readOnly })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.end(of: job)
            let directories = [try Location.at("to")]
            #expect(test.stateChanges(of: job).last?.changedDirectories == directories)
        }
    }

    @Test func whileAJobRunsItsDirectoriesAreSentOnceASecondAndNoneIsLost() async throws {
        let performer = FakePerformer(holds: true)
        let planned = try (0..<30).map { try file("f\($0)", as: "d\($0)/f") }
        try await withQueue(runningItems: 1, performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: planned)
            for count in 1...30 {
                await performer.started(count)
                await test.time.waitForSleeper()
                performer.release(performer.now.starts[count - 1].id)
                try await test.items(of: job) { $0.count { $0.item.state == .done } == count }
                await test.pass()
            }
            try await test.end(of: job)
            let sent = test.events.value.compactMap { reported -> (Duration, JobStateChange)? in
                guard case .jobStateChanged(let change) = reported.event, !change.changedDirectories.isEmpty else {
                    return nil
                }
                return (reported.at, change)
            }
            let whileRunning = sent.filter { $0.1.state == .running }
            #expect(whileRunning.count >= 2)
            let isSpacedOut = zip(whileRunning, whileRunning.dropFirst()).allSatisfy { $1.0 - $0.0 >= .seconds(1) }
            #expect(isSpacedOut)
            let all = sent.flatMap(\.1.changedDirectories)
            let expected = try (0..<30).map { try Location.at("to/d\($0)") }
            #expect(all.count == 30 && Set(all) == Set(expected))
            let isOrdered = sent.allSatisfy { $0.1.changedDirectories == sorted($0.1.changedDirectories) }
            #expect(isOrdered)
        }
    }

    private func sorted(_ directories: [Location]) -> [Location] {
        directories.sorted {
            $0.path.components.map(\.display).joined(separator: "/")
                < $1.path.components.map(\.display).joined(separator: "/")
        }
    }

    @Test func aDirectoryThatWasMadeIsSentBeforeItsItemHasEnded() async throws {
        let source = try await memory([TreeNode("a", .directory([small("x")]))])
        let gate = Gate()
        let destination = HookedFileSystem(
            wrapped: try await memory([TreeNode("in", .directory([]))], id: far),
            beforeWrite: { _ in await gate.pass() })
        let sessions = FakeSessions([source, destination])
        try await withQueue(sessions: sessions, itemPerformer: DataPath(), reportsEvents: true) { test in
            let job = try await test.queue.submit(copy("a"))
            await gate.reached()
            let made = [try Location.at("in", on: far)]
            while !test.stateChanges(of: job).contains(where: { $0.changedDirectories == made }) {
                try Task.checkCancellation()
                await test.pass()
                for _ in 0..<100 { await Task.yield() }
            }
            let isStillRunning = test.stateChanges(of: job).allSatisfy { !$0.state.isTerminal }
            #expect(isStillRunning)
            gate.open()
            try await test.end(of: job)
        }
    }

    @Test func theEndOfExpansionIsAnEvent() async throws {
        let tree = [TreeNode("a", .directory([small("x"), small("y")]))]
        let sessions = FakeSessions([try await memory(tree)])
        let performer = FakePerformer(holds: true)
        try await withQueue(sessions: sessions, performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(copy("a"))
            await test.events.wait { events in
                events.contains {
                    guard case .jobStateChanged(let change) = $0.event else { return false }
                    return change.counters.expansionComplete && change.state == .running
                }
            }
            performer.releaseAll()
            for start in performer.now.starts { performer.release(start.id) }
            try await test.end(of: job)
        }
    }

    @Test func aQuestionAndItsAnswerAreEvents() async throws {
        let performer = FakePerformer(holds: true, script: { try findNameTaken(.fileExists, $0) })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            let conflict = try await test.conflicts(1)[0]
            try await test.items(of: job) { $0.count { $0.item.state == .needsDecision } == 2 }
            #expect(test.stateChanges(of: job).last?.counters.pendingDecisions == 2)
            try await test.answer(conflict, .skip)
            #expect(test.stateChanges(of: job).last?.counters.pendingDecisions == 1)
            #expect(test.stateChanges(of: job).last?.state == .running)
            try await test.queue.cancel(job)
        }
    }

    /// The app tells by it which questions the answer has reached.
    @Test func anAnswerForAllIsInTheEvents() async throws {
        let performer = FakePerformer(holds: true, script: { try findNameTaken(.fileExists, $0) })
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            let conflicts = try await test.conflicts(2)
            #expect(conflicts.allSatisfy { $0.rememberedChoice == nil })
            #expect(test.stateChanges(of: job).allSatisfy { $0.rememberedChoices.isEmpty })
            try await test.answer(conflicts[0], .skip, applyToAll: true)
            #expect(test.stateChanges(of: job).last?.rememberedChoices == [.fileExists: .skip])
            try await test.end(of: job)
        }
    }

    @Test func aFullDiskPausesTheJobInAnEvent() async throws {
        let performer = FakePerformer(script: { _ in throw VFSError.insufficientSpace })
        try await withQueue(runningItems: 1, performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            await test.events.wait { events in
                events.contains {
                    guard case .jobStateChanged(let change) = $0.event else { return false }
                    return change.state == .paused && change.pauseReason == .destinationFull
                }
            }
            // The last progress is sent, and then the timer ends although the job has not.
            while await test.queue.sampler != nil {
                try Task.checkCancellation()
                await test.pass()
                for _ in 0..<100 { await Task.yield() }
            }
            #expect(test.sent.last?.itemsDone == 0)
            #expect(test.time.sleeperCount == 0)
            try await test.queue.cancel(job)
        }
    }

    // MARK: The timer

    @Test func withoutOnEventNothingSleeps() async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            #expect(await test.queue.sampler == nil)
            #expect(test.time.sleeperCount == 0)
            performer.release(performer.now.starts[0].id)
            try await test.end(of: job)
        }
    }

    /// `halts`: a write of the journal fails, else the job is cancelled.
    @Test(arguments: [false, true])
    func noTimerStaysAfterTheEnd(halts: Bool) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer, reportsEvents: true) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            await test.time.waitForSleeper()
            if halts {
                await test.queue.beforeEachWrite { throw DatabaseError(code: 13) }
                await #expect(throws: DatabaseError.self) { try await test.queue.pause(job) }
                let count = test.events.value.count
                #expect(await test.queue.wait { $0.runs.isEmpty && $0.sampler == nil })
                #expect(test.events.value.count == count)
            } else {
                try await test.queue.cancel(job)
                #expect(await test.queue.wait { $0.isEmpty })
            }
            while test.time.sleeperCount > 0, !Task.isCancelled { await Task.yield() }
            #expect(test.time.sleeperCount == 0)
        }
    }
}

extension TestQueue {
    var sent: [JobProgress] {
        events.value.compactMap { if case .jobProgress(let progress) = $0.event { progress } else { nil } }
    }

    /// Of every state change of every job, in the order in which they were sent.
    var revisions: [UInt64] {
        events.value.compactMap {
            if case .jobStateChanged(let change) = $0.event { change.revision } else { nil }
        }
    }

    func stateChanges(of job: JobID) -> [JobStateChange] {
        events.value.compactMap {
            if case .jobStateChanged(let change) = $0.event, change.jobID == job { change } else { nil }
        }
    }

    /// Lets time pass for the queue, between two of its turns.
    func pass(_ duration: Duration = .milliseconds(100)) async {
        await queue.pass(time, duration)
    }

    /// Lets time pass until the last progress satisfies `isEnough`.
    func untilSent(_ isEnough: (JobProgress) -> Bool) async throws {
        while sent.last.map(isEnough) != true {
            try Task.checkCancellation()
            await pass()
            for _ in 0..<100 { await Task.yield() }
        }
    }
}

extension TransferQueue {
    /// On the actor, so that the queue's time and that of an event are the same.
    func pass(_ time: ManualClock, _ duration: Duration) {
        time.advance(by: duration)
    }
}
