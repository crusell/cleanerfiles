import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_ClientSession {
    private static let stat = Request.stat(.localRoot, followSymlinks: false)
    private static let list = Request.list(.localRoot, cursor: nil)

    // MARK: hello

    @Test(arguments: [
        (Reply.hello(HelloReply(processID: 42)), Result<HelloReply, VFSError>.success(HelloReply(processID: 42))),
        (.done, .failure(.wrongReply)),
        (.failure(.readOnly), .failure(.readOnly)),
    ])
    func helloReportsItsReply(_ reply: Reply, _ expected: Result<HelloReply, VFSError>) async throws {
        let (session, channel) = try ChannelDouble.connect()
        let results = Recorder<Result<HelloReply, VFSError>>()
        session.hello(EngineDouble.hello) { results.append($0) }
        let message = try await channel.nextRequest()
        #expect(message.request == .hello(EngineDouble.hello))
        channel.answer(message.id, reply)
        #expect(results.values == [expected])
        #expect(channel.calls == [.send(.hello(EngineDouble.hello))])
    }

    @Test func helloIsSentBeforeALaterRequest() async throws {
        let (session, channel) = try ChannelDouble.connect()
        session.hello(EngineDouble.hello) { _ in }
        _ = session.list(.localRoot)
        #expect(channel.calls.prefix(2) == [.send(.hello(EngineDouble.hello)), .send(Self.list)])
    }

    // MARK: Cancelling

    @Test func cancellingTheConsumerCancelsTheListingOnce() async throws {
        let (session, channel) = try ChannelDouble.connect()
        let (arrived, sink) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            for try await _ in session.list(.localRoot) { sink.yield() }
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
        session.close()
        #expect(channel.calls.count == 3)
    }

    @Test func aStreamThatIsDroppedCancelsItsListing() async throws {
        let (session, channel) = try ChannelDouble.connect()
        do { _ = session.list(.localRoot) }
        let id = try await channel.nextRequest().id
        #expect(channel.calls == [.send(Self.list), .send(.cancelRequest(id))])
    }

    @Test func aFinishedListingIsNotCancelled() async throws {
        let (session, channel) = try ChannelDouble.connect()
        for outcome in [Reply.list(batchCount: 0), .failure(.notFound(.root))] {
            let listing = session.list(.localRoot)
            channel.answer(try await channel.nextRequest().id, outcome)
            _ = try? await drain(listing)
        }
        #expect(channel.calls == [.send(Self.list), .send(Self.list)])
    }

    @Test func cancellingAWaitingSendReturnsAtOnce() async throws {
        let (session, channel) = try ChannelDouble.connect()
        let task = Task { try await session.send(Self.stat) }
        let id = try await channel.nextRequest().id
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(channel.calls == [.send(Self.stat), .send(.cancelRequest(id))])
        channel.answer(id, .failure(.cancelled))
    }

    /// The cancellation handler runs before the request is registered, or while it is being sent.
    @Test(arguments: [false, true])
    func cancelRequestNeverOvertakesItsRequest(whileSending: Bool) async throws {
        let (session, channel) = try ChannelDouble.connect()
        let (start, sink) = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            _ = await start.first { true }
            if !whileSending { withUnsafeCurrentTask { $0?.cancel() } }
            return try await session.send(Self.stat)
        }
        if whileSending { channel.duringNextSend { task.cancel() } }
        sink.yield()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        let id = try await channel.nextRequest().id
        #expect(channel.calls == [.send(Self.stat), .send(.cancelRequest(id))])
    }

    // MARK: Closing

    @Test func closeCancelsWhatIsRunningAndThenTheChannel() async throws {
        let (session, channel) = try ChannelDouble.connect()
        let listing = session.list(.localRoot)
        let listID = try await channel.nextRequest().id
        let task = Task { try await session.send(Self.stat) }
        let statID = try await channel.nextRequest().id

        session.close()
        session.close()

        await #expect(throws: VFSError.cancelled) { try await task.value }
        await #expect(throws: VFSError.cancelled) { try await drain(listing) }
        let calls = channel.calls
        #expect(calls.prefix(2) == [.send(Self.list), .send(Self.stat)])
        #expect(calls.filter { $0 == .send(.cancelRequest(listID)) }.count == 1)
        #expect(calls.filter { $0 == .send(.cancelRequest(statID)) }.count == 1)
        #expect(calls.firstIndex(of: .cancel) == 4)

        await #expect(throws: VFSError.connectionLost) { try await session.send(Self.stat) }
        await #expect(throws: VFSError.connectionLost) { try await drain(session.list(.localRoot)) }
        #expect(channel.calls.filter { $0 != .cancel }.count == 4)
    }

    @Test func closeCanFailWhatIsRunningWithAnotherError() async throws {
        let (session, channel) = try ChannelDouble.connect()
        let listing = session.list(.localRoot)
        _ = try await channel.nextRequest()
        session.close(failingWith: .timedOut)
        await #expect(throws: VFSError.timedOut) { try await drain(listing) }
    }

    /// The channel must not be cancelled between a request and its cancelRequest.
    @Test func closingWhileARequestIsBeingSentStillCancelsIt() async throws {
        let (session, channel) = try ChannelDouble.connect()
        channel.duringNextSend { session.close() }
        let listing = session.list(.localRoot)
        let id = try await channel.nextRequest().id
        await #expect(throws: VFSError.cancelled) { try await drain(listing) }
        #expect(channel.calls == [.send(Self.list), .send(.cancelRequest(id)), .cancel])
    }

    @Test func releasingTheSessionCancelsTheChannel() throws {
        var (session, channel): (ClientSession?, ChannelDouble) = try ChannelDouble.connect()
        #expect(session != nil)
        #expect(channel.calls.isEmpty)
        session = nil
        #expect(channel.calls == [.cancel])
    }

    @Test func aListingKeepsTheSession() async throws {
        var (session, channel): (ClientSession?, ChannelDouble) = try ChannelDouble.connect()
        let listing = try #require(session?.list(.localRoot))
        session = nil
        #expect(channel.calls == [.send(Self.list)])

        channel.answer(try await channel.nextRequest().id, .list(batchCount: 0))
        try await drain(listing)
        #expect(channel.calls == [.send(Self.list), .cancel])
    }

    // MARK: Failures

    @Test func anInterruptionIsReportedOnceAndThenFailsEverything() async throws {
        let failed = Recorder<String>()
        let failedBefore = Recorder<[String]>()
        let (session, channel) = try ChannelDouble.connect(onInterruption: {
            usleep(100_000)  // time for a failure that comes too early
            failedBefore.append(failed.values)
        })
        let listing = Task {
            defer { failed.append("list") }
            try await drain(session.list(.localRoot))
        }
        _ = try await channel.nextRequest()
        let task = Task {
            defer { failed.append("stat") }
            return try await session.send(Self.stat)
        }
        _ = try await channel.nextRequest()

        try await onDedicatedThread {
            channel.interrupt()
            channel.interrupt()
        }
        await #expect(throws: VFSError.connectionLost) { try await task.value }
        await #expect(throws: VFSError.connectionLost) { try await listing.value }
        #expect(failedBefore.values == [[]])
        #expect(channel.calls == [.send(Self.list), .send(Self.stat)])
    }

    @Test func closingIsNoInterruption() async throws {
        let interruptions = Recorder<Void>()
        let (session, channel) = try ChannelDouble.connect(onInterruption: { interruptions.append(()) })
        let task = Task { try await session.send(Self.stat) }
        let message = try await channel.nextRequest()
        session.close()
        channel.answer(message.id, with: .failure(ChannelDouble.Broken()))
        channel.interrupt()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(interruptions.values.isEmpty)
    }

    /// `failsInline`: the channel is dead, and the session learns it from the first request.
    @Test(arguments: [false, true])
    func aDeadConnectionFailsEachRequest(failsInline: Bool) async throws {
        let (session, channel) = try ChannelDouble.connect(failsInline: failsInline)
        if !failsInline { channel.interrupt() }

        await #expect(throws: VFSError.connectionLost) { try await session.send(Self.stat) }
        await #expect(throws: VFSError.connectionLost) { try await drain(session.list(.localRoot)) }
        #expect(channel.calls == (failsInline ? [.send(Self.stat)] : []))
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
        let (session, channel) = try ChannelDouble.connect()
        let failed = session.list(.localRoot)
        channel.answer(try await channel.nextRequest().id, .failure(.notFound(.root)))
        await #expect(throws: VFSError.notFound(.root)) { try await drain(failed) }

        let wrong = session.list(.localRoot)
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
        let (session, channel) = try ChannelDouble.connect()
        let task = Task { try await session.send(Self.stat) }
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
