import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct Unit_VFS_ManualClock {
    /// Otherwise the time limit of a test could not end it.
    @Test func aCancelledWaitForASleeperEnds() async throws {
        let clock = ManualClock()
        let waits = (0..<100).map { _ in Task { await clock.waitForSleeper() } }
        // Some wait by now, and others have not begun.
        for wait in waits { wait.cancel() }
        let late = Task {
            while !Task.isCancelled { await Task.yield() }
            await clock.waitForSleeper()
        }
        late.cancel()
        try await withDeadline(.seconds(10)) { for wait in waits + [late] { await wait.value } }
        // None of them is woken once more.
        let other = Task { await clock.waitForSleeper() }
        let sleeper = Task { try await clock.sleep(for: .seconds(1)) }
        try await withDeadline(.seconds(10)) { await other.value }
        clock.advanceToNextSleeper()
        try await sleeper.value
    }

    /// One that waits already when it is cancelled.
    @Test func aWaitThatHasBegunEndsToo() async throws {
        let clock = ManualClock()
        let wait = Task { await clock.waitForSleepers(2) }
        try await Task.sleep(for: .milliseconds(50))
        wait.cancel()
        try await withDeadline(.seconds(10)) { await wait.value }
        let sleepers = (0..<2).map { _ in Task { try await clock.sleep(for: .seconds(1)) } }
        try await withDeadline(.seconds(10)) { await clock.waitForSleepers(2) }
        clock.advanceToNextSleeper()
        for sleeper in sleepers { try await sleeper.value }
    }
}
