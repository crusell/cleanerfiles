import EngineProtocol
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_Client {
    private static let stat = Request.stat(.localRoot, followSymlinks: false)
    private static let running = EngineStatus.running(HelloReply(processID: 1))

    private let clock = ManualClock()
    private let engine = EngineDouble()
    private let client: EngineClient

    init() {
        client = engine.client(clock: clock)
    }

    @Test func nothingIsLaunchedBeforeTheFirstRequest() async throws {
        #expect(client.status == .idle)
        #expect(engine.channels.isEmpty)
        client.close()
        #expect(await client.statuses().isEmpty)
    }

    /// `next` checks that `hello` is the first request.
    @Test func allRequestsUseOneSession() async throws {
        let listing = client.list(.localRoot)
        let channel = try await engine.next()
        let request = Task { [client] in try await client.send(Self.stat) }
        channel.answer(try await channel.nextRequest().id, .list(batchCount: 0))
        channel.answer(try await channel.nextRequest().id, .done)
        for try await _ in listing {}
        #expect(try await request.value == .done)
        #expect(client.status == Self.running)
        #expect(engine.channels.count == 1)
    }

    @Test func aRequestAfterAnInterruptionMakesANewSession() async throws {
        let listing = client.list(.localRoot)
        let first = try await engine.next()
        first.interrupt()
        await #expect(throws: VFSError.connectionLost) { for try await _ in listing {} }
        #expect(client.status == .interrupted)
        #expect(engine.channels.count == 1)

        let request = Task { [client] in try await client.send(Self.stat) }
        let second = try await engine.next(processID: 2)
        second.answer(try await second.nextRequest().id, .done)
        #expect(try await request.value == .done)
        client.close()
        #expect(
            await client.statuses() == [
                .starting, Self.running, .interrupted, .starting, .running(HelloReply(processID: 2)), .idle,
            ])
    }

    /// With `channelIsFirst` false the reply fails before the channel reports its end.
    @Test(arguments: [true, false])
    func whoeverTriesAgainAtOnceGetsANewSession(channelIsFirst: Bool) async throws {
        let retry = Task { [client] in
            do {
                return try await client.send(Self.stat)
            } catch VFSError.connectionLost {
                return try await client.send(Self.stat)
            }
        }
        let first = try await engine.next()
        let message = try await first.nextRequest()
        if !channelIsFirst { first.answer(message.id, with: .failure(ChannelDouble.Broken())) }
        first.interrupt()
        let second = try await engine.next(processID: 2)
        second.answer(try await second.nextRequest().id, .done)
        #expect(try await retry.value == .done)
        client.close()
        #expect(await client.statuses().filter { $0 == .interrupted }.count == 1)
    }

    @Test func theNewSessionGetsTheLatestSettings() async throws {
        var settings = EngineSettings()
        settings.resumesInterruptedTransfers.toggle()
        let update = Task { [client, settings] in try await client.send(.updateSettings(settings)) }
        engine.expect(settings)
        let first = try await engine.next()
        first.answer(try await first.nextRequest().id, .done)
        _ = try await update.value
        first.interrupt()
        _ = client.list(.localRoot)
        _ = try await engine.next()
    }

    @Test func aLateHelloIsReportedAndTheRequestIsHeld() async throws {
        let request = Task { [client] in try await client.send(Self.stat) }
        let channel = try await engine.next(processID: nil)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(999))
        #expect(client.status == .starting)
        clock.advance(by: .milliseconds(1))
        await clock.waitForSleeper()
        #expect(client.status == .waiting)
        clock.advance(by: .seconds(11))
        #expect(client.status == .waiting)

        let hello = try #require(channel.requests.first)
        channel.answer(hello.id, .hello(HelloReply(processID: 1)))
        #expect(client.status == Self.running)
        channel.answer(try await channel.nextRequest().id, .done)
        #expect(try await request.value == .done)
    }

    @Test func helloTimesOutAfter15SecondsAndTheNextRequestTriesAgain() async throws {
        let request = Task { [client] in try await client.send(Self.stat) }
        let first = try await engine.next(processID: nil)
        _ = try await first.nextRequest()
        await clock.waitForSleeper()
        clock.advance(by: .seconds(1))
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(13_999))
        #expect(clock.sleeperCount == 1, "The limit is 15 s")
        clock.advance(by: .milliseconds(1))
        await #expect(throws: VFSError.timedOut) { try await request.value }
        #expect(client.status == .idle)
        #expect(first.calls.last == .cancel)

        // The old engine is no longer listened to.
        first.answer(try #require(first.requests.first).id, .hello(HelloReply(processID: 1)))
        first.send(.certificatePinIsStale(ConnectionID()))
        first.interrupt()
        #expect(client.status == .idle)

        _ = client.list(.localRoot)
        _ = try await engine.next(processID: 2)
        #expect(client.status == .running(HelloReply(processID: 2)))
        client.close()
        #expect(
            await client.statuses() == [
                .starting, .waiting, .idle, .starting, .running(HelloReply(processID: 2)), .idle,
            ])
    }

    @Test func aRefusedHelloFailsTheRequestsWithItsError() async throws {
        let refusal = VFSError.protocolViolation(detail: "version")
        let request = Task { [client] in try await client.send(Self.stat) }
        let channel = try await engine.next(processID: nil)
        _ = try await channel.nextRequest()
        channel.answer(try #require(channel.requests.first).id, .failure(refusal))
        await #expect(throws: refusal) { try await request.value }
        #expect(client.status == .idle)
    }

    /// The failure of `hello` can arrive before the channel reports its end. It must not hide the crash.
    @Test func aHelloThatFailsWithTheSessionIsACrash() async throws {
        _ = client.list(.localRoot)
        let channel = try await engine.next(processID: nil)
        channel.answer(try #require(channel.requests.first).id, with: .failure(ChannelDouble.Broken()))
        channel.interrupt()
        #expect(client.status == .interrupted)
    }

    @Test func aServiceThatIsNotFoundIsAVFSErrorAndTheNextRequestTriesAgain() async throws {
        engine.setMissing(true)
        let expected = VFSError.other(
            domain: "EngineClient", code: 0, message: "The background service cannot be started.")
        await #expect(throws: expected) { try await client.send(Self.stat) }
        await #expect(throws: expected) { for try await _ in client.list(.localRoot) {} }
        #expect(client.status == .idle)

        engine.setMissing(false)
        _ = client.list(.localRoot)
        _ = try await engine.next()
        #expect(client.status == Self.running)
    }

    @Test func eventsAndStatusesArriveInOrder() async throws {
        let event = EngineEvent.certificatePinIsStale(ConnectionID())
        _ = client.list(.localRoot)
        let channel = try await engine.next()
        channel.send(event)
        channel.interrupt()
        channel.send(event)
        client.close()
        var updates: [EngineUpdate] = []
        for await update in client.updates { updates.append(update) }
        #expect(
            updates == [
                .status(.starting), .status(Self.running), .event(event), .status(.interrupted), .status(.idle),
            ])
    }

    @Test func aClosedClientMakesNoSession() async throws {
        let request = Task { [client] in try await client.send(Self.stat) }
        let channel = try await engine.next()
        _ = try await channel.nextRequest()
        client.close()
        client.close()
        await #expect(throws: VFSError.cancelled) { try await request.value }
        await #expect(throws: VFSError.connectionLost) { try await client.send(Self.stat) }
        #expect(channel.calls.last == .cancel)
        #expect(engine.channels.count == 1)
        #expect(clock.sleeperCount == 0)
    }

    @Test func aReleasedClientEndsItsSessionButNotAListing() async throws {
        let engine = EngineDouble()
        var client: EngineClient? = engine.client(clock: clock)
        let listing = try #require(client?.list(.localRoot))
        let channel = try await engine.next()
        client = nil
        let request = try await channel.nextRequest()
        #expect(channel.calls.last != .cancel)
        channel.answer(request.id, .list(batchCount: 0))
        for try await _ in listing {}
        #expect(channel.calls.last == .cancel)
    }
}
