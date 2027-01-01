import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import TransferEngine

private let mebibyte = 1024 * 1024

/// How often each item has started, by name.
private final class Attempts: Sendable {
    private let counts = Watched<[String: Int]>([:])

    /// The number of this attempt, from 1.
    func next(_ work: ItemWork) -> Int { next(work.item.name) }

    func next(_ name: String) -> Int {
        // One item is never performed twice at one time.
        counts.update { $0[name, default: 0] += 1 }
        return counts.value[name] ?? 0
    }
}

extension TestQueue {
    /// Lets `delay` pass, and checks that nothing starts 1 ms before.
    fileprivate func passExactly(_ delay: Duration, sourceLocation: SourceLocation = #_sourceLocation) async {
        await time.waitForSleeper()
        let starts = performer.now.starts.count
        time.advance(by: delay - .milliseconds(1))
        // Still the same sleeper, or a new one for the last millisecond.
        await time.waitForSleeper()
        #expect(performer.now.starts.count == starts, sourceLocation: sourceLocation)
        time.advance(by: .milliseconds(1))
        await performer.started(starts + 1)
        #expect(performer.now.starts.count == starts + 1, sourceLocation: sourceLocation)
    }

    /// Nothing is left in memory, and nothing sleeps.
    fileprivate func isAtRest(sourceLocation: SourceLocation = #_sourceLocation) async {
        #expect(await queue.wait { $0.isEmpty }, sourceLocation: sourceLocation)
        #expect(time.sleeperCount == 0, sourceLocation: sourceLocation)
    }

    /// Returns when the job is paused.
    @discardableResult
    fileprivate func paused(
        _ job: JobID, times: Int = 1, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Job {
        await changes.wait { $0.count { $0.id == job && $0.state == .paused } >= times }
        return try #require(
            changes.value.last { $0.id == job && $0.state == .paused }, sourceLocation: sourceLocation)
    }
}

/// transfers.md section 8.
@Suite(.tags(.unit), .timeLimit(.minutes(5)))
struct Unit_Transfer_Retry: SchedulerFixtures {
    // MARK: Attempts and delays

    @Test(arguments: [0.75, 1, 1.25])
    func aRetryableErrorIsRetriedWithTheStatedDelays(factor: Double) async throws {
        let performer = FakePerformer { _ in throw VFSError.timedOut }
        let retry = RetryPolicy(stallLimit: nil, jitter: { factor })
        try await withQueue(performer: performer, retry: retry) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            for (count, delay) in [1.0, 2, 4, 8].enumerated() {
                let item = try await test.items(of: job) {
                    $0[0].item.state == .retryWait && $0[0].attempts == count + 1
                }[0]
                #expect(item.item.lastError == .timedOut)
                #expect(try await test.state(of: job) == .running)
                await test.passExactly(.seconds(delay * factor))
            }
            #expect(try await test.end(of: job).state == .failed)
            let item = try await test.queue.items(of: job)[0]
            #expect(item.item.state == .failed && item.item.lastError == .timedOut && item.attempts == 5)
            #expect(performer.now.starts.count == 5)
            await test.isAtRest()
        }
    }

    /// The attempts are the same as without it.
    @Test func aBusyServerIsNotAskedBeforeTheTimeThatItStated() async throws {
        let performer = FakePerformer { _ in throw VFSError.serverBusy(retryAfter: 60) }
        try await withQueue(performer: performer, retry: RetryPolicy(stallLimit: nil, jitter: { 0.75 })) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            for own in [1.0, 2, 4, 8] { await test.passExactly(.seconds(60 + own * 0.75)) }
            #expect(try await test.end(of: job).state == .failed)
            #expect(try await test.queue.items(of: job)[0].item.lastError == .serverBusy(retryAfter: 60))
            #expect(performer.now.starts.count == 5)
            await test.isAtRest()
        }
    }

    /// No time passes on the clock of the queue here.
    @Test(arguments: [false, true])
    func anItemThatWaitsLongForABusyServerStopsAtOnce(isCancelled: Bool) async throws {
        let performer = FakePerformer { _ in throw VFSError.serverBusy(retryAfter: 300) }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.item(of: job, in: .retryWait)
            await test.time.waitForSleeper()
            if !isCancelled {
                try await test.queue.pause(job)
                #expect(try await test.state(of: job) == .paused)
            }
            try await test.queue.cancel(job)
            #expect(try await test.end(of: job).state == .cancelled)
            await test.isAtRest()
            #expect(performer.now.starts.count == 1)
            #expect(test.time.engineClock.now() == .zero)
        }
    }

    /// The last five would wait for ever if they waited for a connection that is there.
    @Test(arguments: [
        VFSError.connectionLost, .serverBusy(), .authenticationFailed(reason: ""), .hostKeyRejected,
        .certificateRejected(reason: ""), .hostNotFound("host"), .connectionRefused,
    ])
    func everyInterruptionWhileConnectedIsBounded(error: VFSError) async throws {
        let performer = FakePerformer { _ in throw error }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            for count in 1...4 {
                try await test.items(of: job) { $0[0].attempts == count && $0[0].item.state == .retryWait }
                await test.time.waitForSleeper()
                test.time.advanceToNextSleeper()
            }
            #expect(try await test.end(of: job).state == .failed)
            #expect(try await test.queue.items(of: job)[0].item.lastError == error)
            #expect(performer.now.starts.count == 5)
            #expect(test.time.engineClock.now() == .seconds(15))
            await test.isAtRest()
        }
    }

    @Test(arguments: [
        VFSError.readOnly, .notFound(.root), .permissionDenied(.root), .protocolViolation(detail: ""), .cancelled,
        .other(domain: "", code: 0, message: ""),
    ])
    func anyOtherErrorIsNotRetried(error: VFSError) async throws {
        let performer = FakePerformer { _ in throw error }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            #expect(try await test.end(of: job).state == .failed)
            let item = try await test.queue.items(of: job)[0]
            #expect(item.item.lastError == error && item.attempts == 0)
            #expect(performer.now.starts.count == 1)
            await test.isAtRest()
        }
    }

    @Test func anItemThatSucceedsLaterKeepsNoError() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { if attempts.next($0) < 3 { throw VFSError.serverBusy() } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            for delay in 1...2 { await test.passExactly(.seconds(delay)) }
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.items(of: job)[0].item.lastError == nil)
            await test.isAtRest()
        }
    }

    /// One timer serves items with different deadlines.
    @Test func eachItemHasItsOwnDelay() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { work in
            if attempts.next(work) <= (work.item.name == "f0" ? 1 : 2) { throw VFSError.timedOut }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            try await test.items(of: job) { $0.allSatisfy { $0.item.state == .retryWait } }
            #expect(test.time.sleeperCount <= 1)
            await test.passBackOff()
            try await test.items(of: job) { $0.map(\.item.state) == [.done, .retryWait] }
            await test.passExactly(.seconds(2))
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count { $0.name == "f1" } == 3)
            await test.isAtRest()
        }
    }

    // MARK: The reset after 8 MiB

    /// What one attempt writes before it fails, and from where.
    struct Write: Sendable {
        var from: Int?
        var count: Int

        static func restart(_ count: Int) -> Write { Write(from: 0, count: count) }
        static func resume(_ count: Int) -> Write { Write(from: nil, count: count) }
    }

    @Test(
        arguments: [
            // From zero to the same point each time.
            (Array(repeating: .restart(16 * mebibyte), count: 5), [1, 2, 3, 4, 5]),
            // Less in between does not make the old bytes new.
            (
                [.restart(16 * mebibyte), .restart(mebibyte)] + Array(repeating: .restart(16 * mebibyte), count: 3),
                [1, 2, 3, 4, 5]
            ),
            ([.restart(16 * mebibyte), .restart(24 * mebibyte), .restart(24 * mebibyte)], [1, 1, 2]),
            ([.resume(mebibyte), .resume(10), .resume(8 * mebibyte), .resume(8 * mebibyte - 1)], [1, 2, 1, 2]),
            // As long as it makes progress.
            (Array(repeating: .resume(8 * mebibyte), count: 9), Array(repeating: 1, count: 9)),
        ] as [([Write], [Int])])
    func newProgressStartsTheCountAnew(writes: [Write], counted: [Int]) async throws {
        let attempts = Attempts()
        let performer = FakePerformer { work in
            let number = attempts.next(work)
            guard number <= writes.count else { return }
            let write = writes[number - 1]
            if let start = write.from { work.control.bytesDone = UInt64(start) }
            work.control.didWrite(write.count)
            throw VFSError.connectionLost
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far, size: 1 << 30))
            for (index, count) in counted.enumerated() {
                let state: JobItem.State = count == 5 ? .failed : .retryWait
                await performer.started(index + 1)
                let item = try await test.items(of: job) { $0[0].item.state == state }[0]
                #expect(item.attempts == count, "attempt \(index + 1)")
                if state == .failed { break }
                await test.time.waitForSleeper()
                test.time.advanceToNextSleeper()
            }
            #expect(try await test.end(of: job).state == (counted.last == 5 ? .failed : .completed))
            await test.isAtRest()
        }
    }

    // MARK: Lost connections

    /// `pause` is how long the connection is away.
    @Test(arguments: [Duration.milliseconds(400), .seconds(100)])
    func aLostConnectionUsesOneAttemptAndTheRestOfItsDelay(pause: Duration) async throws {
        let performer = FakePerformer(holds: true)
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            await performer.started(1)
            await test.setConnected(false, far)
            performer.fail(try #require(performer.now.starts.first).id, with: VFSError.connectionLost)
            let item = try await test.item(of: job, in: .waitingForConnection)
            #expect(item.attempts == 1 && item.item.lastError == .connectionLost)
            await test.time.waitForSleeper()
            test.time.advance(by: pause)
            #expect(try await test.queue.items(of: job)[0].item.state == .waitingForConnection)
            #expect(try await test.state(of: job) == .waitingForConnection)

            performer.releaseAll()
            if pause < .seconds(1) {
                await test.setConnected(true, far)
                let back = try await test.queue.items(of: job)[0]
                #expect(back.item.state == .pending && back.item.lastError == .connectionLost)
                #expect(try await test.state(of: job) == .running)
                await test.passExactly(.seconds(1) - pause)
            } else {
                #expect(await test.queue.wait { $0.retryTimer == nil })
                await test.setConnected(true, far)
            }
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count == 2)
            await test.isAtRest()
        }
    }

    @Test(arguments: [VFSError.connectionRefused, .authenticationFailed(reason: ""), .hostKeyRejected])
    func waitingForAConnectionUsesNoAttempt(error: VFSError) async throws {
        let attempts = Attempts()
        let sessions = FakeSessions()
        let performer = FakePerformer { [far] work in
            guard attempts.next(work) <= 7 else { return }
            sessions.setStatus(of: far, isConnected: false)
            throw error
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            for count in 1...7 {
                await performer.started(count)
                let item = try await test.item(of: job, in: .waitingForConnection)
                #expect(item.attempts == 0 && item.item.lastError == error)
                await test.setConnected(true, far)
            }
            // No time has passed.
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.time.engineClock.now() == .zero)
            await test.isAtRest()
        }
    }

    /// The connection was made before the job was loaded, so nobody says it again.
    @Test func aPausedJobOfAnEarlierQueueDoesNotWaitForAConnectionThatIsThere() async throws {
        let sessions = FakeSessions()
        let isLost = Watched(true)
        let performer = FakePerformer { [far] _ in
            guard isLost.value else { return }
            sessions.setStatus(of: far, isConnected: false)
            throw VFSError.connectionRefused
        }
        try await withQueues(restarts: true, endsAtRest: false, sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            try await test.item(of: job, in: .waitingForConnection)
            #expect(await test.queue.wait { $0.runs.isEmpty })
            try await test.queue.pause(job)
            #expect(try await test.queue.items(of: job)[0].item.state == .waitingForConnection)
            isLost.update { $0 = false }
            sessions.setStatus(of: far, isConnected: true)
            return job
        } second: { test, job in
            let end = try await test.end(of: job) { try await test.queue.resume(job) }
            #expect(end.state == .completed)
        }
    }

    /// Also a retryable one: nothing was tried.
    @Test func aSessionThatCannotBeOpenedWithoutAConnectionUsesNoAttempt() async throws {
        let holder = Watched<FakeSessions?>(nil)
        let sessions = FakeSessions(beforeOpen: { [far] fileSystem in
            guard fileSystem == far, let sessions = holder.value else { return }
            holder.update { $0 = nil }
            sessions.setStatus(of: fileSystem, isConnected: false)
        })
        holder.update { $0 = sessions }
        sessions.failOpening(of: far, with: VFSError.connectionLost)
        try await withQueue(sessions: sessions) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            let item = try await test.item(of: job, in: .waitingForConnection)
            #expect(item.attempts == 0 && item.item.lastError == .connectionLost)
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
    }

    /// The connection is there again before the run has ended.
    @Test func theErrorIsKeptAlsoWhenTheConnectionCameBackMeanwhile() async throws {
        let attempts = Attempts()
        let holder = Watched<FakeSessions?>(nil)
        let sessions = FakeSessions(onClose: { sessions, fileSystem in
            sessions.setStatus(of: fileSystem, isConnected: true)
        })
        holder.update { $0 = sessions }
        let performer = FakePerformer { [far] work in
            guard attempts.next(work) == 1 else { return }
            holder.value?.setStatus(of: far, isConnected: false)
            throw VFSError.connectionLost
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            let item = try await test.items(of: job) { $0[0].attempts == 1 }[0]
            #expect(item.item.state == .pending && item.item.lastError == .connectionLost)
            #expect(try await test.state(of: job) == .running)
            await test.passExactly(.seconds(1))
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
    }

    // MARK: Commands while an item waits

    @Test func aPausedJobStartsNothingWhenADelayIsOver() async throws {
        for early in [true, false] {
            let attempts = Attempts()
            let performer = FakePerformer { if attempts.next($0) == 1 { throw VFSError.timedOut } }
            try await withQueue(performer: performer) { test in
                let job = try await test.queue.submit(spec(), items: files(1))
                try await test.item(of: job, in: .retryWait)
                try await test.queue.pause(job)
                #expect(try await test.queue.items(of: job)[0].item.state == .retryWait)
                if early {
                    try await test.queue.resume(job)
                    await test.passExactly(.seconds(1))
                } else {
                    await test.passBackOff()
                    try await test.item(of: job, in: .pending)
                    #expect(try await test.state(of: job) == .paused)
                    #expect(performer.now.starts.count == 1)
                    try await test.queue.resume(job)
                }
                #expect(try await test.end(of: job).state == .completed)
                #expect(performer.now.starts.count == 2)
                await test.isAtRest()
            }
        }
    }

    @Test func aCancelEndsTheWaitAndCleansUp() async throws {
        let performer = FakePerformer { work in
            try await savePart(work)
            throw VFSError.timedOut
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.item(of: job, in: .retryWait)
            // Its destination is still its own.
            #expect(await !test.queue.claims.isEmpty)
            await test.time.waitForSleeper()
            try await test.queue.cancel(job)
            #expect(try await test.end(of: job).state == .cancelled)
            await test.isAtRest()
            #expect(performer.now.discards.flatMap(\.items).map(\.tempName) == [.part])
            #expect(try await test.queue.items(of: job)[0].tempName == nil)
            #expect(performer.now.starts.count == 1)
        }
    }

    @Test func aConnectionThatIsLostDuringTheDelayUsesNoAttempt() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { if attempts.next($0) == 1 { throw VFSError.timedOut } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            try await test.item(of: job, in: .retryWait)
            #expect(try await test.state(of: job) == .running)
            await test.setConnected(false, far)
            #expect(try await test.state(of: job) == .waitingForConnection)
            await test.passBackOff()
            try await test.item(of: job, in: .pending)
            #expect(try await test.state(of: job) == .waitingForConnection)
            #expect(performer.now.starts.count == 1)
            await test.setConnected(true, far)
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.items(of: job)[0].attempts == 1)
            await test.isAtRest()
        }
    }

    @Test func aHaltEndsTheTimer() async throws {
        let performer = FakePerformer { _ in throw VFSError.timedOut }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            try await test.item(of: job, in: .retryWait)
            await test.time.waitForSleeper()
            await test.queue.beforeEachWrite { throw diskFull }
            await #expect(throws: diskFull) { try await test.queue.pause(job) }
            #expect(test.time.sleeperCount == 0)
            #expect(await test.queue.retryTimer == nil)
        }
    }

    // MARK: Folders and batches

    @Test(arguments: [2, 6], [true, false])
    func aFolderWhoseFinishIsInterruptedStaysAndIsFinishedLater(failures: Int, isConnected: Bool) async throws {
        let attempts = Attempts()
        let source = try await memory([TreeNode("a", .directory([small("x")]))])
        let sessions = FakeSessions([source])
        let performer = FakePerformer { [far] work in
            guard work.phase == .finish, attempts.next(work) < failures else { return }
            if !isConnected { sessions.setStatus(of: far, isConnected: false) }
            throw VFSError.timedOut
        }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(copy("a"))
            for count in 1..<min(failures, 5) {
                let folder = try await test.items(of: job) { $0.first?.attempts == count }[0]
                #expect(folder.item.state == .awaitingChildren && folder.item.lastError == .timedOut)
                if !isConnected { await test.setConnected(true, far) }
                #expect(try await test.state(of: job) == .running)
                await test.passExactly(.seconds(1 << (count - 1)))
            }
            let isDone = failures <= 5
            #expect(try await test.end(of: job).state == (isDone ? .completed : .completedWithErrors))
            let folder = try await test.queue.items(of: job)[0]
            #expect(folder.item.lastError == (isDone ? nil : .timedOut) && folder.attempts == min(failures - 1, 5))
            #expect(performer.now.starts.count == 2 + min(failures, 5))
            await test.isAtRest()
        }
    }

    @Test func aBatchStopsAfterAnInterruption() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { work in
            if attempts.next(work) == 1, work.item.name == "f1" { throw VFSError.connectionLost }
        }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(4, to: far, size: 10))
            let items = try await test.items(of: job) { $0.map(\.item.state) == [.done, .retryWait, .done, .done] }
            #expect(items.map(\.attempts) == [0, 1, 0, 0])
            #expect(performer.now.starts.map(\.name) == ["f0", "f1", "f2", "f3"])
            // The rest had a new session.
            #expect(test.sessions.usage(of: far).total == 2)
            await test.passExactly(.seconds(1))
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
    }

    /// `all`: the call throws. Otherwise it names one item.
    @Test(arguments: [true, false])
    func eachItemOfABulkRemovalCountsItsOwnAttempt(all: Bool) async throws {
        let calls = Watched(0)
        let performer = FakePerformer(removeMany: { items in
            calls.update { $0 += 1 }
            guard calls.value == 1 else { return [:] }
            if all { throw VFSError.timedOut }
            return [items[1].item.id: .serverBusy()]
        })
        let sessions = FakeSessions()
        sessions.setStatus(of: far, canRemoveMany: true)
        try await withQueue(sessions: sessions, performer: performer) { test in
            let items = try files(3, from: far).map {
                PlannedItem(kind: .file, action: .delete, source: $0.source, size: 1)
            }
            let job = try await test.queue.submit(JobSpec(operation: .delete(targets: [])), items: items)
            let after = try await test.items(of: job) { $0.contains { $0.item.state == .retryWait } }
            #expect(after.map(\.attempts) == (all ? [1, 1, 1] : [0, 1, 0]))
            #expect(
                after.map(\.item.state) == (all ? Array(repeating: .retryWait, count: 3) : [.done, .retryWait, .done]))
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.removals.map(\.items.count) == [3, all ? 3 : 1])
            await test.isAtRest()
        }
    }

    // MARK: A full disk

    private static let full = [VFSError.insufficientSpace, .quotaExceeded]

    @Test(arguments: full)
    func aFullDiskPausesTheJob(error: VFSError) async throws {
        let attempts = Attempts()
        let performer = FakePerformer(holds: true) { if attempts.next($0) == 1, $0.item.name == "f0" { throw error } }
        try await withQueue(runningItems: 1, performer: performer) { test in
            // The last item of its job, so the job could end.
            let job = try await test.queue.submit(spec(), items: files(1))
            let paused = try await test.paused(job)
            #expect(paused.pauseReason == .destinationFull)
            #expect(paused.counters.itemsFailed == 1 && paused.finishedAt == nil)
            // The new job, the start, and the end of the item with the pause.
            #expect(test.writes.value == 3)
            let item = try await test.queue.items(of: job)[0]
            #expect(item.item.state == .failed && item.item.lastError == error && item.attempts == 0)
            #expect(test.time.sleeperCount == 0)

            let writes = test.writes.value
            try await test.queue.resume(job)
            // The resume with the item, and the start.
            #expect(test.writes.value == writes + 2)
            await performer.started(2)
            let again = try await test.queue.jobs()[0]
            #expect(again.state == .running && again.pauseReason == nil && again.counters.itemsFailed == 0)
            performer.releaseAll()
            let end = try await test.end(of: job)
            #expect(end.state == .completed && end.counters.itemsTotal == 1 && end.counters.itemsDone == 1)
            await test.isAtRest()
        }
    }

    @Test func aFullDiskStopsTheRestOfTheJob() async throws {
        let isFull = Watched(true)
        let performer = FakePerformer(holds: true) { work in
            if isFull.value, work.item.name == "f1" { throw VFSError.insufficientSpace }
        }
        try await withQueue(runningItems: 2, performer: performer) { test in
            var items = try files(4, size: 10)
            items[0].size = 1 << 20
            let job = try await test.queue.submit(spec(), items: items)
            // Of the batch, only the first has tried.
            try await test.paused(job)
            await test.passPauseLimit()
            try await test.items(of: job) { $0.map(\.item.state) == [.paused, .failed, .paused, .paused] }
            #expect(Set(performer.now.starts.map(\.name)) == ["f0", "f1"])
            let other = try await test.queue.submit(spec(), items: files(1, "other"))
            performer.releaseAll()
            #expect(try await test.end(of: other).state == .completed)

            isFull.update { $0 = false }
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).counters.itemsDone == 4)
            await test.isAtRest()
        }
    }

    @Test func aSecondFullDiskPausesAgain() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { if attempts.next($0) <= 6 { throw VFSError.quotaExceeded } }
        try await withQueue(performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            for count in 1...6 {
                #expect(try await test.paused(job, times: count).pauseReason == .destinationFull)
                try await test.queue.resume(job)
            }
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
    }

    /// Two items end with the error before the pause can stop either. With `isPaused` the user has paused before that.
    @Test(arguments: [true, false])
    func itemsThatFindTheDiskFullTogetherComeBackTogether(isPaused: Bool) async throws {
        let isClosing = Watched(0)
        let mayClose = Watched(false)
        let attempts = Attempts()
        let sessions = FakeSessions(onClose: { _, fileSystem in
            guard fileSystem != .local else { return }
            isClosing.update { $0 += 1 }
            await mayClose.wait { $0 }
        })
        let performer = FakePerformer { if attempts.next($0) == 1 { throw VFSError.insufficientSpace } }
        try await withQueue(sessions: sessions, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2, to: far))
            await isClosing.wait { $0 == 2 }
            if isPaused { try await test.queue.pause(job) }
            mayClose.update { $0 = true }
            try await test.items(of: job) { $0.allSatisfy { $0.item.state == .failed } }
            #expect(await test.queue.wait { $0.runs.isEmpty })
            let paused = try await test.queue.jobs()[0]
            #expect(paused.state == .paused)
            #expect(paused.pauseReason == (isPaused ? .user : .destinationFull))
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).counters.itemsDone == 2)
            #expect(performer.now.starts.count == 4)
            await test.isAtRest()
        }
    }

    @Test func aResumeLeavesOtherFailedItemsAlone() async throws {
        let attempts = Attempts()
        let performer = FakePerformer { work in
            if work.item.name == "f0" { throw VFSError.readOnly }
            if work.item.name == "f1", attempts.next(work) == 1 { throw VFSError.insufficientSpace }
        }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(3))
            try await test.paused(job)
            try await test.queue.resume(job)
            let end = try await test.end(of: job)
            #expect(end.state == .completedWithErrors)
            #expect(end.counters.itemsDone == 2 && end.counters.itemsFailed == 1)
            #expect(try await test.queue.items(of: job).map(\.item.lastError) == [.readOnly, nil, nil])
            #expect(performer.now.starts.map(\.name) == ["f0", "f1", "f1", "f2"])
            await test.isAtRest()
        }
    }

    @Test func aCancelInsteadOfTheResume() async throws {
        let performer = FakePerformer { _ in throw VFSError.insufficientSpace }
        try await withQueue(runningItems: 1, performer: performer) { test in
            let job = try await test.queue.submit(spec(), items: files(2))
            try await test.paused(job)
            try await test.queue.cancel(job)
            #expect(try await test.end(of: job).state == .cancelled)
            #expect(try await test.queue.items(of: job).map(\.item.state) == [.failed, .cancelled])
            await test.isAtRest()
            try await test.queue.resume(job)
            #expect(try await test.state(of: job) == .cancelled)
            #expect(performer.now.starts.count == 1)
        }
    }

    /// The folder cannot be made, so nothing in it is copied. `isListed`: its children are known by then.
    @Test(arguments: [true, false], [true, false])
    func aFolderThatFoundTheDiskFullComesBackWithItsChildren(isListed: Bool, onNewQueue: Bool) async throws {
        let isFull = Watched(true)
        let mayList = Watched(isListed)
        let mayFail = Watched(false)
        let tree = [TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y")]))]))]
        let source = HookedFileSystem(
            wrapped: try await memory(tree), beforeBatch: { _, _ in await mayList.wait { $0 } })
        let performer = FakePerformer { work in
            guard isFull.value, work.item.name == "a" else { return }
            await mayFail.wait { $0 }
            throw VFSError.insufficientSpace
        }
        func finish(_ test: TestQueue, _ job: JobID) async throws {
            isFull.update { $0 = false }
            mayList.update { $0 = true }
            try await test.queue.resume(job)
            let end = try await test.end(of: job)
            #expect(end.state == .completed)
            #expect(end.counters.itemsTotal == 4 && end.counters.itemsDone == 4 && end.counters.itemsFailed == 0)
            #expect(try await test.queue.items(of: job).map(\.name).sorted() == ["a", "b", "x", "y"])
            #expect(try await test.queue.directoriesToList(of: job).isEmpty)
            await test.isAtRest()
        }
        try await withQueues(
            restarts: onNewQueue, endsAtRest: false, sessions: FakeSessions([source]), performer: performer,
            first: { test in
                let job = try await test.queue.submit(copy("a"))
                try await test.items(of: job) { $0.count == (isListed ? 4 : 1) }
                if isListed {
                    #expect(await test.queue.wait { $0.active[job]?.job.job.counters.expansionComplete == true })
                }
                mayFail.update { $0 = true }
                try await test.paused(job)
                let items = try await test.queue.items(of: job)
                #expect(items.allSatisfy { $0.item.state == .failed && $0.item.lastError == .insufficientSpace })
                return job
            }, second: finish)
    }

    /// `y` finds the disk full below `a/b`, and `x` in `a` is skipped or fails otherwise.
    @Test(arguments: [nil, JobItem.State.skipped, .failed], [true, false])
    func theFoldersAboveJudgeTheirChildrenAnew(sibling: JobItem.State?, onNewQueue: Bool) async throws {
        let isFull = Watched(true)
        let source = try await memory([
            TreeNode("a", .directory([small("x"), TreeNode("b", .directory([small("y")]))]))
        ])
        let judged = Recorder<String>()
        let performer = FakePerformer { work in
            if work.phase == .finish {
                judged.append("\(work.item.name) \(work.hasFailedChildren) \(work.hasSkippedChildren)")
            }
            switch work.item.name {
            case "x" where sibling == .skipped: throw ConflictOutcome.skip(warning: nil)
            case "x" where sibling == .failed: throw VFSError.readOnly
            case "y" where isFull.value: throw VFSError.insufficientSpace
            default: break
            }
        }
        func finish(_ test: TestQueue, _ job: JobID) async throws {
            #expect(judged.values.isEmpty)
            isFull.update { $0 = false }
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == (sibling == .failed ? .completedWithErrors : .completed))
            #expect(judged.values == ["b false false", "a \(sibling == .failed) \(sibling == .skipped)"])
            await test.isAtRest()
        }
        try await withQueues(
            restarts: onNewQueue, endsAtRest: false, runningItems: 1, sessions: FakeSessions([source]),
            performer: performer,
            first: { test in
                let job = try await test.queue.submit(copy("a"))
                try await test.paused(job)
                #expect(await test.queue.wait { $0.runs.isEmpty && $0.active[job]?.lister == nil })
                return job
            }, second: finish)
    }

    @Test func aMovedFolderRemovesItsSourceAfterAFullDisk() async throws {
        let from = try await memory([
            TreeNode("from", .directory([TreeNode("a", .directory([small("x"), small("y")]))]))
        ])
        let memory = try await memory([TreeNode("to", .directory([]))], id: far)
        let to = FaultyFileSystem(memory, faults: [.failCall(.write, number: 2, with: .insufficientSpace)])
        try await withDataPath(from, to, runningItems: 1) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .move(
                        sources: [SourceRef(location: .at("from/a"))], destinationDirectory: .at("to", on: far))))
            #expect(try await test.paused(job).pauseReason == .destinationFull)
            #expect(try await from.tree("from").keys.contains("a"))
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
        #expect(try await from.tree("from").isEmpty)
        #expect(try await memory.tree("to").keys.sorted() == ["a", "a/x", "a/y"])
    }

    // MARK: The stall watchdog

    private static let watched = RetryPolicy(jitter: { 1 })

    @Test func aStallEndsTheAttemptAfter120SecondsAndNotBefore() async throws {
        let performer = FakePerformer(holds: true, onCancel: .throwsVFSCancelled) { $0.control.isStreaming = true }
        try await withQueue(performer: performer, retry: Self.watched) { test in
            let job = try await test.queue.submit(spec(), items: files(2, to: far, size: 10))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            await test.time.waitForSleeper()
            test.time.advance(by: .milliseconds(119_999))
            await test.time.waitForSleeper()
            #expect(performer.now.cancelled.isEmpty)
            test.time.advance(by: .milliseconds(1))
            await performer.cancelled(id)
            let items = try await test.items(of: job) { $0[0].item.state == .retryWait }
            #expect(items[0].item.lastError == .timedOut && items[0].attempts == 1)
            // The rest of the batch did not try with the cancelled task, and has lost nothing.
            #expect(items[1].attempts == 0 && items[1].item.lastError == nil)
            performer.releaseAll()
            try await test.items(of: job) { $0[1].item.state == .done }
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.map(\.name) == ["f0", "f1", "f0"])
            await test.isAtRest()
        }
    }

    /// The time counts from the last sign of life, not from the start of the run.
    @Test func theLastChunkCounts() async throws {
        let control = Watched<RunControl?>(nil)
        let performer = FakePerformer(holds: true) { work in control.update { $0 = work.control } }
        try await withQueue(performer: performer, retry: Self.watched) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            await performer.started(1)
            await control.wait { $0 != nil }
            await test.time.waitForSleeper()
            test.time.advance(by: .seconds(50))
            control.value?.isStreaming = true
            test.time.advance(by: .seconds(40))
            control.value?.didWrite(1)
            for step in [Duration.seconds(30), .milliseconds(89_999)] {
                await test.time.waitForSleeper()
                test.time.advance(by: step)
            }
            await test.time.waitForSleeper()
            #expect(performer.now.cancelled.isEmpty)
            test.time.advance(by: .milliseconds(1))
            #expect(try await test.item(of: job, in: .retryWait).item.lastError == .timedOut)
            try await test.queue.cancel(job)
            await test.isAtRest()
        }
    }

    /// Server-side copies and checksums report nothing, and `finish` can take minutes.
    @Test func whatIsNotStreamedIsNotWatched() async throws {
        let performer = FakePerformer(holds: true) { work in
            work.control.isStreaming = true
            work.control.didWrite(10)
            work.control.isStreaming = false
        }
        try await withQueue(performer: performer, retry: Self.watched) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            await performer.started(1)
            for _ in 0..<10 {
                await test.time.waitForSleeper()
                test.time.advance(by: .seconds(60))
            }
            await test.time.waitForSleeper()
            #expect(performer.now.cancelled.isEmpty)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count == 1)
            await test.isAtRest()
        }
    }

    @Test func aHoldIsNoStall() async throws {
        let performer = FakePerformer(holds: true, holdsInPlace: true) { $0.control.isStreaming = true }
        try await withQueue(performer: performer, retry: Self.watched) { test in
            let job = try await test.queue.submit(spec(), items: files(1))
            await performer.started(1)
            let id = try #require(performer.now.starts.first).id
            try await test.queue.pause(job)
            performer.callBack(id)
            try await test.item(of: job, in: .paused)
            for _ in 0..<10 {
                await test.time.waitForSleeper()
                test.time.advance(by: .seconds(60))
            }
            await test.time.waitForSleeper()
            #expect(performer.now.cancelled.isEmpty)
            performer.releaseAll()
            try await test.queue.resume(job)
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count == 1)
            await test.isAtRest()
        }
    }

    @Test func aWaitForTheSpeedLimitIsNoStall() async throws {
        let performer = FakePerformer { work in
            work.control.isStreaming = true
            try await work.control.willWrite(200)
        }
        try await withQueue(speedLimit: 1, performer: performer, retry: Self.watched) { test in
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            while try await test.state(of: job)?.isTerminal == false, test.time.engineClock.now() < .seconds(400) {
                // That of the limit and that of the watchdog, until the item has ended.
                _ = await test.queue.wait { _ in
                    test.time.sleeperCount >= 2 || test.changes.value.last?.state == .completed
                }
                test.time.advance(by: .milliseconds(500))
            }
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.time.engineClock.now() > .seconds(121))
            #expect(performer.now.starts.count == 1)
            await test.isAtRest()
        }
    }

    /// Ten minutes of comparing, with a chunk each minute.
    @Test func aLongReadBackIsNoStall() async throws {
        let clock = Watched<EngineClock?>(nil)
        let performer = FakePerformer { work in
            guard let clock = clock.value else { return }
            work.control.isStreaming = true
            for _ in 0..<10 {
                try await clock.sleep(.seconds(60))
                try await work.control.willWrite(0)
            }
        }
        try await withQueue(performer: performer, retry: Self.watched) { test in
            clock.update { $0 = test.time.engineClock }
            let job = try await test.queue.submit(spec(), items: files(1, to: far))
            for _ in 0..<10 {
                // The performer and the watchdog.
                await test.time.waitForSleepers(2)
                test.time.advance(by: .seconds(60))
            }
            #expect(try await test.end(of: job).state == .completed)
            #expect(performer.now.starts.count == 1)
            await test.isAtRest()
        }
    }

    /// With the real data path: the destination stops answering while the copy is read back.
    @Test func aReadBackThatStopsIsAStall() async throws {
        let from = try await memory([TreeNode("from", .directory([TreeNode("x", .file(size: 600_000, seed: 1))]))])
        let memory = try await memory([TreeNode("to", .directory([]))], id: far)
        let hasStopped = Watched(false)
        let to = FaultyFileSystem(
            memory,
            faults: [
                .hook(.read, atBytes: 1000) {
                    guard !hasStopped.value else { return }
                    hasStopped.update { $0 = true }
                    // Until the task is cancelled.
                    await Watched(0).wait { _ in false }
                }
            ])
        let sessions = FakeSessions([from, to])
        try await withQueue(sessions: sessions, itemPerformer: DataPath(), retry: Self.watched) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("from/x"))], destinationDirectory: .at("to", on: far)),
                    verification: .readBack))
            await hasStopped.wait { $0 }
            await test.time.waitForSleeper()
            test.time.advance(by: .milliseconds(119_999))
            await test.time.waitForSleeper()
            #expect(try await test.queue.items(of: job)[0].item.state == .running)
            test.time.advance(by: .milliseconds(1))
            let item = try await test.item(of: job, in: .retryWait)
            #expect(item.item.lastError == .timedOut && item.attempts == 1)
            await test.passBackOff()
            #expect(try await test.end(of: job).state == .completed)
            await test.isAtRest()
        }
        #expect(try await memory.tree("to") == from.tree("from"))
    }

    /// What takes long. A write into a sink that keeps the parts of an upload returns only when a whole part is sent.
    enum Slow: CaseIterable, Sendable { case partSentToASinkThatKeepsThem, writeIntoAnotherSink, readBetweenTwoParts }

    @Test(arguments: Slow.allCases)
    func aPartThatTakesLongToSendIsNoStall(_ slow: Slow) async throws {
        let from = try await memory([TreeNode("from", .directory([TreeNode("x", .file(size: 600_000, seed: 1))]))])
        let memory = try await memory([TreeNode("to", .directory([]))], id: far)
        let keeps = memory.view(
            capabilities: capabilities { $0.sinkPublishesAtomically = slow != .writeIntoAnotherSink })
        let clock = Watched<EngineClock?>(nil)
        let once = Once()
        let side: FaultyFileSystem.Direction = slow == .readBetweenTwoParts ? .read : .write
        // Ten minutes, once, after the first chunk, or until the task is cancelled.
        let fault = FaultyFileSystem.Fault.hook(side, atBytes: 300_000) {
            guard once.first() else { return }
            try? await clock.value?.sleep(.seconds(600))
        }
        let source: any FileSystem = side == .read ? FaultyFileSystem(from, faults: [fault]) : from
        let destination: any FileSystem = side == .write ? FaultyFileSystem(keeps, faults: [fault]) : keeps
        let sessions = FakeSessions([source, destination])
        try await withQueue(sessions: sessions, itemPerformer: DataPath(), retry: Self.watched) { test in
            clock.update { $0 = test.time.engineClock }
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: [SourceRef(location: .at("from/x"))], destinationDirectory: .at("to", on: far))))
            if slow == .partSentToASinkThatKeepsThem {
                for _ in 0..<10 {
                    // The write and the watchdog.
                    await test.time.waitForSleepers(2)
                    test.time.advance(by: .seconds(60))
                }
            } else {
                await test.time.waitForSleepers(2)
                test.time.advance(by: .milliseconds(119_999))
                await test.time.waitForSleepers(2)
                #expect(try await test.queue.items(of: job)[0].item.state == .running)
                test.time.advance(by: .milliseconds(1))
                let item = try await test.item(of: job, in: .retryWait)
                #expect(item.item.lastError == .timedOut && item.attempts == 1)
                await test.passBackOff()
            }
            #expect(try await test.end(of: job).state == .completed)
            #expect(try await test.queue.items(of: job)[0].item.lastError == nil)
            await test.isAtRest()
        }
        #expect(try await memory.tree("to") == from.tree("from"))
    }

    // MARK: The lister

    @Test(arguments: [VFSError.timedOut, .authenticationFailed(reason: ""), .hostKeyRejected])
    func theListerGivesUpAfterFiveAttempts(error: VFSError) async throws {
        let calls = Watched(0)
        let sessions = FakeSessions { _ in
            calls.update { $0 += 1 }
            throw error
        }
        try await withQueue(sessions: sessions) { test in
            let job = try await test.queue.submit(copy("x"))
            for (count, delay) in [1, 2, 4, 8].enumerated() {
                await test.time.waitForSleeper()
                test.time.advance(by: .seconds(delay) - .milliseconds(1))
                await test.time.waitForSleeper()
                #expect(calls.value == count + 1)
                test.time.advance(by: .milliseconds(1))
                await calls.wait { $0 == count + 2 }
            }
            let end = try await test.end(of: job)
            #expect(end.state == .failed && end.counters.expansionComplete)
            #expect(calls.value == 5)
            await test.isAtRest()
        }
    }

    /// Each folder is listed only at the fourth try.
    @Test func theListerCountsAnewAfterProgress() async throws {
        let tries = Attempts()
        let failures = Watched(0)
        let tree = TreeNode("a", .directory([TreeNode("b", .directory([TreeNode("c", .directory([small("x")]))]))]))
        let source = HookedFileSystem(
            wrapped: try await memory([tree]),
            beforeBatch: { path, number in
                guard number == 0, tries.next(path.components.last?.display ?? "") < 4 else { return }
                failures.update { $0 += 1 }
                throw VFSError.timedOut
            })
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            for folder in 0..<3 {
                for (count, delay) in [1, 2, 4].enumerated() {
                    await failures.wait { $0 == folder * 3 + count + 1 }
                    await test.time.waitForSleeper()
                    test.time.advance(by: .seconds(delay))
                }
            }
            let end = try await test.end(of: job)
            #expect(end.state == .completed && end.counters.itemsDone == 4)
            #expect(failures.value == 9)
            await test.isAtRest()
        }
    }

    @Test func aListingWaitsForABusyServerAsLongAsItStated() async throws {
        let calls = Watched(0)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("x")]))]),
            beforeBatch: { _, _ in
                calls.update { $0 += 1 }
                if calls.value == 1 { throw VFSError.serverBusy(retryAfter: 60) }
            })
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            await test.time.waitForSleeper()
            test.time.advanceToNextSleeper()
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.time.engineClock.now() == .seconds(61))
            await test.isAtRest()
        }
    }

    /// As the items do.
    @Test func aListingKeepsWaitingForABusyServerOverAPause() async throws {
        let calls = Watched(0)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("x")]))]),
            beforeBatch: { _, _ in
                calls.update { $0 += 1 }
                if calls.value == 1 { throw VFSError.serverBusy(retryAfter: 60) }
            })
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            // A run that is paused would have a timer too.
            try await test.item(of: job, in: .awaitingChildren)
            await test.time.waitForSleeper()
            test.time.advance(by: .seconds(20))
            try await test.queue.pause(job)
            try await test.queue.resume(job)
            // Without the wait nothing would sleep.
            try await withDeadline(.seconds(10)) { await test.time.waitForSleeper() }
            #expect(calls.value == 1)
            test.time.advanceToNextSleeper()
            #expect(try await test.end(of: job).state == .completed)
            #expect(test.time.engineClock.now() == .seconds(61))
            await test.isAtRest()
        }
    }

    /// What was recorded before is no progress when it is found again.
    @Test func aListingThatAlwaysBreaksOffIsBounded() async throws {
        let calls = Watched(0)
        let source = HookedFileSystem(
            wrapped: try await memory([TreeNode("a", .directory([small("x")]))]),
            beforeBatch: { _, number in
                guard number > 0 else { return }
                calls.update { $0 += 1 }
                throw VFSError.connectionLost
            })
        try await withQueue(sessions: FakeSessions([source])) { test in
            let job = try await test.queue.submit(copy("a"))
            for count in 1...4 {
                await calls.wait { $0 == count }
                await test.time.waitForSleeper()
                test.time.advanceToNextSleeper()
            }
            let end = try await test.end(of: job)
            #expect(end.state == .completedWithErrors && end.counters.expansionComplete)
            #expect(calls.value == 5)
            await test.isAtRest()
        }
    }

    @Test func aListerThatGivesUpFailsWhatIsLeftInOneWrite() async throws {
        let calls = Watched(0)
        let names = (0..<100).map { "d\($0)" }
        let source = HookedFileSystem(
            wrapped: try await memory(names.map { TreeNode($0, .directory([small("x")])) }),
            beforeBatch: { _, _ in
                calls.update { $0 += 1 }
                throw VFSError.timedOut
            })
        // The folders do not end meanwhile, so nothing else is written.
        let performer = FakePerformer(holds: true)
        try await withQueue(sessions: FakeSessions([source]), performer: performer) { test in
            let job = try await test.queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: names.map { SourceRef(location: try .at($0)) },
                        destinationDirectory: .at("in", on: far))))
            await performer.started(4)
            for _ in 1...4 {
                await test.time.waitForSleeper()
                if calls.value == 4 { break }
                test.time.advanceToNextSleeper()
            }
            let pending = try await test.queue.directoriesToList(of: job)
            #expect(pending.count == 100)
            #expect(try await test.queue.items(of: job).count == 100)
            let writes = test.writes.value
            test.time.advanceToNextSleeper()
            #expect(await test.queue.wait { $0.active[job]?.job.job.counters.expansionComplete == true })
            #expect(test.writes.value == writes + 1)
            let items = try await test.queue.items(of: job)
            #expect(items.allSatisfy { $0.item.state == .failed && $0.item.lastError == .timedOut })
            #expect(try await test.queue.directoriesToList(of: job).isEmpty)
            performer.releaseAll()
            #expect(try await test.end(of: job).state == .failed)
            #expect(calls.value == 5)
            await test.isAtRest()
        }
    }
}
