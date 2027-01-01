import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct Unit_VFS_CancellableWait {
    @Test func anAnswerEndsTheWait() async {
        var wasTaken = false
        let answer = await cancellableWait(cancelled: 0) { wasTaken = $0.resume(returning: 1) }
        #expect(answer == 1)
        #expect(wasTaken)
    }

    /// Cancelled before the wait, or around its start.
    @Test func aCancelEndsTheWaitAndALaterAnswerIsIgnored() async throws {
        let waiters = Recorder<Waiter<Int>>()
        let waits = (0..<200).map { _ in
            Task { await cancellableWait(cancelled: 0) { waiters.append($0) } }
        }
        for wait in waits { wait.cancel() }
        try await withDeadline(.seconds(10)) { for wait in waits { #expect(await wait.value == 0) } }
        #expect(waiters.values.count == 200)
        for waiter in waiters.values { #expect(!waiter.resume(returning: 1)) }
    }

    @Test func aWaitThatHasBegunEndsToo() async throws {
        let waiters = Recorder<Waiter<Int>>()
        let wait = Task { await cancellableWait(cancelled: 0) { waiters.append($0) } }
        while waiters.values.isEmpty { try await Task.sleep(for: .milliseconds(1)) }
        wait.cancel()
        try await withDeadline(.seconds(10)) { #expect(await wait.value == 0) }
    }

    /// A turn that nobody takes would be lost for all others.
    @Test func aTurnPassesOverTheCancelled() async throws {
        let turns = Turns(1)
        try await turns.take()
        let cancelled = (0..<20).map { _ in Task { try await turns.take() } }
        try await Task.sleep(for: .milliseconds(20))
        let next = Task { try await turns.take() }
        for task in cancelled { task.cancel() }
        try await withDeadline(.seconds(10)) {
            for task in cancelled { await #expect(throws: CancellationError.self) { try await task.value } }
            await turns.giveBack()
            try await next.value
            await turns.giveBack()
            try await turns.take()
        }
    }
}
