import TestSupport
import Testing

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_IdleExit {
    private static let grace = Duration.milliseconds(200)

    private let calls = Recorder<Bool>()
    private let idleExit: IdleExit

    init() {
        idleExit = IdleExit(grace: Self.grace) { [calls] in calls.append(true) }
    }

    @Test func nothingHappensBeforeTheFirstSession() async throws {
        try await Task.sleep(for: Self.grace * 2)
        #expect(calls.values.isEmpty)
    }

    @Test func itIsCalledOnceAfterTheLastSession() async throws {
        idleExit.sessionOpened()
        idleExit.sessionOpened()
        idleExit.sessionClosed()
        try await Task.sleep(for: Self.grace * 2)
        #expect(calls.values.isEmpty, "One session was still open")

        idleExit.sessionClosed()
        #expect(calls.values.isEmpty, "The grace period had only begun")
        try await firstCall()

        idleExit.sessionOpened()
        idleExit.sessionClosed()
        try await Task.sleep(for: Self.grace * 2)
        #expect(calls.values.count == 1)
    }

    @Test func aSessionWithinTheGracePeriodStopsTheExit() async throws {
        idleExit.sessionOpened()
        idleExit.sessionClosed()
        idleExit.sessionOpened()
        try await Task.sleep(for: Self.grace * 3)
        #expect(calls.values.isEmpty)

        idleExit.sessionClosed()
        try await firstCall()
    }

    /// Ends in the time limit of the suite when no call comes.
    private func firstCall() async throws {
        while calls.values.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }
}
