import TestSupport
import Testing

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_IdleExit {
    private static let grace = Duration.milliseconds(200)

    private let calls = Recorder<Bool>()
    private let idleExit: IdleExit

    init() {
        idleExit = IdleExit(
            grace: Self.grace, isWorking: { false }, beginShutdown: { Task {} },
            onIdle: { [calls] in calls.append(true) })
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

    @Test func itWaitsForTheWorkAndThenForTheShutdown() async throws {
        let isDone = Switch()
        let hasEnded = Switch()
        let shutdowns = Recorder<Bool>()
        let idleExit = IdleExit(
            grace: Self.grace, isWorking: { !isDone.isOn },
            beginShutdown: {
                shutdowns.append(true)
                return Task { while !hasEnded.isOn { try? await Task.sleep(for: .milliseconds(5)) } }
            }, onIdle: { [calls] in calls.append(true) })
        idleExit.sessionOpened()
        idleExit.sessionClosed()
        try await Task.sleep(for: Self.grace * 3)
        #expect(shutdowns.values.isEmpty)

        isDone.turnOn()
        try await waitUntil { !shutdowns.values.isEmpty }
        try await Task.sleep(for: Self.grace * 2)
        #expect(calls.values.isEmpty)

        hasEnded.turnOn()
        try await firstCall()
        #expect(shutdowns.values.count == 1)
    }

    @Test(arguments: [false, true])
    func aSessionStopsTheExitWhileItWaits(afterTheShutdownHasBegun: Bool) async throws {
        let mayGoOn = Switch()
        let looks = Recorder<Bool>()
        let shutdowns = Recorder<Bool>()
        let idleExit = IdleExit(
            grace: Self.grace,
            isWorking: {
                looks.append(true)
                return !afterTheShutdownHasBegun && !mayGoOn.isOn
            },
            beginShutdown: {
                shutdowns.append(true)
                return Task { while !mayGoOn.isOn { try? await Task.sleep(for: .milliseconds(5)) } }
            }, onIdle: { [calls] in calls.append(true) })
        idleExit.sessionOpened()
        idleExit.sessionClosed()
        try await waitUntil { !(afterTheShutdownHasBegun ? shutdowns : looks).values.isEmpty }

        idleExit.sessionOpened()
        mayGoOn.turnOn()
        try await Task.sleep(for: Self.grace * 3)
        #expect(calls.values.isEmpty)
        #expect(shutdowns.values.count == (afterTheShutdownHasBegun ? 1 : 0))

        idleExit.sessionClosed()
        try await firstCall()
    }

    /// Ends in the time limit of the suite when no call comes.
    private func firstCall() async throws {
        while calls.values.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
    }
}
