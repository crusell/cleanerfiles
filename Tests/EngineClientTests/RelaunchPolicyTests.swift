import EngineProtocol
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_RelaunchPolicy {
    private static let stat = Request.stat(Location(fileSystem: .local, path: .root), followSymlinks: false)

    @Test(arguments: [
        ([0, 1, 2], [true, true, false]),
        ([0, 30, 60], [true, true, false]),
        ([0, 30, 61], [true, true, true]),
        ([0, 1, 62], [true, true, true]),
        ([0, 30, 61, 62], [true, true, true, false]),
        ([0, 61, 122, 183], [true, true, true, true]),
    ])
    func theThirdCrashWithinAMinuteStopsTheRelaunch(_ seconds: [Int], _ allowed: [Bool]) {
        var policy = RelaunchPolicy()
        #expect(seconds.map { policy.allowsRelaunch(afterCrashAt: .seconds($0)) } == allowed)
    }

    @Test func theClientStopsAfterThreeCrashesAndSaysSoOnce() async throws {
        let clock = ManualClock()
        let engine = EngineDouble()
        let client = engine.client(clock: clock)
        for crash in 1...3 {
            try await answer(client, engine)
            engine.channels[crash - 1].interrupt()
            clock.advance(by: .seconds(1))
        }
        #expect(client.status == .stopped)
        for _ in 0..<2 {
            await #expect(throws: VFSError.connectionLost) { try await client.send(Self.stat) }
            await #expect(throws: VFSError.connectionLost) { for try await _ in client.list(.localRoot) {} }
        }
        #expect(engine.channels.count == 3)
        client.close()
        #expect(await client.statuses().filter { $0 == .stopped }.count == 1)
    }

    @Test func aCrashAfterAMinuteDoesNotStopTheClient() async throws {
        let clock = ManualClock()
        let engine = EngineDouble()
        let client = engine.client(clock: clock)
        for crash in 1...4 {
            try await answer(client, engine)
            engine.channels[crash - 1].interrupt()
            #expect(client.status == .interrupted)
            clock.advance(by: .seconds(31))
        }
    }

    @Test func tryAgainStartsTheCountFromTheBeginning() async throws {
        let engine = EngineDouble()
        let client = engine.client()
        for crash in 1...5 {
            if crash == 4 {
                #expect(client.status == .stopped)
                client.allowRelaunch()
                #expect(client.status == .interrupted)
            }
            try await answer(client, engine)
            engine.channels[crash - 1].interrupt()
        }
        #expect(client.status == .interrupted)
    }

    @Test func tryAgainChangesNothingWhileTheEngineIsNotStopped() async throws {
        let engine = EngineDouble()
        let client = engine.client()
        client.allowRelaunch()
        #expect(client.status == .idle)
        try await answer(client, engine)
        client.allowRelaunch()
        #expect(client.status == .running(HelloReply(processID: 1)))
    }

    /// One request that a new session answers.
    private func answer(_ client: EngineClient, _ engine: EngineDouble) async throws {
        async let reply = client.send(Self.stat)
        let channel = try await engine.next()
        channel.answer(try await channel.nextRequest().id, .done)
        #expect(try await reply == .done)
    }
}

extension Location {
    static let localRoot = Location(fileSystem: .local, path: .root)
}

extension EngineClient {
    /// Every status that was reported. For a closed client.
    func statuses() async -> [EngineStatus] {
        var statuses: [EngineStatus] = []
        for await update in updates {
            if case .status(let status) = update { statuses.append(status) }
        }
        return statuses
    }
}
