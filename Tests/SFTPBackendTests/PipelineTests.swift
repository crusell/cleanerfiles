import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_SFTP_Pipeline {
    // MARK: Handshake

    @Test func theHandshakeSendsVersion3AndReturnsWhatTheServerSays() async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let pipeline = SFTPPipeline(channel: channel, clock: ManualClock())
        let handshake = Task { try await pipeline.handshake() }
        #expect(try await channel.waitForRequests(1) == [.initialize(version: 3, extensions: [])])
        let extensions = [SFTPExtensionPair(name: bytes("name"), value: bytes("1"))]
        // Which version is right is not for the pipeline to say.
        channel.send(.version(version: 4, extensions: extensions))
        let reply = try await handshake.valueInTime
        #expect(reply.version == 4)
        #expect(reply.extensions == extensions)
    }

    @Test func endOfFileBeforeVersionMeansThatThereIsNoSFTP() async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        let pipeline = SFTPPipeline(channel: channel, clock: ManualClock())
        let handshake = Task { try await pipeline.handshake() }
        try await channel.waitForRequests(1)
        channel.end()
        await expect(noSFTP) { try await handshake.valueInTime }
        try await expectEnded(pipeline, channel, with: noSFTP)
    }

    /// A server without SFTP closes its input first.
    @Test func aFailedWriteBeforeVersionDecidesNothing() async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        channel.failWrites(.connectionLost)
        let clock = ManualClock()
        let pipeline = SFTPPipeline(channel: channel, clock: clock)
        let handshake = Task { try await pipeline.handshake() }
        // The clock of INIT starts with its write, and still runs after the write has failed.
        try await waitForTimer(clock, channel)
        channel.end()
        await expect(noSFTP) { try await handshake.valueInTime }
        try await expectEnded(pipeline, channel, with: noSFTP)
    }

    @Test(arguments: [false, true]) func aServerThatDoesNotSayItsVersionTimesOut(writeFails: Bool) async throws {
        let channel = ScriptedChannel(answersHandshake: false)
        if writeFails { channel.failWrites(.connectionLost) }
        let clock = ManualClock()
        let pipeline = SFTPPipeline(channel: channel, clock: clock)
        let handshake = Task { try await pipeline.handshake() }
        try await waitForTimer(clock, channel)
        clock.advance(by: .seconds(30))
        await expect(.timedOut) { try await handshake.valueInTime }
        try await expectEnded(pipeline, channel, with: .timedOut)
    }

    // MARK: Matching

    @Test(arguments: [(0..<50).reversed(), (0..<50).map { $0 * 37 % 50 }])
    func repliesInAnyOrderReachTheirCallers(_ order: [Int]) async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<50 { calls.append(await session.lstat(number)) }
        try await session.channel.waitForRequests(51)
        for number in order { session.channel.send(answer(calls[number].id, number)) }
        for number in 0..<50 { #expect(try await calls[number].size == number) }
        #expect(await session.pipeline.load == (0, 0, 0, 0))
    }

    @Test func aStatusIsReturnedAndNotThrown() async throws {
        let session = try await Session()
        let call = await session.lstat(1)
        let status = SFTPReply.status(id: call.id, code: .permissionDenied, text: nil)
        try await session.channel.waitForRequests(2)
        session.channel.send(status)
        #expect(try await call.task.valueInTime == status)
        try await session.expectUsable()
    }

    @Test func severalRepliesInOneChunkAndOneReplyInSeveral() async throws {
        let session = try await Session()
        let calls = [await session.lstat(1), await session.lstat(2), await session.lstat(3)]
        try await session.channel.waitForRequests(4)
        let last = answer(calls[2].id, 3).encoded()
        session.channel.send(
            bytes: answer(calls[0].id, 1).encoded() + answer(calls[1].id, 2).encoded() + last.prefix(3))
        #expect(try await calls[0].size == 1)
        #expect(try await calls[1].size == 2)
        for byte in last.dropFirst(3) { session.channel.send(bytes: Data([byte])) }
        #expect(try await calls[2].size == 3)
        try await session.expectUsable()
    }

    @Test func idsWrapAndSkipThoseInUse() async throws {
        let session = try await Session()
        await session.pipeline.useNextID(.max)
        let calls = [await session.lstat(1), await session.lstat(2), await session.lstat(3)]
        #expect(calls.map(\.id) == [.max, 0, 1])
        // As after 4 billion requests, the first three of which are still in use.
        await session.pipeline.useNextID(.max)
        let next = await session.lstat(4)
        #expect(next.id == 2)
        try await session.channel.waitForRequests(5)
        for (index, call) in (calls + [next]).enumerated() { session.channel.send(answer(call.id, index + 1)) }
        for (index, call) in (calls + [next]).enumerated() { #expect(try await call.size == index + 1) }
    }

    // MARK: Window

    @Test func noMoreThan64RequestsAreOutstanding() async throws {
        let session = try await Session()
        let tasks = (0..<200).map { number in
            Task { try await session.pipeline.request { .lstat(id: $0, path: bytes("\(number)")) } }
        }
        try await waitUntil { await session.pipeline.load.waiting + session.pipeline.load.outstanding == 200 }
        #expect(await session.pipeline.load == (136, 64, 0, 0))

        for index in 0..<200 {
            // One more arrives for every reply.
            let requests = try await session.channel.waitForRequests(1 + min(200, 64 + index))
            guard case .lstat(let id, let path) = requests[1 + index] else {
                Issue.record("Not a request of this test")
                return
            }
            session.channel.send(answer(id, try #require(Int(String(decoding: path, as: UTF8.self)))))
        }
        for (number, task) in tasks.enumerated() {
            #expect(try await Call(id: 0, task: task).size == number)
        }
        // Ids are given in the order of the calls.
        #expect(session.channel.requests.dropFirst().map(\.id) == Array(0..<200))
        #expect(session.channel.peakRequests == 64)
        #expect(await session.pipeline.load == (0, 0, 0, 0))
    }

    /// The figure is without the calls that were cancelled after they were sent.
    @Test(arguments: [false, true]) func noMoreThan8MiBAreOutstanding(writes: Bool) async throws {
        let session = try await Session()
        let size = 256 << 10
        let content = Data(count: size)
        let tasks = (0..<40).map { number in
            Task {
                try await session.pipeline.request {
                    writes
                        ? .write(id: $0, handle: [1], offset: UInt64(number), data: content)
                        : .read(id: $0, handle: [1], offset: UInt64(number), length: UInt32(size))
                }
            }
        }
        try await waitUntil { await session.pipeline.load.waiting + session.pipeline.load.outstanding == 40 }
        #expect(await session.pipeline.load == (8, 32, 8 << 20, 0))

        for index in 0..<40 {
            let requests = try await session.channel.waitForRequests(1 + min(40, 32 + index))
            switch requests[1 + index] {
            case .read(let id, _, let offset, _), .write(let id, _, let offset, _):
                session.channel.send(answer(id, Int(offset)))
            default: Issue.record("Not a request of this test")
            }
        }
        for (number, task) in tasks.enumerated() {
            #expect(try await Call(id: 0, task: task).size == number)
        }
        #expect(session.channel.requests.dropFirst().map(\.id) == Array(0..<40))
        #expect(session.channel.peakPayload == 8 << 20)
        #expect(await session.pipeline.load == (0, 0, 0, 0))
    }

    @Test func aSmallRequestDoesNotOvertakeALargeOne() async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<33 { calls.append(await session.read(number)) }
        calls.append(await session.lstat(33))
        #expect(await session.pipeline.load == (2, 32, 8 << 20, 0))
        try await session.channel.waitForRequests(33)
        session.channel.send(answer(calls[5].id, 5))
        try await session.channel.waitForRequests(35)
        #expect(await session.pipeline.load == (0, 33, 8 << 20, 0))
    }

    // MARK: Time-outs

    @Test func aRequestWithoutAReplyTimesOutAfter30Seconds() async throws {
        let session = try await Session()
        let call = await session.lstat(1)
        try await session.channel.waitForRequests(2)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30) - .milliseconds(1))
        #expect(session.clock.sleeperCount == 1)
        #expect(await session.pipeline.load == (0, 1, 0, 0))
        session.clock.advance(by: .milliseconds(1))
        await expect(.timedOut) { try await call.task.valueInTime }
        try await session.expectEnded(with: .timedOut)
    }

    @Test func noTimerRunsWhenNothingIsOnTheChannel() async throws {
        let session = try await Session()
        let call = await session.lstat(1)
        try await session.channel.waitForRequests(2)
        try await waitForTimer(session.clock, session.channel)
        session.channel.send(answer(call.id, 1))
        #expect(try await call.size == 1)
        try await waitUntil { session.clock.sleeperCount == 0 }
        session.clock.advance(by: .seconds(3600))
        try await session.expectUsable()
    }

    /// Of the window: 32 READs, for which 60 s are allowed, fill it.
    @Test func waitingForTheWindowDoesNotCount() async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<33 { calls.append(await session.read(number)) }
        calls.append(await session.lstat(33))
        try await session.channel.waitForRequests(33)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(50))
        #expect(await session.pipeline.load == (2, 32, 8 << 20, 0))
        for number in 0..<34 {
            // The first reply makes room for both that wait.
            try await session.channel.waitForRequests(number == 0 ? 33 : 35)
            session.channel.send(answer(calls[number].id, number))
            #expect(try await calls[number].size == number)
        }
        try await session.expectUsable()
    }

    @Test func aBlockedWriteTimesOut() async throws {
        let session = try await Session()
        session.channel.blockWrites()
        let call = await session.lstat(1)
        try await session.channel.waitForBlockedWrite()
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30))
        await expect(.timedOut) { try await call.task.valueInTime }
        try await session.expectEnded(with: .timedOut)
        #expect(session.channel.requests.count == 1)
    }

    /// The reply came before the whole packet was taken, and the server takes no more.
    @Test func aBlockedWriteTimesOutAlsoAfterItsReply() async throws {
        let session = try await Session()
        session.channel.blockWrites()
        let answered = await session.lstat(1)
        try await session.channel.waitForBlockedWrite()
        let queued = await session.lstat(2)
        session.channel.send(answer(answered.id, 1))
        #expect(try await answered.size == 1)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30))
        try await waitForTimer(session.clock, session.channel)
        #expect(await session.pipeline.load == (0, 1, 0, 0))
        session.clock.advance(by: .seconds(30))
        await expect(.timedOut) { try await queued.task.valueInTime }
        try await session.expectEnded(with: .timedOut)
    }

    @Test func aControlRequestWaitsAsLongAsBytesArrive() async throws {
        let session = try await Session()
        var reads: [Call] = []
        for number in 0..<10 { reads.append(await session.read(number)) }
        let control = await session.lstat(10)
        try await session.channel.waitForRequests(12)
        for (number, call) in reads.enumerated() {
            try await waitForTimer(session.clock, session.channel)
            session.clock.advance(by: .seconds(25))
            session.channel.send(answer(call.id, number))
            #expect(try await call.size == number)
        }
        // A part of a packet is progress too. The reply before it, in the same chunk, shows that it was read.
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(25))
        let last = await session.lstat(11)
        try await session.channel.waitForRequests(13)
        session.channel.send(bytes: answer(last.id, 11).encoded() + answer(control.id, 10).encoded().prefix(5))
        #expect(try await last.size == 11)

        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30) - .milliseconds(1))
        try await waitForTimer(session.clock, session.channel)
        #expect(await session.pipeline.load == (0, 1, 0, 0))
        session.clock.advance(by: .milliseconds(1))
        await expect(.timedOut) { try await control.task.valueInTime }
        try await session.expectEnded(with: .timedOut)
    }

    @Test func dataTimesOut60SecondsAfterTheLastMovement() async throws {
        let session = try await Session()
        let read = await session.read(1)
        try await session.channel.waitForRequests(2)
        session.channel.blockWrites()
        let first = await session.write(2)
        try await session.channel.waitForBlockedWrite()
        let second = await session.write(3)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(40))
        // The first write completes now, 40 s after the READ. The second does not.
        session.channel.blockWrites(after: 1)
        try await session.channel.waitForRequests(3)
        try await session.channel.waitForBlockedWrite()

        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(60) - .milliseconds(1))
        try await waitForTimer(session.clock, session.channel)
        #expect(await session.pipeline.load == (0, 3, 3 * 256 << 10, 0))
        session.clock.advance(by: .milliseconds(1))
        for call in [read, first, second] { await expect(.timedOut) { try await call.task.valueInTime } }
        try await session.expectEnded(with: .timedOut)
    }

    // MARK: Cancellation

    @Test func aCancelledTaskSendsNothing() async throws {
        let session = try await Session()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await session.pipeline.request { .lstat(id: $0, path: []) }
        }
        await expect(.cancelled) { try await task.valueInTime }
        try await session.expectUsable()
        #expect(session.channel.requests.count == 2)
    }

    @Test func cancellationWhileWaiting() async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<66 { calls.append(await session.lstat(number)) }
        calls[64].task.cancel()
        await expect(.cancelled) { try await calls[64].task.valueInTime }
        #expect(await session.pipeline.load == (1, 64, 0, 0))
        try await session.channel.waitForRequests(65)
        for number in 0..<64 { session.channel.send(answer(calls[number].id, number)) }
        try await session.channel.waitForRequests(66)
        session.channel.send(answer(calls[65].id, 65))
        #expect(try await calls[65].size == 65)
        #expect(!session.channel.requests.contains { $0.id == calls[64].id })
        try await session.expectUsable()
    }

    @Test func cancellationWhileQueued() async throws {
        let session = try await Session()
        session.channel.blockWrites()
        let first = await session.lstat(1)
        try await session.channel.waitForBlockedWrite()
        let queued = await session.lstat(2)
        let last = await session.lstat(3)
        queued.task.cancel()
        await expect(.cancelled) { try await queued.task.valueInTime }
        #expect(await session.pipeline.load == (0, 2, 0, 0))
        session.channel.unblockWrites()
        let requests = try await session.channel.waitForRequests(3)
        #expect(requests.dropFirst().map(\.id) == [first.id, last.id])
        session.channel.send(answer(first.id, 1))
        session.channel.send(answer(last.id, 3))
        #expect(try await first.size == 1)
        #expect(try await last.size == 3)
        try await session.expectUsable()
    }

    @Test func cancellationAfterTheWriteFreesTheSlot() async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<65 { calls.append(await session.lstat(number)) }
        try await session.channel.waitForRequests(65)
        calls[0].task.cancel()
        await expect(.cancelled) { try await calls[0].task.valueInTime }
        #expect(await session.pipeline.load == (0, 64, 0, 1))
        try await session.channel.waitForRequests(66)
        for number in 0..<65 { session.channel.send(answer(calls[number].id, number)) }
        for number in 1..<65 { #expect(try await calls[number].size == number) }
        try await session.expectUsable()
    }

    /// `write` must not run in the task of the caller, or the cancellation would end the channel.
    @Test func cancellationDuringTheWriteDoesNotEndTheChannel() async throws {
        let session = try await Session()
        session.channel.blockWrites()
        let call = await session.lstat(1)
        try await session.channel.waitForBlockedWrite()
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        #expect(await session.pipeline.load == (0, 0, 0, 1))
        #expect(!session.channel.hasEnded)
        session.channel.unblockWrites()
        try await session.channel.waitForRequests(2)
        session.channel.send(answer(call.id, 1))
        try await session.expectUsable()
    }

    @Test func aCancelledRequestThatIsNeverAnsweredTimesOut() async throws {
        let session = try await Session()
        let call = await session.lstat(1)
        try await session.channel.waitForRequests(2)
        try await waitForTimer(session.clock, session.channel)
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        session.clock.advance(by: .seconds(30))
        try await session.expectEnded(with: .timedOut)
    }

    // MARK: Handles that nobody waits for

    @Test(arguments: [false, true]) func aLateHandleIsClosed(ofDirectory: Bool) async throws {
        let session = try await Session()
        let call = ofDirectory ? await session.opendir(1) : await session.open(1)
        try await session.channel.waitForRequests(2)
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        session.channel.send(.handle(id: call.id, handle: [7, 8]))
        let close = try await session.channel.waitForRequests(3)[2]
        let id = try #require(close.id)
        #expect(close == .close(id: id, handle: [7, 8]))
        #expect(id != call.id)
        #expect(await session.pipeline.load == (0, 0, 0, 1))
        session.channel.send(.status(id: id, code: .failure, text: nil))
        try await session.expectUsable()
        #expect(session.channel.requests.count == 4)
    }

    /// Or a server that does so could keep the session busy for ever.
    @Test func aHandleInReplyToACloseIsNotClosed() async throws {
        let session = try await Session()
        let call = await session.open(1)
        try await session.channel.waitForRequests(2)
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        session.channel.send(.handle(id: call.id, handle: [7]))
        let close = try await session.channel.waitForRequests(3)[2]
        session.channel.send(.handle(id: try #require(close.id), handle: [8]))
        try await session.expectUsable()
        #expect(session.channel.requests.count == 4)
    }

    @Test func aCloseOfOursThatIsNeverAnsweredTimesOut() async throws {
        let session = try await Session()
        let call = await session.open(1)
        try await session.channel.waitForRequests(2)
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        session.channel.send(.handle(id: call.id, handle: [7]))
        try await session.channel.waitForRequests(3)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30))
        try await session.expectEnded(with: .timedOut)
    }

    @Test func noRequestIsSentWhile64RepliesAreDiscarded() async throws {
        let session = try await Session()
        var opens: [Call] = []
        for number in 0..<64 { opens.append(await session.open(number)) }
        try await session.channel.waitForRequests(65)
        for call in opens { call.task.cancel() }
        for call in opens { await expect(.cancelled) { try await call.task.valueInTime } }
        #expect(await session.pipeline.load == (0, 0, 0, 64))

        let waiting = await session.lstat(1)
        #expect(await session.pipeline.load == (1, 0, 0, 64))
        for (index, call) in opens.enumerated() {
            session.channel.send(.handle(id: call.id, handle: [UInt8(index)]))
            let close = try await session.channel.waitForRequests(66 + index)[65 + index]
            #expect(close == .close(id: try #require(close.id), handle: [UInt8(index)]))
            #expect(await session.pipeline.load == (1, 0, 0, 64))
        }
        let closes = session.channel.requests.dropFirst(65).compactMap(\.id)
        session.channel.send(.status(id: closes[0], code: .ok, text: nil))
        #expect(try await session.channel.waitForRequests(130)[129].id == waiting.id)
        #expect(await session.pipeline.load == (0, 1, 0, 63))
        for id in closes.dropFirst() { session.channel.send(.status(id: id, code: .ok, text: nil)) }
        session.channel.send(answer(waiting.id, 1))
        #expect(try await waiting.size == 1)
        try await session.expectUsable()
    }

    /// A window that is cancelled when 63 replies are already discarded comes on top of them.
    @Test func noMoreThan127RepliesAreDiscarded() async throws {
        let session = try await Session()
        var cancelled: [Call] = []
        for count in [63, 64] {
            var calls: [Call] = []
            for number in 0..<count { calls.append(await session.lstat(number)) }
            try await session.channel.waitForRequests(1 + cancelled.count + count)
            for call in calls { call.task.cancel() }
            for call in calls { await expect(.cancelled) { try await call.task.valueInTime } }
            cancelled += calls
        }
        let waiting = await session.lstat(1)
        #expect(await session.pipeline.load == (1, 0, 0, 127))
        for call in cancelled[..<63] { session.channel.send(answer(call.id, 0)) }
        try await waitUntil { await session.pipeline.load.discarded == 64 }
        #expect(await session.pipeline.load == (1, 0, 0, 64))
        session.channel.send(answer(cancelled[63].id, 0))
        #expect(try await session.channel.waitForRequests(129)[128].id == waiting.id)
        for call in cancelled[64...] { session.channel.send(answer(call.id, 0)) }
        session.channel.send(answer(waiting.id, 1))
        #expect(try await waiting.size == 1)
        try await session.expectUsable()
    }

    /// The caller then has to close the handle, so nothing else may.
    @Test func aReplyBeforeTheCancellationIsReturned() async throws {
        let session = try await Session()
        let call = await session.open(1)
        try await session.channel.waitForRequests(2)
        let handle = SFTPReply.handle(id: call.id, handle: [7])
        session.channel.send(handle)
        try await waitUntil { await session.pipeline.load == (0, 0, 0, 0) }
        call.task.cancel()
        #expect(try await call.task.valueInTime == handle)
        try await session.expectUsable()
        #expect(session.channel.requests.count == 3)
    }

    @Test(arguments: [false, true]) func noCloseIsSentAfterAFailure(handleFirst: Bool) async throws {
        let session = try await Session()
        let call = await session.open(1)
        try await session.channel.waitForRequests(2)
        call.task.cancel()
        await expect(.cancelled) { try await call.task.valueInTime }
        let handle = SFTPReply.handle(id: call.id, handle: [7]).encoded()
        let unknown = answer(1000, 0).encoded()
        session.channel.send(bytes: handleFirst ? handle + unknown : unknown + handle)
        try await session.channel.waitForEnd()
        await session.pipeline.close()
        #expect(session.channel.requests.count == 2)
    }

    /// Nobody waits for a late reply any more, so `ssh` gets no time to deliver one.
    @Test(arguments: [false, true]) func closingWithUnansweredRequestsEndsTheChannelAtOnce(isAnswered: Bool)
        async throws
    {
        let session = try await Session()
        let call = await session.lstat(1)
        try await session.channel.waitForRequests(2)
        if isAnswered {
            session.channel.send(answer(call.id, 1))
            #expect(try await call.size == 1)
        }
        await session.pipeline.close()
        #expect(session.channel.closeCount == 1)
        #expect(session.channel.wasCancelled == !isAnswered)
        if !isAnswered { await expect(.connectionLost) { try await call.task.valueInTime } }
    }

    // MARK: Requests that are started now and waited for later

    @Test(arguments: [false, true]) func startedRequestsAreSentInTheirOrder(withPayload: Bool) async throws {
        let session = try await Session()
        let size: UInt32 = withPayload ? 256 << 10 : 0
        let window = withPayload ? 32 : 64
        let replies = await session.start(200) { id, number in
            .read(id: id, handle: [1], offset: UInt64(number), length: size)
        }
        #expect(await session.pipeline.load == (200 - window, window, window * Int(size), 0))
        for index in 0..<200 {
            // One more arrives for every reply.
            let requests = try await session.channel.waitForRequests(1 + min(200, window + index))
            guard case .read(let id, _, let offset, _) = requests[1 + index] else {
                Issue.record("Not a request of this test")
                return
            }
            #expect(offset == UInt64(index))
            session.channel.send(answer(id, index))
        }
        for (number, reply) in replies.enumerated() { #expect(try await reply.size == number) }
        #expect(session.channel.peakRequests == window)
        #expect(session.channel.peakPayload == window * Int(size))
        #expect(await session.pipeline.load == (0, 0, 0, 0))
    }

    /// Unlike `request`, whose reply nobody else could want.
    @Test func aCancelledWaitLeavesAStartedRequestAlone() async throws {
        let session = try await Session()
        let reply = await session.start(1) { id, _ in .opendir(id: id, path: []) }[0]
        let id = try #require(try await session.channel.waitForRequests(2)[1].id)
        let waiter = Task { try await reply.value() }
        try await waitUntil { reply.waiterCount == 1 }
        waiter.cancel()
        await expect(.cancelled) { try await waiter.valueInTime }
        #expect(await session.pipeline.load == (0, 1, 0, 0))

        let second = Task { try await reply.value() }
        try await waitUntil { reply.waiterCount == 1 }
        let handle = SFTPReply.handle(id: id, handle: [7])
        session.channel.send(handle)
        #expect(try await second.valueInTime == handle)
        #expect(try await reply.valueInTime == handle)
        // The handle was not closed here.
        try await session.expectUsable()
        #expect(session.channel.requests.count == 3)
    }

    @Test func aReplyThatCameFirstIsKept() async throws {
        let session = try await Session()
        let reply = await session.start(1) { id, _ in .lstat(id: id, path: []) }[0]
        let id = try #require(try await session.channel.waitForRequests(2)[1].id)
        session.channel.send(answer(id, 5))
        try await waitUntil { await session.pipeline.load == (0, 0, 0, 0) }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await reply.value()
        }
        await expect(.cancelled) { try await cancelled.valueInTime }
        for _ in 0..<2 { #expect(try await reply.size == 5) }
    }

    @Test func oneOfThreeWaitersIsCancelled() async throws {
        let session = try await Session()
        let reply = await session.start(1) { id, _ in .lstat(id: id, path: []) }[0]
        let id = try #require(try await session.channel.waitForRequests(2)[1].id)
        let waiters = (0..<3).map { _ in Task { try await reply.value() } }
        try await waitUntil { reply.waiterCount == 3 }
        waiters[1].cancel()
        await expect(.cancelled) { try await waiters[1].valueInTime }
        #expect(reply.waiterCount == 2)
        session.channel.send(answer(id, 1))
        #expect(try await waiters[0].valueInTime == answer(id, 1))
        #expect(try await waiters[2].valueInTime == answer(id, 1))
    }

    @Test func startIgnoresTheCancellationOfItsCaller() async throws {
        let session = try await Session()
        let reply = SFTPPendingReply()
        await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await session.pipeline.start(reply) { .lstat(id: $0, path: []) }
        }.value
        let id = try #require(try await session.channel.waitForRequests(2)[1].id)
        session.channel.send(answer(id, 1))
        #expect(try await reply.size == 1)
    }

    /// Three writes are taken, the fourth is held up, 28 are in the window and 8 wait for it.
    @Test func withdrawingLeavesWhatTheChannelHas() async throws {
        let session = try await Session()
        session.channel.blockWrites(after: 3)
        let content = Data(count: 256 << 10)
        let replies = await session.start(40) { id, number in
            .write(id: id, handle: [1], offset: UInt64(number), data: content)
        }
        let behind = await session.lstat(40)
        try await session.channel.waitForBlockedWrite()
        #expect(await session.pipeline.load == (9, 32, 8 << 20, 0))
        await session.pipeline.withdraw(replies)
        #expect(await session.pipeline.load == (0, 5, 4 * 256 << 10, 0))
        for reply in replies[4...] { await expect(.cancelled) { try await reply.valueInTime } }

        session.channel.unblockWrites()
        let requests = try await session.channel.waitForRequests(6).dropFirst()
        let offsets = requests.prefix(4).map { request -> UInt64? in
            guard case .write(_, _, let offset, _) = request else { return nil }
            return offset
        }
        #expect(offsets == [0, 1, 2, 3])
        #expect(requests.last?.id == behind.id)
        for (index, request) in requests.enumerated() {
            session.channel.send(answer(try #require(request.id), index))
        }
        for (index, reply) in replies[..<4].enumerated() { #expect(try await reply.size == index) }
        #expect(try await behind.size == 4)
        // What has its reply is not changed.
        await session.pipeline.withdraw(replies)
        #expect(try await replies[0].size == 0)
        #expect(await session.pipeline.load == (0, 0, 0, 0))
        try await session.expectUsable()
        #expect(session.channel.requests.count == 7)
    }

    @Test func aWithdrawnReplyStartsNothing() async throws {
        let session = try await Session()
        let reply = SFTPPendingReply()
        let nextID = await session.pipeline.nextID
        await session.pipeline.withdraw([reply])
        await expect(.cancelled) { try await reply.valueInTime }
        await session.pipeline.start(reply) { .lstat(id: $0, path: []) }
        #expect(await session.pipeline.load == (0, 0, 0, 0))
        #expect(await session.pipeline.nextID == nextID)
        await expect(.cancelled) { try await reply.valueInTime }
        try await session.expectUsable()
        // INIT and that of expectUsable.
        #expect(session.channel.requests.count == 2)
    }

    @Test func theEndFailsStartedRequestsToo() async throws {
        let session = try await Session()
        let replies = await session.start(70) { id, _ in .lstat(id: id, path: []) }
        try await session.channel.waitForRequests(65)
        let waiter = Task { try await replies[0].value() }
        try await waitUntil { replies[0].waiterCount == 1 }
        session.channel.end()
        await expect(.connectionLost) { try await waiter.valueInTime }
        for reply in replies { await expect(.connectionLost) { try await reply.valueInTime } }
        // The first result stays.
        await session.pipeline.withdraw(replies)
        await expect(.connectionLost) { try await replies[69].valueInTime }

        let late = await session.start(1) { id, _ in .lstat(id: id, path: []) }[0]
        await expect(.connectionLost) { try await late.valueInTime }
        try await session.expectEnded(with: .connectionLost)
    }

    /// Only the caller of `request` keeps the pipeline.
    @Test func aReleasedPipelineFailsStartedRequests() async throws {
        let channel = ScriptedChannel()
        let reply = SFTPPendingReply()
        do {
            let pipeline = SFTPPipeline(channel: channel, clock: ManualClock())
            _ = try await pipeline.handshake()
            await pipeline.start(reply) { .lstat(id: $0, path: []) }
            try await channel.waitForRequests(2)
        }
        await expect(.connectionLost) { try await reply.valueInTime }
    }

    // MARK: Slow requests

    /// The server answers one request after the other, so what is sent beside the slow one waits for it.
    @Test(arguments: [false, true], [false, true])
    func aSlowRequestHas120Seconds(writeIsBlocked: Bool, isCancelled: Bool) async throws {
        let session = try await Session()
        let slow = await session.fsync()
        let control = await session.lstat(1)
        try await session.channel.waitForRequests(3)
        if writeIsBlocked { session.channel.blockWrites() }
        let write = await session.write(2)
        if writeIsBlocked {
            try await session.channel.waitForBlockedWrite()
        } else {
            try await session.channel.waitForRequests(4)
        }
        if isCancelled {
            slow.task.cancel()
            await expect(.cancelled) { try await slow.task.valueInTime }
        }
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(119))
        try await waitForTimer(session.clock, session.channel)
        #expect(await session.pipeline.load == (0, isCancelled ? 2 : 3, 256 << 10, isCancelled ? 1 : 0))
        session.clock.advance(by: .seconds(1))
        for call in isCancelled ? [control, write] : [slow, control, write] {
            await expect(.timedOut) { try await call.task.valueInTime }
        }
        try await session.expectEnded(with: .timedOut)
    }

    @Test func theUsualLimitsReturnAfterASlowReply() async throws {
        let session = try await Session()
        let slow = await session.fsync()
        let control = await session.lstat(1)
        try await session.channel.waitForRequests(3)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(40))
        // Now the timer is set for the slow request.
        try await waitForTimer(session.clock, session.channel)
        session.channel.send(answer(slow.id, 0))
        #expect(try await slow.size == 0)
        try await waitForTimer(session.clock, session.channel)
        session.clock.advance(by: .seconds(30) - .milliseconds(1))
        try await waitForTimer(session.clock, session.channel)
        #expect(await session.pipeline.load == (0, 1, 0, 0))
        session.clock.advance(by: .milliseconds(1))
        await expect(.timedOut) { try await control.task.valueInTime }
        try await session.expectEnded(with: .timedOut)
    }

    // MARK: Waiting for a clean-up

    @Test(arguments: [false, true], [false, true])
    func aCleanUpHas500Milliseconds(ends: Bool, callerIsCancelled: Bool) async throws {
        let session = try await Session()
        let (gate, opener) = AsyncStream.makeStream(of: Void.self)
        let cleanUp = Task { for await _ in gate {} }
        let caller = Task { [pipeline = session.pipeline] in
            if callerIsCancelled { withUnsafeCurrentTask { $0?.cancel() } }
            return await pipeline.endsInTime(cleanUp)
        }
        try await waitUntil { session.clock.sleeperCount == 1 }
        session.clock.advance(by: .milliseconds(499))
        #expect(session.clock.sleeperCount == 1)
        if ends { opener.finish() } else { session.clock.advance(by: .milliseconds(1)) }
        #expect(try await withDeadline(.seconds(30)) { await caller.value } == ends)
        #expect(!cleanUp.isCancelled)
        opener.finish()
        await cleanUp.value
        try await waitUntil { session.clock.sleeperCount == 0 }
    }

    // MARK: The end

    @Test(
        arguments: [
            (nil, .connectionLost), (.serverBusy(), .serverBusy()),
            (
                .other(domain: "ssh", code: 255, message: "text of the command"),
                .other(domain: "ssh", code: 255, message: "text of the command")
            ),
        ] as [(VFSError?, VFSError)])
    func theEndOfTheChannelFailsEveryCall(readError: VFSError?, expected: VFSError) async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<70 { calls.append(await session.lstat(number)) }
        try await session.channel.waitForRequests(65)
        #expect(await session.pipeline.load == (6, 64, 0, 0))
        if let readError { session.channel.fail(readError) } else { session.channel.end() }
        for call in calls { await expect(expected) { try await call.task.valueInTime } }
        try await session.expectEnded(with: expected)
    }

    @Test func aFailedWriteFailsEveryCall() async throws {
        let session = try await Session()
        let first = await session.lstat(1)
        try await session.channel.waitForRequests(2)
        session.channel.failWrites(.serverBusy())
        let second = await session.lstat(2)
        for call in [first, second] { await expect(.serverBusy()) { try await call.task.valueInTime } }
        try await session.expectEnded(with: .serverBusy())
    }

    enum Violation: CaseIterable { case unknownID, idThatWasNotSent, secondVersion, malformedPacket }

    @Test(arguments: Violation.allCases) func aViolationEndsTheSession(_ violation: Violation) async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<65 { calls.append(await session.lstat(number)) }
        try await session.channel.waitForRequests(65)
        switch violation {
        case .unknownID: session.channel.send(answer(1000, 0))
        case .idThatWasNotSent: session.channel.send(answer(calls[64].id, 0))
        case .secondVersion: session.channel.send(.version(version: 3, extensions: []))
        case .malformedPacket: session.channel.send(bytes: Data([0, 0, 0, 0]))
        }
        for call in calls {
            let error = await #expect(throws: VFSError.self) { try await call.task.valueInTime }
            #expect(isProtocolViolation(error))
        }
        try await session.channel.waitForClose()
        await session.pipeline.close()
        #expect(session.channel.closeCount == 1)
    }

    @Test func aCallerCanEndTheSession() async throws {
        let session = try await Session()
        let call = await session.lstat(1)
        let error = VFSError.protocolViolation(detail: "found by a caller")
        await session.pipeline.fail(error)
        // Only the first failure counts.
        await session.pipeline.fail(.serverBusy())
        await expect(error) { try await call.task.valueInTime }
        try await session.expectEnded(with: error)
    }

    @Test func closingFailsWhatIsPending() async throws {
        let session = try await Session()
        var calls: [Call] = []
        for number in 0..<70 { calls.append(await session.lstat(number)) }
        async let first: Void = session.pipeline.close()
        async let second: Void = session.pipeline.close()
        _ = await (first, second)
        #expect(session.channel.closeCount == 1)
        for call in calls { await expect(.connectionLost) { try await call.task.valueInTime } }
        try await session.expectEnded(with: .connectionLost)
        try await waitUntil { session.clock.sleeperCount == 0 }
    }

    /// Also while its writer and its timer wait.
    @Test(arguments: [false, true]) func aReleasedPipelineEndsItsChannel(writeIsBlocked: Bool) async throws {
        let channel = ScriptedChannel()
        let clock = ManualClock()
        var pipeline: SFTPPipeline? = SFTPPipeline(channel: channel, clock: clock)
        _ = try await pipeline?.handshake()
        if writeIsBlocked {
            channel.blockWrites()
            let task = Task { [pipeline] in _ = try await pipeline?.request { .lstat(id: $0, path: []) } }
            try await channel.waitForBlockedWrite()
            task.cancel()
            await expect(.cancelled) { try await task.valueInTime }
        }
        #expect(!channel.hasEnded)
        pipeline = nil
        try await channel.waitForEnd()
        try await waitUntil { clock.sleeperCount == 0 }
    }
}

// MARK: - Helpers

private let noSFTP = VFSError.unsupported(operation: "sftp subsystem")

/// A reply that carries a number.
private func answer(_ id: UInt32, _ number: Int) -> SFTPReply {
    .attributes(id: id, attributes: SFTPAttributes(size: UInt64(number)))
}

/// Returns once the timer of the pipeline runs, or the session has ended, so that a test fails and does not hang.
private func waitForTimer(_ clock: ManualClock, _ channel: ScriptedChannel) async throws {
    try await waitUntil { clock.sleeperCount > 0 || channel.hasEnded }
}

/// The failure closed the channel, once, and later requests fail in the same way.
private func expectEnded(
    _ pipeline: SFTPPipeline, _ channel: ScriptedChannel, with error: VFSError,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws {
    try await channel.waitForClose()
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
    await expect(error, sourceLocation: sourceLocation) {
        try await pipeline.request { .lstat(id: $0, path: []) }
    }
    await pipeline.close()
    #expect(channel.closeCount == 1, sourceLocation: sourceLocation)
    #expect(await pipeline.load == (0, 0, 0, 0), sourceLocation: sourceLocation)
}

private struct Call {
    let id: UInt32
    let task: Task<SFTPReply, any Error>

    /// The number that `answer` put in.
    var size: Int? {
        get async throws {
            guard case .attributes(_, let attributes) = try await task.valueInTime else { return nil }
            return attributes.size.map(Int.init)
        }
    }
}

extension SFTPPendingReply {
    fileprivate var valueInTime: SFTPReply {
        get async throws { try await Task { try await value() }.valueInTime }
    }

    /// The number that `answer` put in.
    fileprivate var size: Int? {
        get async throws { try await Call(id: 0, task: Task { try await value() }).size }
    }
}

/// A pipeline after its handshake.
private struct Session {
    let channel = ScriptedChannel()
    let clock = ManualClock()
    let pipeline: SFTPPipeline

    init() async throws {
        pipeline = SFTPPipeline(channel: channel, clock: clock)
        _ = try await pipeline.handshake()
    }

    func lstat(_ number: Int) async -> Call {
        await start { .lstat(id: $0, path: bytes("\(number)")) }
    }

    func open(_ number: Int) async -> Call {
        await start { .open(id: $0, path: bytes("\(number)"), flags: .read, attributes: SFTPAttributes()) }
    }

    func opendir(_ number: Int) async -> Call {
        await start { .opendir(id: $0, path: bytes("\(number)")) }
    }

    /// Of 256 KiB, as `write`.
    func read(_ number: Int) async -> Call {
        await start { .read(id: $0, handle: [1], offset: UInt64(number), length: 256 << 10) }
    }

    func write(_ number: Int) async -> Call {
        await start { .write(id: $0, handle: [1], offset: UInt64(number), data: Data(count: 256 << 10)) }
    }

    /// As a slow request.
    func fsync() async -> Call {
        await start(isSlow: true) { SFTPExtendedRequest.fsync(handle: [1]).request(id: $0) }
    }

    /// One after the other, with their numbers.
    func start(_ count: Int, _ make: @Sendable (UInt32, Int) -> SFTPRequest) async -> [SFTPPendingReply] {
        var replies: [SFTPPendingReply] = []
        for number in 0..<count {
            let reply = SFTPPendingReply()
            await pipeline.start(reply) { make($0, number) }
            replies.append(reply)
        }
        return replies
    }

    /// Returns when the pipeline has the request, so requests are in the order of the calls of this.
    private func start(
        isSlow: Bool = false, _ make: @escaping @Sendable (UInt32) -> SFTPRequest
    ) async -> Call {
        let (ids, sink) = AsyncStream.makeStream(of: UInt32.self)
        let task = Task { [pipeline] in
            defer { sink.finish() }
            return try await pipeline.request(isSlow: isSlow) { id in
                sink.yield(id)
                return make(id)
            }
        }
        for await id in ids { return Call(id: id, task: task) }
        Issue.record("The pipeline did not take the request")
        return Call(id: 0, task: task)
    }

    /// Nothing is left of the calls so far, and a request is answered.
    func expectUsable(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await waitUntil { await pipeline.load == (0, 0, 0, 0) }
        channel.answer { $0.id.map { answer($0, 4711) } }
        let call = await lstat(0)
        #expect(await (try? call.size) == 4711, sourceLocation: sourceLocation)
        channel.answer(with: nil)
        #expect(!channel.hasEnded, sourceLocation: sourceLocation)
        #expect(channel.closeCount == 0, sourceLocation: sourceLocation)
    }

    func expectEnded(with error: VFSError, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await SFTPBackendTests.expectEnded(pipeline, channel, with: error, sourceLocation: sourceLocation)
    }
}

extension SFTPPipeline {
    fileprivate func useNextID(_ id: UInt32) { nextID = id }
}
