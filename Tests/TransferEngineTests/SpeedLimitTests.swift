import Foundation
import TestSupport
import Testing
import TransferEngine

private let kibibyte = 1024
private let mebibyte = 1024 * 1024
private let chunk = 256 * kibibyte

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Transfer_SchedulerSpeedLimit {
    let time = ManualClock()

    private func limit(_ bytesPerSecond: Int?) -> SpeedLimit {
        SpeedLimit(bytesPerSecond: bytesPerSecond.map(UInt64.init), clock: time.engineClock)
    }

    /// The bytes granted in `seconds` to callers that each ask for one chunk after the other.
    private func granted(by limit: SpeedLimit, callers: Int, seconds: Int) async -> Int {
        let grants = Recorder<Duration>()
        let clock = time.engineClock
        let tasks = (0..<callers).map { _ in
            Task {
                while true {
                    try await limit.take(chunk)
                    grants.append(clock.now())
                }
            }
        }
        let end = Duration.seconds(seconds)
        while clock.now() < end {
            await time.waitForSleepers(callers)
            time.advanceToNextSleeper()
        }
        await time.waitForSleepers(callers)
        for task in tasks { task.cancel() }
        return grants.values.count { $0 <= end } * chunk
    }

    @Test(arguments: [1, 4], [1, 20])
    func holdsTheRateOverFiveSeconds(callers: Int, mebibytesPerSecond: Int) async {
        let rate = mebibytesPerSecond * mebibyte
        let bytes = await granted(by: limit(rate), callers: callers, seconds: 5)
        #expect(abs(bytes - 5 * rate) <= 5 * rate / 10)
    }

    @Test(arguments: [1, 4])
    func holdsARateBelowOneChunkPerSecond(callers: Int) async {
        let rate = 50 * kibibyte
        let bytes = await granted(by: limit(rate), callers: callers, seconds: 200)
        #expect(abs(bytes - 200 * rate) <= 200 * rate / 10)
    }

    @Test func noLimitNeverSleeps() async throws {
        let clock = EngineClock(
            now: { .zero }, sleep: { _ in Issue.record("slept without a limit") }, date: { Date() })
        let limit = SpeedLimit(bytesPerSecond: nil, clock: clock)
        for _ in 0..<1000 { try await limit.take(chunk) }
    }

    @Test(arguments: [nil, mebibyte])
    func aChangedLimitFreesAWaitingCallerWithinOneSecond(newLimit: Int?) async throws {
        let limit = limit(1)
        let caller = Task { try await limit.take(chunk) }
        await time.waitForSleepers(1)
        limit.set(newLimit.map(UInt64.init))
        time.advance(by: .seconds(1))
        try await caller.value
    }

    @Test func aLimitSetLaterStartsEmpty() async throws {
        let limit = limit(nil)
        try await limit.take(chunk)
        time.advance(by: .seconds(60))
        limit.set(UInt64(chunk))
        let caller = Task { try await limit.take(chunk) }
        await time.waitForSleepers(1)
        time.advance(by: .seconds(1))
        try await caller.value
    }

    @Test func aCancelledCallerThrowsAndGivesItsBytesBack() async throws {
        let limit = limit(mebibyte)
        let first = Task { try await limit.take(mebibyte) }
        await time.waitForSleepers(1)
        let second = Task { try await limit.take(mebibyte) }
        await time.waitForSleepers(2)
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        time.advance(by: .seconds(1))
        try await second.value
    }

    @Test func callersAreServedInTheOrderInWhichTheyAsked() async throws {
        let limit = limit(mebibyte)
        let big = Task { try await limit.take(mebibyte / 2) }
        await time.waitForSleepers(1)
        let small = Task { try await limit.take(mebibyte / 4) }
        await time.waitForSleepers(2)
        time.advanceToNextSleeper()
        try await big.value
        #expect(abs(time.engineClock.now() / .seconds(1) - 0.5) < 0.001)
        time.advanceToNextSleeper()
        try await small.value
        #expect(abs(time.engineClock.now() / .seconds(1) - 0.75) < 0.001)
    }

    @Test func atMostOneSecondIsSavedUp() async throws {
        let limit = limit(mebibyte)
        time.advance(by: .seconds(60))
        try await limit.take(mebibyte)
        let caller = Task { try await limit.take(chunk) }
        await time.waitForSleepers(1)
        time.advanceToNextSleeper()
        try await caller.value
        #expect(abs(time.engineClock.now() / .seconds(1) - 60.25) < 0.001)
    }

    @Test(arguments: [(UInt64.zero, 1), (UInt64.max, Int.max)])
    func extremeRatesWork(rate: UInt64, count: Int) async throws {
        let limit = SpeedLimit(bytesPerSecond: rate, clock: time.engineClock)
        let caller = Task { try await limit.take(count) }
        await time.waitForSleepers(1)
        time.advance(by: .seconds(1))
        try await caller.value
    }
}
