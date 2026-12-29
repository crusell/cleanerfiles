import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private enum Command: CaseIterable {
    case pause, resume, cancel
}

extension TransferQueue {
    fileprivate func run(_ command: Command, _ job: JobID) throws {
        switch command {
        case .pause: try pause(job)
        case .resume: try resume(job)
        case .cancel: try cancel(job)
        }
    }

    fileprivate var hasHeldRun: Bool { runs.contains(where: \.isHeld) }

    /// What must be true after every call: no slot is used twice, and the journal agrees with memory and with itself.
    fileprivate func check(runningItems: Int, slots: [FileSystemID: Int], _ comment: Comment) throws {
        let going = runs.filter { !$0.isHeld }
        let interactive = going.count { $0.priority == .interactive }
        #expect(going.count - interactive + max(0, interactive - 1) <= runningItems, comment)
        for (fileSystem, slots) in slots {
            #expect(going.count { $0.lane.transferFileSystems.contains(fileSystem) } <= slots, comment)
        }
        for job in try journal.jobs() {
            let items = try journal.items(of: job.job.id)
            let counters = job.job.counters
            #expect(counters.itemsTotal == items.count, comment)
            #expect(counters.itemsDone == items.count { $0.item.state == .done }, comment)
            #expect(counters.itemsFailed == items.count { $0.item.state == .failed }, comment)
            #expect(counters.bytesTotal == items.reduce(0) { $0 + $1.item.size }, comment)
            #expect(counters.bytesDone == items.reduce(0) { $0 + $1.item.bytesDone }, comment)
            #expect(!job.job.state.isTerminal || items.allSatisfy { $0.item.state.isTerminal }, comment)
            guard let record = active[job.job.id] else {
                #expect(job.job.state.isTerminal, comment)
                continue
            }
            #expect(record.job == job, comment)
            for item in items {
                #expect(record.items[item.item.id].map { $0 == item } ?? item.item.state.isTerminal, comment)
                if item.item.state == .running { #expect(runOfItem[item.item.id] != nil, comment) }
            }
        }
    }
}

@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_SchedulerControl: SchedulerFixtures {
    // MARK: One test per state

    @Test func aQueuedJob() async throws {
        for command in Command.allCases {
            try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
                let blocker = try await test.queue.submit(spec(), items: files(1, "blocker"))
                let job = try await test.queue.submit(spec(), items: files(2))
                await test.performer.started(1)
                try await test.queue.run(command, job)

                let (state, item): (JobState, JobItem.State) =
                    switch command {
                    case .pause: (.paused, .pending)
                    case .resume: (.queued, .pending)
                    case .cancel: (.cancelled, .cancelled)
                    }
                #expect(try await test.state(of: job) == state)
                #expect(try await test.queue.items(of: job).map(\.item.state) == [item, item])
                #expect(try await test.queue.jobs().last?.pauseReason == (command == .pause ? .user : nil))

                // The next slot is not for a job that is paused or cancelled.
                test.performer.releaseAll()
                try await test.end(of: blocker)
                if command == .pause {
                    #expect(test.performer.now.starts.count == 1)
                    try await test.queue.resume(job)
                }
                let end = try await test.end(of: job)
                #expect(end.state == (command == .cancel ? .cancelled : .completed))
                #expect(end.finishedAt != nil)
                #expect(await test.queue.isEmpty)
            }
        }
    }

    @Test func aRunningJob() async throws {
        for command in Command.allCases {
            try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
                let job = try await test.queue.submit(spec(), items: files(3))
                await test.performer.started(1)
                test.performer.release(try #require(test.performer.now.starts.first).id)
                await test.performer.started(2)
                let running = try #require(test.performer.now.starts.last)
                try await test.queue.run(command, job)

                switch command {
                case .pause:
                    #expect(try await test.state(of: job) == .paused)
                    // The item is not paused before its task has stopped.
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.done, .running, .pending])
                    await test.passPauseLimit()
                    try await test.items(of: job) { $0.map(\.item.state) == [.done, .paused, .pending] }
                    try await test.queue.resume(job)
                    #expect(try await test.state(of: job) == .running)
                    await test.performer.started(3)
                    #expect(test.performer.now.starts.map(\.name) == ["f0", "f1", "f1"])
                    test.performer.releaseAll()
                    #expect(try await test.end(of: job).counters.itemsDone == 3)
                case .resume:
                    #expect(try await test.state(of: job) == .running)
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.done, .running, .pending])
                    #expect(await test.queue.stopping.isEmpty)
                case .cancel:
                    #expect(try await test.state(of: job) == .cancelled)
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.done, .cancelled, .cancelled])
                    // No time has passed.
                    await test.performer.cancelled(running.id)
                    #expect(test.performer.now.cancelled[running.id] == .some(.cancel))
                    await test.performer.wait { $0.inFlight == 0 }
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.done, .cancelled, .cancelled])
                    #expect(test.performer.now.starts.count == 2)
                }
            }
        }
    }

    @Test func aPausedJob() async throws {
        for command in Command.allCases {
            try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
                let job = try await test.queue.submit(spec(), items: files(2))
                await test.performer.started(1)
                try await test.queue.pause(job)
                await test.passPauseLimit()
                try await test.items(of: job) { $0.map(\.item.state) == [.paused, .pending] }
                let writes = test.writes.value
                try await test.queue.run(command, job)

                switch command {
                case .pause:
                    #expect(try await test.state(of: job) == .paused)
                    #expect(test.writes.value == writes)
                case .resume:
                    #expect(try await test.state(of: job) == .running)
                    #expect(try await test.queue.jobs().first?.pauseReason == nil)
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.running, .pending])
                case .cancel:
                    #expect(try await test.state(of: job) == .cancelled)
                    // The job and its items in one write.
                    #expect(test.writes.value == writes + 1)
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.cancelled, .cancelled])
                    #expect(await test.queue.isEmpty)
                }
            }
        }
    }

    @Test func aJobThatWaitsForAConnection() async throws {
        for command in Command.allCases {
            try await withQueue(performer: FakePerformer(holds: true)) { test in
                let job = try await test.queue.submit(spec(), items: files(1, to: far))
                await test.performer.started(1)
                await test.setConnected(false, far)
                test.performer.fail(try #require(test.performer.now.starts.first).id, with: VFSError.connectionLost)
                try await test.item(of: job, in: .waitingForConnection)
                #expect(try await test.state(of: job) == .waitingForConnection)
                try await test.queue.run(command, job)

                #expect(
                    try await test.state(of: job)
                        == (command == .pause ? .paused : command == .resume ? .waitingForConnection : .cancelled))
                #expect(
                    try await test.queue.items(of: job).map(\.item.state)
                        == [command == .cancel ? .cancelled : .waitingForConnection])

                await test.setConnected(true, far)
                if command == .pause {
                    // The item is ready again, but the job is still paused.
                    #expect(try await test.queue.items(of: job).map(\.item.state) == [.pending])
                    #expect(try await test.state(of: job) == .paused)
                    try await test.queue.resume(job)
                }
                test.performer.releaseAll()
                if command != .cancel { await test.passBackOff() }
                #expect(try await test.end(of: job).state == (command == .cancel ? .cancelled : .completed))
                #expect(test.performer.now.starts.count == (command == .cancel ? 1 : 2))
                #expect(await test.queue.isEmpty)
            }
        }
    }

    @Test func aCompletedJob() async throws {
        try await nothingChanges(in: .completed) { try await $0.queue.submit(spec(), items: files(1, "good")) }
    }

    @Test func aJobThatCompletedWithErrors() async throws {
        try await nothingChanges(in: .completedWithErrors) {
            try await $0.queue.submit(spec(), items: files(1, "good") + files(1, "bad"))
        }
    }

    @Test func aFailedJob() async throws {
        try await nothingChanges(in: .failed) { try await $0.queue.submit(spec(), items: files(1, "bad")) }
    }

    @Test func aCancelledJob() async throws {
        try await nothingChanges(in: .cancelled) { test in
            await test.setConnected(false, far)
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            try await test.queue.cancel(job)
            return job
        }
    }

    /// The commands have no effect on a job that has ended.
    private func nothingChanges(in state: JobState, _ makeJob: (TestQueue) async throws -> JobID) async throws {
        let performer = FakePerformer { if $0.item.name.hasPrefix("bad") { throw VFSError.readOnly } }
        try await withQueue(performer: performer) { test in
            let job = try await makeJob(test)
            #expect(try await test.end(of: job).state == state)
            let before = try await (test.queue.jobs(), test.queue.items(of: job), test.writes.value)
            for command in Command.allCases {
                try await test.queue.run(command, job)
                #expect(try await test.queue.jobs() == before.0)
                #expect(try await test.queue.items(of: job) == before.1)
            }
            #expect(test.writes.value == before.2)
        }
    }

    // MARK: Pause and resume

    @Test(arguments: [FakePerformer.OnCancel.throwsCancellationError, .throwsVFSCancelled], [true, false])
    func aPausedRunIsCancelledAfterASecondAndNotBefore(
        onCancel: FakePerformer.OnCancel, isConnected: Bool
    ) async throws {
        let performer = FakePerformer(holds: true, onCancel: onCancel) { $0.control.bytesDone = 700 }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            await test.setConnected(isConnected, far)
            try await test.queue.pause(job)

            await test.time.waitForSleepers(1)
            test.time.advance(by: .milliseconds(999))
            // Still asleep.
            await test.time.waitForSleepers(1)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.running])
            #expect(performer.now.cancelled.isEmpty)

            test.time.advance(by: .milliseconds(1))
            await performer.cancelled(id)
            #expect(performer.now.cancelled[id] == .some(.pause))
            let item = try await test.item(of: job, in: .paused)
            #expect(item.item.lastError == nil)
            #expect(item.item.bytesDone == 700)
            #expect(test.sessions.usage(of: far).open == 0)
            #expect(try await test.state(of: job) == .paused)
        }
    }

    /// The performer waits for the speed limit, and stops there without being cancelled.
    @Test func aPauseStopsAnItemAtItsNextChunk() async throws {
        let performer = FakePerformer { work in
            while true {
                try await work.control.willWrite(100)
                work.control.bytesDone += 100
            }
        }
        try await withQueue(speedLimit: 100, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            for _ in 0..<3 {
                await test.time.waitForSleepers(1)
                test.time.advance(by: .seconds(1))
            }
            await test.time.waitForSleepers(1)
            try await test.queue.pause(job)
            // That of the performer and that of the limit for the pause.
            await test.time.waitForSleepers(2)
            test.time.advanceToNextSleeper()
            let item = try await test.item(of: job, in: .paused)
            #expect(item.item.bytesDone == 300)
        }
    }

    @Test func anItemIsNotStartedAgainBeforeItsOldRunHasEnded() async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            try await test.queue.resume(job)
            #expect(try await test.state(of: job) == .queued)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.running])
            #expect(performer.now.starts.count == 1)

            performer.fail(id, with: CancellationError())
            await performer.started(2)
            #expect(performer.now.most == 1)
            #expect(try await test.state(of: job) == .running)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    @Test func anItemThatFinishesDuringThePauseIsDone() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await test.performer.started(1)
            try await test.queue.pause(job)
            test.performer.releaseAll()
            try await test.item(of: job, in: .done)
            #expect(try await test.state(of: job) == .paused)

            try await test.queue.resume(job)
            #expect(try await test.state(of: job) == .completed)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aPauseInTheMiddleOfABatchKeepsWhatIsDone() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(4, size: 10))
            await test.performer.started(1)
            test.performer.release(try #require(test.performer.now.starts.last).id)
            await test.performer.started(2)
            try await test.queue.pause(job)
            await test.passPauseLimit()
            try await test.items(of: job) { $0.map(\.item.state) == [.done, .paused, .paused, .paused] }

            test.performer.releaseAll()
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.performer.now.starts.map(\.name) == ["f0", "f1", "f1", "f2", "f3"])
        }
    }

    /// `a` waits to be finished. What it has done so far is not lost.
    @Test func aDirectoryThatIsBeingFinishedIsFinishedAgainAfterAPause() async throws {
        let performer = FakePerformer(holds: true)
        let source = try await memory([TreeNode("a", .directory([]))])
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a"))
            await performer.started(1)
            performer.release(try #require(performer.now.starts.first).id)
            await performer.started(2)
            try await test.queue.pause(job)
            await test.passPauseLimit()
            await performer.wait { $0.inFlight == 0 }
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.awaitingChildren])

            performer.releaseAll()
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.phase) == [.start, .finish, .finish])
        }
    }

    /// The listing is interrupted in the middle of the directory. With `atOnce`, the old lister has not ended when the
    /// job is resumed.
    @Test(arguments: [true, false])
    func aPauseInTheMiddleOfAListingGivesEachEntryOneItem(atOnce: Bool) async throws {
        let listings = Watched(0)
        let ends = Watched(0)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory((0..<6).map { small("f\($0)") }))], listBatchSize: 1),
            beforeBatch: { _, number in
                guard number == 3 else { return }
                listings.update { $0 += 1 }
                if listings.value == 1 {
                    // Until the listing is cancelled.
                    await ends.wait { _ in false }
                    ends.update { $0 += 1 }
                }
            })
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            await listings.wait { $0 == 1 }
            try await test.queue.pause(job)
            if !atOnce {
                await ends.wait { $0 == 1 }
                await test.queue.listerHasEnded()
                #expect(listings.value == 1)
                #expect(try await test.queue.jobs().first?.counters.expansionComplete == false)
            }
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(listings.value == 2)
            let names = try await test.queue.items(of: job).map(\.name)
            #expect(names.sorted() == ["a"] + (0..<6).map { "f\($0)" })
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func pausedJobsLeaveTheirSlotsToOthers() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(1, "a"))
            let other = try await test.queue.submit(spec(), items: files(1, "b"))
            await test.performer.started(1)
            try await test.queue.pause(job)
            // The slot is free when the task has returned, not before.
            #expect(try await test.queue.names(.pending, of: other) == ["b0"])
            await test.passPauseLimit()
            await test.performer.started(2)
            #expect(test.performer.now.starts.last?.name == "b0")
        }
    }

    // MARK: Hold in place

    @Test func aHeldCopyGivesItsSlotAwayAndContinuesInTheSameCall() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true) { $0.control.bytesDone = 700 }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, "a"))
            let other = try await test.queue.submit(spec(), items: files(1, "b"))
            await performer.started(1)
            let held = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            performer.callBack(held)
            #expect(try await test.item(of: job, in: .paused).item.bytesDone == 700)
            await performer.started(2)
            #expect(try await test.queue.names(.running, of: other) == ["b0"])

            // It holds for as long as the pause lasts.
            test.time.advance(by: .seconds(10))
            #expect(await test.queue.hasHeldRun)
            #expect(performer.now.cancelled.isEmpty)

            // There is no slot for it.
            try await test.queue.resume(job)
            #expect(try await test.state(of: job) == .queued)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.pending])
            // Paused and resumed once more while it waits.
            try await test.queue.pause(job)
            #expect(try await test.state(of: job) == .paused)
            try await test.queue.resume(job)
            #expect(await test.queue.hasHeldRun)

            performer.release(try #require(performer.now.starts.last).id)
            try await test.item(of: job, in: .running)
            #expect(try await test.state(of: job) == .running)
            #expect(await !test.queue.hasHeldRun)

            // It can hold again.
            try await test.queue.pause(job)
            performer.callBack(held)
            try await test.item(of: job, in: .paused)
            try await test.queue.resume(job)
            try await test.item(of: job, in: .running)
            performer.release(held)
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.name) == ["a0", "b0"])
            #expect(performer.now.cancelled.isEmpty)
            try await test.end(of: other)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aHeldCopyEndsWhenItsJobIsCancelled() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true)
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            let held = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            performer.callBack(held)
            try await test.item(of: job, in: .paused)
            try await test.queue.cancel(job)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.cancelled])
            // The thread has ended with it.
            await performer.wait { $0.inFlight == 0 }
            #expect(performer.now.cancelled[held] == .some(.cancel))
            // Its slot was released once only.
            performer.releaseAll()
            let next = try await test.queue.submit(spec(), items: files(5, "g"))
            try await test.end(of: next)
            #expect(performer.now.most == 1)
            #expect(await test.queue.wait { $0.isEmpty })
        }
    }

    @Test func aResumeBeforeTheHoldIsReportedContinuesIt() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            try await test.queue.resume(job)
            performer.callBack(id)
            // The hold ends by itself, or the item could not be released.
            performer.release(id)
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count == 1)
            #expect(performer.now.cancelled.isEmpty)
            #expect(await test.queue.isEmpty)
        }
    }

    /// The second of the first pause is not counted for the next one.
    @Test func eachPauseHasASecondOfItsOwn() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            performer.callBack(id)
            try await test.item(of: job, in: .paused)
            try await test.queue.resume(job)
            try await test.item(of: job, in: .running)

            test.time.advance(by: .milliseconds(600))
            try await test.queue.pause(job)
            await test.time.waitForSleepers(1)
            test.time.advance(by: .milliseconds(600))
            // Gives the first one time to act, if it is still there.
            for _ in 0..<100 {
                await Task.yield()
                #expect(await test.queue.stopping == ["f0"])
            }
            #expect(performer.now.cancelled.isEmpty)
            test.time.advance(by: .milliseconds(400))
            try await test.item(of: job, in: .paused)
            #expect(performer.now.cancelled[id] == .some(.pause))
        }
    }

    @Test func theRestOfAHeldBatchIsPerformedOnce() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true)
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(5, size: 10))
            await performer.started(1)
            performer.release(try #require(performer.now.starts.last).id)
            await performer.started(2)
            let held = try #require(performer.now.starts.last).id
            try await test.queue.pause(job)
            performer.callBack(held)
            try await test.items(of: job) { $0.map(\.item.state) == [.done, .paused, .paused, .paused, .paused] }

            try await test.queue.resume(job)
            #expect(
                try await test.queue.items(of: job).map(\.item.state)
                    == [.done, .running, .pending, .pending, .pending])
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.name) == ["f0", "f1", "f2", "f3", "f4"])
            #expect(performer.now.most == 1)
            #expect(await test.queue.isEmpty)
        }
    }

    /// It would give its slot on the connection away and take it back without asking.
    @Test func aRunWithAConnectionDoesNotHoldInPlace() async throws {
        let isPaused = Watched(false)
        let performer = FakePerformer { work in
            await isPaused.wait { $0 }
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    work.control.holdWhilePaused()
                    continuation.resume()
                }
            }
            try await work.control.willWrite(1)
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            await performer.started(1)
            try await test.queue.pause(job)
            isPaused.update { $0 = true }
            try await test.item(of: job, in: .paused)
            #expect(await !test.queue.hasHeldRun)
            try await test.queue.cancel(job)
            await performer.wait { $0.inFlight == 0 }
        }
    }

    /// The performer begins to hold when its task has just been cancelled. It must not hold for ever, nor fail later.
    @Test func aHoldThatComesTooLateEnds() async throws {
        let isCancelled = Watched(false)
        let starts = Watched(0)
        let performer = FakePerformer { work in
            starts.update { $0 += 1 }
            guard starts.value == 1 else { return }
            await withTaskCancellationHandler {
                await Task { await isCancelled.wait { $0 } }.value
            } onCancel: {
                isCancelled.update { $0 = true }
            }
            await withCheckedContinuation { continuation in
                Thread.detachNewThread {
                    work.control.holdWhilePaused()
                    continuation.resume()
                }
            }
            throw VFSError.cancelled
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            try await test.queue.pause(job)
            await test.passPauseLimit()
            #expect(try await test.item(of: job, in: .paused).item.lastError == nil)
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(starts.value == 2)
        }
    }

    // MARK: Cancel

    @Test func aCancelInTheMiddleOfABatchKeepsWhatIsDone() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(4, size: 10))
            for count in 1...2 {
                await test.performer.started(count)
                test.performer.release(try #require(test.performer.now.starts.last).id)
            }
            await test.performer.started(3)
            let writes = test.writes.value
            try await test.queue.cancel(job)
            #expect(test.writes.value == writes + 1)
            let states: [JobItem.State] = [.done, .done, .cancelled, .cancelled]
            #expect(try await test.queue.items(of: job).map(\.item.state) == states)
            #expect(try await test.queue.jobs().first?.counters.itemsDone == 2)
            await test.performer.wait { $0.inFlight == 0 }
            #expect(try await test.queue.items(of: job).map(\.item.state) == states)
            #expect(test.performer.now.starts.count == 3)
        }
    }

    @Test func aCancelDuringAPauseCancelsTheTaskAtOnce() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await test.performer.started(1)
            let id = try #require(test.performer.now.starts.first).id
            try await test.queue.pause(job)
            try await test.queue.cancel(job)
            await test.performer.cancelled(id)
            #expect(test.performer.now.cancelled[id] == .some(.cancel))
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.cancelled])
        }
    }

    @Test func aCancelledJobIsNotListedAnyFurther() async throws {
        let never = Watched(false)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("x"), small("y")]))], listBatchSize: 1),
            beforeBatch: { _, number in
                guard number == 1 else { return }
                // Until the listing is cancelled.
                await never.wait { $0 }
            })
        try await withQueue(sessions: FakeSessions([source]), performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(copy("a"))
            try await test.items(of: job) { $0.contains { $0.name == "x" } }
            try await test.queue.cancel(job)
            await test.queue.listerHasEnded()
            await test.performer.wait { $0.inFlight == 0 }
            #expect(try await test.queue.items(of: job).allSatisfy { $0.item.state == .cancelled })
            #expect(try await test.queue.items(of: job).map(\.name) == ["a", "x"])
            #expect(try await test.state(of: job) == .cancelled)
        }
    }

    @Test func theDestinationOfACancelledItemIsFreeWhenItsTaskHasReturned() async throws {
        let performer = FakePerformer(holds: true, onCancel: .ignores)
        try await withQueue(performer: performer) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", as: "x")])
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            try await test.queue.cancel(first)
            await performer.cancelled(id)
            #expect(try await test.queue.names(.pending, of: second) == ["b"])
            #expect(performer.now.starts.count == 1)

            performer.release(id)
            await performer.started(2)
            #expect(performer.now.most == 1)
            // Its late success counts for nothing.
            #expect(try await test.queue.names(.cancelled, of: first) == ["a"])
            performer.releaseAll()
            #expect(try await test.end(of: second).state == .completed)
            #expect(await test.queue.isEmpty)
        }
    }

    /// A paused item keeps its destination without a task.
    @Test func theDestinationOfAnItemWithoutATaskIsFreeAtOnce() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let first = try await test.queue.submit(spec(), items: [file("a", as: "x")])
            let second = try await test.queue.submit(spec(), items: [file("b", as: "x")])
            await test.performer.started(1)
            try await test.queue.pause(first)
            await test.passPauseLimit()
            try await test.item(of: first, in: .paused)
            #expect(try await test.queue.names(.pending, of: second) == ["b"])

            try await test.queue.cancel(first)
            #expect(try await test.queue.names(.running, of: second) == ["b"])
        }
    }

    // MARK: Reorder

    /// Jobs `a` to `d` that wait for the only slot, and the names in the order in which they start.
    private func reordered(
        _ change: (TransferQueue, [JobID]) async throws -> Void
    ) async throws -> (names: [String], writes: Int) {
        var result: (names: [String], writes: Int) = ([], 0)
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            try await test.queue.submit(spec(), items: files(1, "blocker"))
            var jobs: [JobID] = []
            for name in ["a", "b", "c", "d"] {
                jobs.append(try await test.queue.submit(spec(), items: files(1, name)))
            }
            // Another class, in between.
            try await test.queue.submit(spec(.sync), items: files(1, "sync"))
            await test.performer.started(1)
            let writes = test.writes.value
            try await change(test.queue, jobs)
            result.writes = test.writes.value - writes
            #expect(try await test.queue.jobs().map(\.queuePosition) == [1, 2, 3, 4, 5, 6])
            #expect(test.performer.now.inFlight == 1 && test.performer.now.starts.count == 1)
            let order = try await test.queue.jobs().dropFirst().dropLast().map(\.id)

            test.performer.releaseAll()
            for job in jobs { try await test.end(of: job) }
            result.names = test.performer.now.starts.dropFirst().prefix(4).map { String($0.name.prefix(1)) }
            #expect(order == result.names.map { jobs[["a", "b", "c", "d"].firstIndex(of: $0)!] })
        }
        return result
    }

    @Test func aJobMovesBeforeAnother() async throws {
        let up = try await reordered { try await $0.reorder($1[3], before: $1[1]) }
        #expect(up == (["a", "d", "b", "c"], 1))
        let down = try await reordered { try await $0.reorder($1[0], before: $1[3]) }
        #expect(down == (["b", "c", "a", "d"], 1))
    }

    @Test func aJobMovesToTheEndOfItsClass() async throws {
        let result = try await reordered { try await $0.reorder($1[1], before: nil) }
        #expect(result == (["a", "c", "d", "b"], 1))
    }

    @Test func aMoveToWhereTheJobIsWritesNothing() async throws {
        let result = try await reordered { queue, jobs in
            try await queue.reorder(jobs[1], before: jobs[2])
            try await queue.reorder(jobs[3], before: nil)
            try await queue.reorder(jobs[1], before: jobs[1])
        }
        #expect(result == (["a", "b", "c", "d"], 0))
    }

    @Test func aMoveThatDoesNotApplyChangesNothing() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let ended = try await test.queue.submit(spec(), items: [])
            let running = try await test.queue.submit(spec(), items: files(1, "a"))
            let queued = try await test.queue.submit(spec(), items: files(1, "b"))
            let paused = try await test.queue.submit(spec(), items: files(1, "c"))
            let sync = try await test.queue.submit(spec(.sync), items: files(1, "d"))
            try await test.queue.pause(paused)
            let before = try await test.queue.jobs()
            for (job, other) in [
                (running, nil), (running, queued), (paused, queued), (ended, queued), (queued, sync), (queued, ended),
                (sync, queued),
            ] as [(JobID, JobID?)] {
                try await test.queue.reorder(job, before: other)
                #expect(try await test.queue.jobs() == before)
            }
            // Before a running or a paused one is allowed.
            try await test.queue.reorder(queued, before: running)
            #expect(try await test.queue.jobs().map(\.id) == [ended, queued, running, paused, sync])
            #expect(try await test.queue.names(.running, of: running) == ["a0"])
        }
    }

    // MARK: Pre-emption

    @Test(arguments: [FakePerformer.OnCancel.throwsCancellationError, .throwsVFSCancelled])
    func anInteractiveItemStopsTheRunThatStartedLast(onCancel: FakePerformer.OnCancel) async throws {
        let performer = FakePerformer(holds: true, onCancel: onCancel)
        try await withQueue(performer: performer) { test in
            test.sessions.setStatus(of: far, slots: 2)
            let user = try await test.queue.submit(spec(), items: files(2, to: far))
            await performer.started(2)
            let ids = try await test.queue.items(of: user).map(\.item.id)
            let interactive = try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far))
            #expect(await test.queue.stopping == ["f1"])
            #expect(try await test.queue.names(.pending, of: interactive) == ["i0"])
            // Other events do not stop another one.
            try await test.queue.submit(spec(), items: [])
            #expect(await test.queue.stopping == ["f1"])

            await test.passPauseLimit()
            await performer.started(3)
            #expect(performer.now.starts.last?.name == "i0")
            #expect(performer.now.cancelled.keys.sorted() == [ids[1]])
            #expect(try await test.queue.items(of: user).map(\.item.state) == [.running, .pending])
            #expect(try await test.state(of: user) == .running)

            performer.release(try #require(performer.now.starts.last).id)
            await performer.started(4)
            #expect(performer.now.starts.last?.name == "f1")
            performer.releaseAll()
            #expect(try await test.end(of: user).state == .completed)
            #expect(test.sessions.usage(of: far).most == 2)
        }
    }

    @Test func eachWaitingItemStopsOneRun() async throws {
        try await withQueue(runningItems: 8, performer: FakePerformer(holds: true)) { test in
            try await test.queue.submit(spec(), items: files(2, to: far))
            try await test.queue.submit(spec(.sync), items: files(2, "s", to: far))
            await test.performer.started(4)
            for count in 1...2 {
                try await test.queue.submit(spec(.interactive), items: files(1, "i\(count)", to: far))
                #expect(await test.queue.stopping == (count == 1 ? ["s1"] : ["s0", "s1"]))
            }
            await test.passPauseLimit(of: 2)
            await test.performer.started(6)
            #expect(test.performer.now.starts.suffix(2).map(\.name).sorted() == ["i10", "i20"])
        }
    }

    /// To stop one of two runs would not free the only slot that is left.
    @Test func noRunIsStoppedWhileTheConnectionIsOverItsLoweredLimit() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let user = try await test.queue.submit(spec(), items: files(2, to: far))
            await test.performer.started(2)
            await test.setConnected(true, far, slots: 1)
            let interactive = try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far))
            #expect(await test.queue.stopping.isEmpty)

            test.performer.release(try #require(test.performer.now.starts.first { $0.name == "f0" }).id)
            try await test.items(of: user) { $0.first?.item.state == .done }
            #expect(await test.queue.stopping == ["f1"])
            await test.passPauseLimit()
            await test.performer.started(3)
            #expect(try await test.queue.names(.running, of: interactive) == ["i0"])
        }
    }

    @Test func aRunThatCannotResumeIsLeftAlone() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, slots: 1, canResume: false)
            test.sessions.setStatus(of: further, slots: 1)
            var delete = try file("deleted", from: further)
            delete.action = .delete
            delete.destination = nil
            let user = try await test.queue.submit(spec(), items: [file("copied", to: far), delete])
            let waiting = [
                try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far)),
                try await test.queue.submit(spec(.interactive), items: files(1, "j", from: further)),
            ]
            #expect(await test.queue.stopping.isEmpty)
            #expect(try await test.queue.names(.running, of: user) == ["copied", "deleted"])
            for job in waiting {
                #expect(try await test.queue.items(of: job).map(\.item.state) == [.pending])
                #expect(try await test.state(of: job) == .queued)
            }
        }
    }

    @Test func anInteractiveRunIsNeverStopped() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            test.sessions.setStatus(of: far, slots: 1)
            try await test.queue.submit(spec(.interactive), items: files(1, "i", to: far))
            let second = try await test.queue.submit(spec(.interactive), items: files(1, "j", to: far))
            #expect(await test.queue.stopping.isEmpty)
            #expect(try await test.queue.names(.pending, of: second) == ["j0"])
        }
    }

    @Test func anItemBetweenTwoFullConnectionsStopsARunOnBothOrOnNone() async throws {
        for canResume in [false, true] {
            let performer = FakePerformer(holds: true)
            try await withQueue(performer: performer) { test in
                test.sessions.setStatus(of: far, slots: 1)
                test.sessions.setStatus(of: further, slots: 1, canResume: canResume)
                try await test.queue.submit(spec(), items: files(1, "a", to: far) + files(1, "b", to: further))
                await performer.started(2)
                let ids = performer.now.starts.sorted { $0.name < $1.name }.map(\.id)
                let both = try await test.queue.submit(
                    spec(.interactive), items: files(1, "both", from: far, to: further))
                #expect(await test.queue.stopping == (canResume ? ["a0", "b0"] : []))
                guard canResume else { return }

                // The slot that is free first is kept for it, so that `a0` does not take it again.
                performer.fail(ids[0], with: CancellationError())
                await performer.wait { $0.inFlight == 1 }
                try await test.queue.submit(spec(), items: [])
                #expect(performer.now.starts.count == 2)
                performer.fail(ids[1], with: CancellationError())
                await performer.started(3)
                #expect(try await test.queue.names(.running, of: both) == ["both0"])
            }
        }
    }

    // MARK: Lost connections

    @Test func aLostConnectionMakesItsItemsAndTheJobWait() async throws {
        let performer = FakePerformer(holds: true) { $0.control.bytesDone = 700 }
        try await withQueue(runningItems: 2, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3, to: far))
            let other = try await test.queue.submit(spec(), items: files(2, "here"))
            await performer.started(2)
            await test.setConnected(false, far)
            for start in performer.now.starts { performer.fail(start.id, with: VFSError.connectionLost) }
            let items = try await test.items(of: job) {
                $0.map(\.item.state) == [.waitingForConnection, .waitingForConnection, .pending]
            }
            #expect(items.map(\.attempts) == [1, 1, 0])
            #expect(items.map(\.item.lastError) == [.connectionLost, .connectionLost, nil])
            #expect(items.map(\.item.bytesDone) == [700, 700, 0])
            #expect(try await test.state(of: job) == .waitingForConnection)
            #expect(test.sessions.usage(of: far).open == 0)
            // Others have the slots.
            await performer.started(4)
            #expect(try await test.queue.names(.running, of: other) == ["here0", "here1"])

            // A change of something else does nothing for it.
            await test.setConnected(true, further)
            #expect(try await test.state(of: job) == .waitingForConnection)
            await test.setConnected(true, far)
            #expect(try await test.state(of: job) == .running)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.pending, .pending, .pending])
            performer.releaseAll()
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(await test.queue.isEmpty)
        }
    }

    @Test func aJobGoesOnWithWhatNeedsNoLostConnection() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: [file("away", to: far), file("here")])
            await test.performer.started(1)
            await test.setConnected(false, far)
            test.performer.fail(try #require(test.performer.now.starts.first).id, with: VFSError.timedOut)
            await test.performer.started(2)
            #expect(try await test.state(of: job) == .running)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.waitingForConnection, .running])
            test.performer.releaseAll()
            try await test.items(of: job) { $0.map(\.item.state) == [.waitingForConnection, .done] }
            #expect(try await test.state(of: job) == .waitingForConnection)
            await test.setConnected(true, far)
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    /// The pool reports the connection while the run still closes its session.
    @Test func aConnectionThatComesBackDuringTheEndOfARunIsNotMissed() async throws {
        let queue = Watched<TransferQueue?>(nil)
        let sessions = FakeSessions(onClose: { sessions, fileSystem in
            sessions.setStatus(of: fileSystem, isConnected: true)
        })
        let performer = FakePerformer { work in
            guard work.item.name == "f0", queue.value != nil else { return }
            queue.update { $0 = nil }
            sessions.setStatus(of: farOf(work), isConnected: false)
            throw VFSError.connectionLost
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            queue.update { $0 = test.queue }
            let job = try await test.queue.submit(spec(), items: files(2, to: far, size: 10))
            await performer.started(2)
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            // The rest of the batch did not try the lost session, and did not wait either.
            #expect(performer.now.starts.map(\.name) == ["f0", "f1", "f0"])
            #expect(sessions.usage(of: far).total == 3)
        }
    }

    @Test func aSessionThatCannotBeOpenedWithoutAConnectionMakesTheItemWait() async throws {
        try await withQueue { test in
            // The connection is lost after the item was started.
            let isLost = Watched(false)
            test.sessions.failOpening(of: far, with: VFSError.connectionLost)
            await test.queue.beforeEachWrite {
                if !isLost.value, test.writes.value == 1 {
                    isLost.update { $0 = true }
                    test.sessions.setStatus(of: far, isConnected: false)
                }
            }
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            try await test.item(of: job, in: .waitingForConnection)
            #expect(try await test.state(of: job) == .waitingForConnection)
            #expect(test.performer.now.starts.isEmpty)
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    @Test func aDirectoryThatCouldNotBeFinishedIsFinishedLater() async throws {
        let performer = FakePerformer(holds: true)
        let source = try await memory([TreeNode("a", .directory([]))])
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a"))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            performer.release(id)
            await performer.started(2)
            await test.setConnected(false, far)
            performer.fail(id, with: VFSError.connectionLost)
            await test.changes.wait { $0.last?.state == .waitingForConnection }
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.awaitingChildren])
            performer.releaseAll()
            await test.setConnected(true, far)
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.phase) == [.start, .finish, .finish])
        }
    }

    @Test func aListerWithoutAConnectionWaitsForItAndNotForTheClock() async throws {
        let calls = Watched(0)
        let away = try await memory([small("y")], id: far)
        let here = try await memory([small("x")])
        let isConnected = Watched(false)
        let sessions = FakeSessions([here, away]) { fileSystem in
            guard fileSystem != .local else { return }
            calls.update { $0 += 1 }
            if !isConnected.value { throw VFSError.connectionLost }
        }
        sessions.setStatus(of: far, isConnected: false)
        try await withQueue(sessions: sessions) { test in
            let sources = [SourceRef(location: try .at("x")), SourceRef(location: try .at("y", on: far))]
            let job = try await test.queue.submit(
                JobSpec(operation: .copy(sources: sources, destinationDirectory: .at("in"))))
            await test.changes.wait { $0.last?.state == .waitingForConnection }
            #expect(try await test.queue.names(.done, of: job) == ["x"])
            #expect(calls.value == 1)
            test.time.advance(by: .seconds(100))
            await test.setConnected(true, further)
            #expect(calls.value == 1)

            // A pause ends the wait as well, and a resume tries at once.
            try await test.queue.pause(job)
            isConnected.update { $0 = true }
            await test.setConnected(true, far)
            #expect(try await test.state(of: job) == .paused)
            #expect(calls.value == 1)
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.items(of: job).map(\.name) == ["x", "y"])
            #expect(await test.queue.isEmpty)
        }
    }

    /// The lister waits for room, so it is still there although it does nothing. `early`: the connection is lost before
    /// the lister begins to wait.
    @Test(arguments: [false, true])
    func aJobWithMoreItemsThanTheListerMayAddWaitsForItsConnection(early: Bool) async throws {
        let mayGoOn = Watched(!early)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory((0..<10_600).map { small("f\($0)") }))]),
            beforeBatch: { _, number in if number == 1 { await mayGoOn.wait { $0 } } })
        let performer = FakePerformer(holds: true)
        try await withQueue(runningItems: 1, sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(copy("a"))
            await performer.started(1)
            performer.release(try #require(performer.now.starts.first).id)
            await performer.started(2)
            if !early { await test.queue.listerWaitsForRoom() }
            await test.setConnected(false, far)
            performer.fail(try #require(performer.now.starts.last).id, with: VFSError.connectionLost)
            await performer.wait { $0.inFlight == 0 }
            mayGoOn.update { $0 = true }
            await test.changes.wait { $0.last?.state == .waitingForConnection }

            performer.releaseAll()
            await test.setConnected(true, far)
            await test.passBackOff()
            #expect(try await test.end(of: job).counters.itemsDone == 10_601)
        }
    }

    @Test func aQueuedJobStaysQueuedWithoutItsConnection() async throws {
        let away = try await memory([small("y")], id: far)
        let isConnected = Watched(false)
        let calls = Watched(0)
        let sessions = FakeSessions([away]) { _ in
            calls.update { $0 += 1 }
            if !isConnected.value { throw VFSError.connectionLost }
        }
        sessions.setStatus(of: far, isConnected: false)
        try await withQueue(sessions: sessions) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("y", on: far))], destinationDirectory: .at("in"))))
            await calls.wait { $0 == 1 }
            await test.queue.listerHasEnded()
            #expect(try await test.state(of: job) == .queued)
            isConnected.update { $0 = true }
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
        }
    }

    // MARK: Settings

    @Test func aNewNumberOfRunningItemsAppliesAtOnceAndStopsNothing() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            let job = try await test.queue.submit(spec(), items: files(5))
            var settings = EngineSettings()
            settings.runningItems = 3
            await test.queue.update(settings)
            #expect(try await test.queue.names(.running, of: job).count == 3)
            await test.performer.started(3)

            settings.runningItems = 1
            await test.queue.update(settings)
            #expect(try await test.queue.names(.running, of: job).count == 3)
            #expect(await test.queue.stopping.isEmpty)
            for (index, start) in test.performer.now.starts.prefix(2).enumerated() {
                test.performer.release(start.id)
                try await test.items(of: job) { $0.count { $0.item.state == .done } == index + 1 }
            }
            #expect(try await test.queue.names(.running, of: job).count == 1)
            #expect(test.performer.now.starts.count == 3)
        }
    }

    /// Set with the settings, and set later while the items run.
    @Test(arguments: [false, true])
    func remoteRunsShareTheSpeedLimitAndLocalOnesDoNot(later: Bool) async throws {
        let rate = 4 * 1024 * 1024
        let chunk = 256 * 1024
        let clock = Watched<EngineClock?>(nil)
        let grants = Recorder<Duration>()
        let mayBegin = Watched(!later)
        let performer = FakePerformer { work in
            if work.item.item.destination?.fileSystem == .local {
                for _ in 0..<1000 { try await work.control.willWrite(chunk) }
                return
            }
            await mayBegin.wait { $0 }
            while let now = clock.value?.now {
                try await work.control.willWrite(chunk)
                grants.append(now())
            }
        }
        try await withQueue(speedLimit: later ? nil : UInt64(rate), performer: performer) { test in
            clock.update { $0 = test.time.engineClock }
            let remote = try await test.queue.submit(spec(), items: files(3, to: far))
            await performer.started(3)
            if later {
                var settings = EngineSettings()
                settings.speedLimit = UInt64(rate)
                await test.queue.update(settings)
                mayBegin.update { $0 = true }
            }
            await test.time.waitForSleepers(3)
            // No time passes.
            let local = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: local).state == .completed)
            #expect(test.time.engineClock.now() == .zero)

            while test.time.engineClock.now() < .seconds(5) {
                await test.time.waitForSleepers(3)
                test.time.advanceToNextSleeper()
            }
            await test.time.waitForSleepers(3)
            let bytes = grants.values.count { $0 <= .seconds(5) } * chunk
            #expect(abs(bytes - 5 * rate) <= 5 * rate / 10)
            try await test.queue.cancel(remote)
            await performer.wait { $0.inFlight == 0 }
        }
    }

    // MARK: Errors

    @Test func anUnknownJobIsAnError() async throws {
        try await withQueue { test in
            let known = try await test.queue.submit(spec(), items: [])
            let unknown = UUID()
            for command in Command.allCases {
                await #expect(throws: JournalError.unknownJob(unknown)) { try await test.queue.run(command, unknown) }
            }
            await #expect(throws: JournalError.unknownJob(unknown)) {
                try await test.queue.reorder(unknown, before: nil)
            }
            await #expect(throws: JournalError.unknownJob(unknown)) {
                try await test.queue.reorder(known, before: unknown)
            }
        }
    }

    /// The random test relies on this.
    @Test func afterAHaltEveryCommandThrows() async throws {
        try await withQueue(performer: FakePerformer(holds: true)) { test in
            let ended = try await test.queue.submit(spec(), items: [])
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.queue.pause(ended)
            await test.queue.beforeEachWrite { throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.pause(job) }
            #expect(try await test.state(of: job) == .running)

            await test.queue.beforeEachWrite {}
            for command in Command.allCases {
                await #expect(throws: diskFull) { try await test.queue.run(command, ended) }
                await #expect(throws: diskFull) { try await test.queue.run(command, UUID()) }
            }
            await #expect(throws: diskFull) { try await test.queue.reorder(ended, before: nil) }
            await test.queue.update(EngineSettings())
            await test.queue.sessionsChanged()
            #expect(try await test.state(of: job) == .running)
        }
    }

    @Test func aRefusedMoveHaltsTheQueue() async throws {
        try await withQueue(runningItems: 1, performer: FakePerformer(holds: true)) { test in
            var jobs: [JobID] = []
            for name in ["a", "b", "c"] { jobs.append(try await test.queue.submit(spec(), items: files(1, name))) }
            await test.queue.beforeEachWrite { throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.reorder(jobs[2], before: jobs[1]) }
            #expect(try await test.queue.jobs().map(\.id) == jobs)
            await #expect(throws: diskFull) { try await test.queue.pause(jobs[2]) }
        }
    }

    // MARK: Everything together

    @Test(arguments: 0..<20)
    func anySequenceOfCommandsKeepsTheLimitsAndTheCounters(seed: UInt64) async throws {
        var random = SeededGenerator(seed: seed)
        let runningItems = Int.random(in: 1...4, using: &random)
        let slots = [far: Int.random(in: 1...3, using: &random), further: Int.random(in: 1...3, using: &random)]
        // More often local, because only those items hold in place.
        let places = [.local, .local, far, further]
        let connected = Watched<Set<FileSystemID>>(Set(places))
        let performer = FakePerformer(
            holds: true, holdsInPlace: true, onCancel: seed % 2 == 0 ? .throwsCancellationError : .throwsVFSCancelled,
            script: savePart,
            discard: { item in
                if let destination = item.item.destination, !connected.value.contains(destination.fileSystem) {
                    throw VFSError.connectionLost
                }
            })
        let tree = [TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y"), small("z")]))]))]
        let trees = [
            try await memory(tree, listBatchSize: 1), try await memory(tree, id: far, listBatchSize: 1),
            try await memory(tree, id: further, listBatchSize: 1),
        ]
        let sessions = FakeSessions(trees) {
            if !connected.value.contains($0) { throw VFSError.connectionLost }
        }
        for (fileSystem, slots) in slots { sessions.setStatus(of: fileSystem, slots: slots) }
        try await withQueue(runningItems: runningItems, sessions: sessions, performer: performer) { test in
            let ended = try await test.queue.submit(spec(), items: [])
            var jobs: [JobID] = []
            func inFlight() -> [JobItemID] {
                var open: [JobItemID: Int] = [:]
                for event in performer.now.events {
                    switch event {
                    case .started(let performance): open[performance.id, default: 0] += 1
                    case .ended(let performance): open[performance.id, default: 0] -= 1
                    }
                }
                // Never the same item twice at one time.
                #expect(open.values.allSatisfy { $0 <= 1 })
                return open.filter { $0.value == 1 }.keys.sorted()
            }
            func connect(_ isConnected: Bool, _ fileSystem: FileSystemID) async {
                connected.update {
                    if isConnected { $0.insert(fileSystem) } else { $0.remove(fileSystem) }
                }
                await test.setConnected(isConnected, fileSystem, slots: slots[fileSystem])
            }

            for step in 0..<80 {
                let job = jobs.randomElement(using: &random)
                switch Int.random(in: 0..<20, using: &random) {
                case 0..<3:
                    let priority = [JobPriorityClass.interactive, .user, .sync].randomElement(using: &random)!
                    let items = try (0..<Int.random(in: 1...5, using: &random)).map { index in
                        // Few names, so that destinations meet.
                        try file(
                            "\(step)-\(index)", from: places.randomElement(using: &random)!,
                            to: places.randomElement(using: &random)!, as: "d\(Int.random(in: 0..<20, using: &random))",
                            size: Bool.random(using: &random) ? 1 << 20 : 10)
                    }
                    jobs.append(try await test.queue.submit(spec(priority), items: items))
                case 3:
                    let source = SourceRef(location: try .at("a", on: places.randomElement(using: &random)!))
                    let directory = try Location.at("in\(step)", on: places.randomElement(using: &random)!)
                    jobs.append(
                        try await test.queue.submit(
                            JobSpec(operation: .copy(sources: [source], destinationDirectory: directory))))
                case 4..<7:
                    if let job { try await test.queue.pause(job) }
                    if Bool.random(using: &random) { for id in inFlight() { performer.callBack(id) } }
                case 7..<10: if let job { try await test.queue.resume(job) }
                case 10: if let job { try await test.queue.cancel(job) }
                case 11:
                    if let job { try await test.queue.reorder(job, before: jobs.randomElement(using: &random)) }
                case 12: await connect(Bool.random(using: &random), Bool.random(using: &random) ? far : further)
                case 13:
                    if let id = inFlight().randomElement(using: &random) {
                        performer.fail(id, with: VFSError.connectionLost)
                    }
                case 14, 15: for id in inFlight() { performer.callBack(id) }
                case 16: test.time.advance(by: .seconds(1))
                default: if let id = inFlight().randomElement(using: &random) { performer.release(id) }
                }
                try await test.queue.check(runningItems: runningItems, slots: slots, "seed \(seed), step \(step)")
                // Throws if the queue has halted.
                try await test.queue.pause(ended)
            }

            for fileSystem in [far, further] { await connect(true, fileSystem) }
            performer.releaseAll()
            for job in jobs { try await test.queue.resume(job) }
            // A lister that lost its connection for a moment tries again after a second.
            let ticking = Task {
                while !Task.isCancelled {
                    test.time.advance(by: .seconds(1))
                    await Task.yield()
                }
            }
            for job in jobs { #expect(try await test.end(of: job).state.isTerminal) }
            ticking.cancel()
            await performer.wait { $0.inFlight == 0 }
            try await test.queue.check(runningItems: runningItems, slots: slots, "seed \(seed), end")
            try await test.queue.pause(ended)
            for fileSystem in slots.keys {
                #expect(sessions.usage(of: fileSystem).most <= slots[fileSystem]!)
            }
            #expect(await test.queue.wait { $0.isEmpty })
            for job in jobs {
                #expect(
                    try await test.queue.items(of: job).allSatisfy {
                        $0.item.state != .cancelled || $0.tempName == nil
                    })
            }
        }
    }
}

private func farOf(_ work: ItemWork) -> FileSystemID {
    work.item.item.destination?.fileSystem ?? .local
}

extension TransferQueue {
    /// Returns when a lister has as many items as it may add.
    fileprivate func listerWaitsForRoom() async {
        while !active.values.contains(where: { $0.expansion?.isWaitingForRoom == true }) { await Task.yield() }
    }

    /// Returns when no lister is left that was stopped or has to wait.
    fileprivate func listerHasEnded() async {
        for record in active.values { await record.lister?.value }
    }
}
