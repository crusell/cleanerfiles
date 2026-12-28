import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_Client {
    private static let hello = Hello(
        sshAuthSock: nil, supportDirectory: "/support", cacheDirectory: "/cache", settings: EngineSettings())
    private static let root = Location(fileSystem: .local, path: .root)
    private static let stat = Request.stat(root, followSymlinks: false)
    private static let list = Request.list(root, cursor: nil)

    // MARK: hello

    @Test func helloGivesTheReply() async throws {
        let (client, channel) = try ChannelDouble.connect()
        async let reply = client.hello(Self.hello)
        let message = try await channel.nextRequest()
        #expect(message.request == .hello(Self.hello))
        channel.answer(message.id, .hello(HelloReply(processID: 42)))
        #expect(try await reply == HelloReply(processID: 42))
        #expect(channel.calls == [.send(.hello(Self.hello))])
    }

    @Test func helloTimesOutAndClosesTheConnection() async throws {
        let (client, channel) = try ChannelDouble.connect(helloTimeout: .milliseconds(20))
        await #expect(throws: VFSError.timedOut) { try await client.hello(Self.hello) }

        let id = try await channel.nextRequest().id
        #expect(channel.calls == [.send(.hello(Self.hello)), .send(.cancelRequest(id)), .cancel])
        channel.answer(id, .hello(HelloReply(processID: 42)))
        await #expect(throws: VFSError.connectionLost) { try await client.send(Self.stat) }
    }

    @Test func aCancelledHelloIsNotATimeout() async throws {
        let (client, channel) = try ChannelDouble.connect()
        let task = Task { try await client.hello(Self.hello) }
        let id = try await channel.nextRequest().id
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(channel.calls == [.send(.hello(Self.hello)), .send(.cancelRequest(id))])
    }

    @Test func helloRejectsAnotherKindOfReply() async throws {
        let (client, channel) = try ChannelDouble.connect()
        async let reply = client.hello(Self.hello)
        channel.answer(try await channel.nextRequest().id, .done)
        do {
            _ = try await reply
            Issue.record("hello accepted the reply")
        } catch {
            #expect(isProtocolViolation(error))
        }
    }

    // MARK: Cancelling

    @Test func cancellingTheConsumerCancelsTheListingOnce() async throws {
        let (client, channel) = try ChannelDouble.connect()
        let (arrived, sink) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            for try await _ in client.list(Self.root) { sink.yield() }
        }
        let id = try await channel.nextRequest().id
        channel.send(.listingBatch(ListingBatch(requestID: id, entries: [])))
        _ = await arrived.first { true }
        task.cancel()
        _ = await task.result

        #expect(channel.calls == [.send(Self.list), .send(.cancelRequest(id))])
        // The engine still answers.
        channel.send(.listingBatch(ListingBatch(requestID: id, entries: [])))
        channel.answer(id, .failure(.cancelled))
        client.close()
        #expect(channel.calls.count == 3)
    }

    @Test func aStreamThatIsDroppedCancelsItsListing() async throws {
        let (client, channel) = try ChannelDouble.connect()
        do { _ = client.list(Self.root) }
        let id = try await channel.nextRequest().id
        #expect(channel.calls == [.send(Self.list), .send(.cancelRequest(id))])
    }

    @Test func aFinishedListingIsNotCancelled() async throws {
        let (client, channel) = try ChannelDouble.connect()
        for outcome in [Reply.list(batchCount: 0), .failure(.notFound(.root))] {
            let listing = client.list(Self.root)
            channel.answer(try await channel.nextRequest().id, outcome)
            _ = try? await drain(listing)
        }
        #expect(channel.calls == [.send(Self.list), .send(Self.list)])
    }

    @Test func cancellingAWaitingSendReturnsAtOnce() async throws {
        let (client, channel) = try ChannelDouble.connect()
        let task = Task { try await client.send(Self.stat) }
        let id = try await channel.nextRequest().id
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(channel.calls == [.send(Self.stat), .send(.cancelRequest(id))])
        channel.answer(id, .failure(.cancelled))
    }

    /// The cancellation handler runs before the request is registered, or while it is being sent.
    @Test(arguments: [false, true])
    func cancelRequestNeverOvertakesItsRequest(whileSending: Bool) async throws {
        let (client, channel) = try ChannelDouble.connect()
        let (start, sink) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            _ = await start.first { true }
            if !whileSending { withUnsafeCurrentTask { $0?.cancel() } }
            return try await client.send(Self.stat)
        }
        if whileSending { channel.duringNextSend { task.cancel() } }
        sink.yield()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        let id = try await channel.nextRequest().id
        #expect(channel.calls == [.send(Self.stat), .send(.cancelRequest(id))])
    }

    // MARK: Closing

    @Test func closeCancelsWhatIsRunningAndThenTheChannel() async throws {
        let (client, channel) = try ChannelDouble.connect()
        let listing = client.list(Self.root)
        let listID = try await channel.nextRequest().id
        let task = Task { try await client.send(Self.stat) }
        let statID = try await channel.nextRequest().id

        client.close()
        client.close()

        await #expect(throws: VFSError.cancelled) { try await task.value }
        await #expect(throws: VFSError.cancelled) { try await drain(listing) }
        let calls = channel.calls
        #expect(calls.prefix(2) == [.send(Self.list), .send(Self.stat)])
        #expect(calls.filter { $0 == .send(.cancelRequest(listID)) }.count == 1)
        #expect(calls.filter { $0 == .send(.cancelRequest(statID)) }.count == 1)
        #expect(calls.firstIndex(of: .cancel) == 4)

        await #expect(throws: VFSError.connectionLost) { try await client.send(Self.stat) }
        await #expect(throws: VFSError.connectionLost) { try await client.hello(Self.hello) }
        await #expect(throws: VFSError.connectionLost) { try await drain(client.list(Self.root)) }
        #expect(channel.calls.filter { $0 != .cancel }.count == 4)
    }

    /// The channel must not be cancelled between a request and its cancelRequest.
    @Test func closingWhileARequestIsBeingSentStillCancelsIt() async throws {
        let (client, channel) = try ChannelDouble.connect()
        channel.duringNextSend { client.close() }
        let listing = client.list(Self.root)
        let id = try await channel.nextRequest().id
        await #expect(throws: VFSError.cancelled) { try await drain(listing) }
        #expect(channel.calls == [.send(Self.list), .send(.cancelRequest(id)), .cancel])
    }

    @Test func releasingTheClientCancelsTheChannel() throws {
        var (client, channel): (EngineClient?, ChannelDouble) = try ChannelDouble.connect()
        #expect(client != nil)
        #expect(channel.calls.isEmpty)
        client = nil
        #expect(channel.calls == [.cancel])
    }

    @Test func aListingKeepsTheConnection() async throws {
        var (client, channel): (EngineClient?, ChannelDouble) = try ChannelDouble.connect()
        let listing = try #require(client?.list(Self.root))
        client = nil
        #expect(channel.calls == [.send(Self.list)])

        channel.answer(try await channel.nextRequest().id, .list(batchCount: 0))
        try await drain(listing)
        #expect(channel.calls == [.send(Self.list), .cancel])
    }

    // MARK: Failures

    @Test func anInterruptionFailsEverythingAndIsReportedLast() async throws {
        // The callback does not return before both failures have reached their callers.
        let bothFailed = DispatchSemaphore(value: 0)
        let interruptions = Recorder<DispatchTimeoutResult>()
        let (client, channel) = try ChannelDouble.connect(onInterruption: {
            interruptions.append(bothFailed.wait(timeout: .now() + 20))
        })
        let listing = client.list(Self.root)
        _ = try await channel.nextRequest()
        let task = Task { try await client.send(Self.stat) }
        _ = try await channel.nextRequest()

        async let interruption: Void = onDedicatedThread { channel.interrupt() }
        await #expect(throws: VFSError.connectionLost) { try await task.value }
        await #expect(throws: VFSError.connectionLost) { try await drain(listing) }
        bothFailed.signal()
        try await interruption
        #expect(interruptions.values == [.success])
        #expect(channel.calls == [.send(Self.list), .send(Self.stat)])
    }

    /// `failsInline`: the channel is dead, but the client has not been told yet.
    @Test(arguments: [false, true])
    func aDeadConnectionFailsEachRequest(failsInline: Bool) async throws {
        let (client, channel) = try ChannelDouble.connect(failsInline: failsInline)
        if !failsInline { channel.interrupt() }

        await #expect(throws: VFSError.connectionLost) { try await client.send(Self.stat) }
        await #expect(throws: VFSError.connectionLost) { try await client.hello(Self.hello) }
        await #expect(throws: VFSError.connectionLost) { try await drain(client.list(Self.root)) }
        #expect(
            channel.calls == (failsInline ? [.send(Self.stat), .send(.hello(Self.hello)), .send(Self.list)] : []))
    }

    @Test func aFailureReplyIsThrownAsItIs() async throws {
        let failure = VFSError.permissionDenied(.root)
        #expect(try await errorOfSend(.success(.failure(failure))) as? VFSError == failure)
        #expect(try await errorOfSend(.failure(failure)) as? VFSError == failure)
    }

    @Test func anUnreadableReplyIsAProtocolViolationThatDoesNotQuoteIt() async throws {
        let decoding = DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "secret"))
        for error: any Error in [decoding, ProtocolVersionMismatch(expected: 1, received: 2)] {
            let thrown = try await errorOfSend(.failure(error))
            #expect(isProtocolViolation(thrown))
            #expect(!String(describing: thrown).contains("secret"))
        }
    }

    @Test func anyOtherErrorIsALostConnection() async throws {
        #expect(try await errorOfSend(.failure(ChannelDouble.Broken())) as? VFSError == .connectionLost)
    }

    @Test func aListingFailsWithTheErrorOfItsReply() async throws {
        let (client, channel) = try ChannelDouble.connect()
        let failed = client.list(Self.root)
        channel.answer(try await channel.nextRequest().id, .failure(.notFound(.root)))
        await #expect(throws: VFSError.notFound(.root)) { try await drain(failed) }

        let wrong = client.list(Self.root)
        channel.answer(try await channel.nextRequest().id, .done)
        do {
            try await drain(wrong)
            Issue.record("The listing accepted the reply")
        } catch {
            #expect(isProtocolViolation(error))
        }
    }

    // MARK: Helpers

    private func errorOfSend(_ result: Result<Reply, any Error>) async throws -> (any Error)? {
        let (client, channel) = try ChannelDouble.connect()
        let task = Task { try await client.send(Self.stat) }
        channel.answer(try await channel.nextRequest().id, with: result)
        do {
            _ = try await task.value
            return nil
        } catch {
            return error
        }
    }

    private func drain(_ listing: AsyncThrowingStream<[Entry], any Error>) async throws {
        for try await _ in listing {}
    }

    private func isProtocolViolation(_ error: (any Error)?) -> Bool {
        if case .protocolViolation? = error as? VFSError { true } else { false }
    }
}
