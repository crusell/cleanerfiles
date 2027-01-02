import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_ClientJobs {
    /// One of the three calls that wait for one reply, with its request.
    enum Call: CaseIterable {
        case submit, jobs, jobItems

        var request: Request {
            switch self {
            case .submit: .submit(Unit_Engine_ClientJobs.spec)
            case .jobs: .listJobs
            case .jobItems: .jobItems(Unit_Engine_ClientJobs.jobID, page: 2)
            }
        }

        func run(on client: EngineClient) async throws {
            switch self {
            case .submit: _ = try await client.submit(Unit_Engine_ClientJobs.spec)
            case .jobs: _ = try await client.jobs()
            case .jobItems: _ = try await client.jobItems(of: Unit_Engine_ClientJobs.jobID, page: 2)
            }
        }
    }

    private static let jobID = JobID()
    private static let spec = JobSpec(operation: .makeDirectory(at: .localRoot))
    private static let counters = JobCounters(
        expansionComplete: true, itemsTotal: 1, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
        bytesDone: 0, pendingDecisions: 0)

    private let engine = EngineDouble()
    private let client: EngineClient

    init() {
        client = engine.client()
    }

    private static func size(_ items: Int) -> TreeSize {
        TreeSize(bytes: UInt64(items) * 10, items: items, unreadableDirectories: 0)
    }

    private static func progress(_ id: RequestID, _ items: Int) -> EngineEvent {
        .measureTreeProgress(MeasureTreeProgress(requestID: id, size: size(items)))
    }

    private static func sizes(_ stream: AsyncThrowingStream<TreeSize, any Error>) async throws -> [TreeSize] {
        var sizes: [TreeSize] = []
        for try await size in stream { sizes.append(size) }
        return sizes
    }

    /// Takes the request of the next call, checks it and answers it.
    private func answer(_ request: Request, on channel: ChannelDouble, with reply: Reply) async throws {
        let message = try await channel.nextRequest()
        #expect(message.request == request)
        channel.answer(message.id, reply)
    }

    // MARK: One reply

    @Test func submitJobsAndJobItemsReturnWhatTheEngineAnswers() async throws {
        let job = Job(
            id: Self.jobID, spec: Self.spec, priorityClass: .user, queuePosition: 0, groupID: nil, state: .queued,
            pauseReason: nil, counters: Self.counters, createdAt: Date(timeIntervalSince1970: 0), startedAt: nil,
            finishedAt: nil, summary: nil)
        let page = JobItemPage(items: [], hasMore: true)

        let submit = Task { [client] in try await client.submit(Self.spec) }
        let channel = try await engine.next()
        try await answer(.submit(Self.spec), on: channel, with: .jobID(Self.jobID))
        #expect(try await submit.value == Self.jobID)

        let jobs = Task { [client] in try await client.jobs() }
        try await answer(.listJobs, on: channel, with: .jobs([job]))
        #expect(try await jobs.value == [job])

        let items = Task { [client] in try await client.jobItems(of: Self.jobID, page: 2) }
        try await answer(.jobItems(Self.jobID, page: 2), on: channel, with: .jobItems(page))
        #expect(try await items.value == page)
    }

    @Test(arguments: Call.allCases)
    func aFailureReplyIsThrownAsItsError(call: Call) async throws {
        let task = Task { [client] in try await call.run(on: client) }
        let channel = try await engine.next()
        try await answer(call.request, on: channel, with: .failure(.notFound(.root)))
        await #expect(throws: VFSError.notFound(.root)) { try await task.value }
    }

    @Test(arguments: Call.allCases)
    func aReplyOfAnotherKindIsAProtocolViolation(call: Call) async throws {
        let task = Task { [client] in try await call.run(on: client) }
        let channel = try await engine.next()
        try await answer(call.request, on: channel, with: .done)
        await #expect(throws: VFSError.wrongReply) { try await task.value }
    }

    /// So that the events of the job can be told from others before the reply.
    @Test func aFetchHasTheIDOfTheCaller() async throws {
        let (id, other) = (RequestID(), RequestID())
        let fetch = Task { [client] in try await client.fetchPreview(.localRoot, id: id) }
        let channel = try await engine.next()
        let message = try await channel.nextRequest()
        #expect(message.id == id && message.request == .fetchToCache(.localRoot, purpose: .preview))
        let file = CachedFile(path: "/cache/a", snapshot: Snapshot(size: 1, modified: nil, etag: nil))
        channel.answer(id, .cachedFile(file))
        #expect(try await fetch.value == file)

        let cancelled = Task { [client] in try await client.fetchPreview(.localRoot, id: other) }
        #expect(try await channel.nextRequest().id == other)
        cancelled.cancel()
        await #expect(throws: VFSError.cancelled) { try await cancelled.value }
        #expect(channel.requests.last?.request == .cancelRequest(other))
    }

    @Test func aCancelledSubmitStillLetsTheEventsOfTheJobArrive() async throws {
        let submit = Task { [client] in try await client.submit(Self.spec) }
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        submit.cancel()
        await #expect(throws: VFSError.cancelled) { try await submit.value }
        #expect(channel.requests.last?.request == .cancelRequest(id))

        // The engine had accepted the job already.
        let event = EngineEvent.jobStateChanged(
            JobStateChange(
                jobID: Self.jobID, state: .queued, pauseReason: nil, counters: Self.counters, changedDirectories: [],
                summary: nil))
        channel.answer(id, .jobID(Self.jobID))
        channel.send(event)
        client.close()
        var events: [EngineEvent] = []
        for await case .event(let event) in client.updates { events.append(event) }
        #expect(events == [event])
    }

    // MARK: renewSession

    private static func event(_ state: JobState) -> EngineEvent {
        .jobStateChanged(
            JobStateChange(
                jobID: jobID, state: state, pauseReason: nil, counters: counters, changedDirectories: [],
                summary: nil))
    }

    /// `next` checks that `hello` is the first request of a session.
    @Test func afterRenewSessionTheNextRequestMakesANewSession() async throws {
        let running = Task { [client] in try await client.jobs() }
        let first = try await engine.next()
        let id = try await first.nextRequest().id
        first.send(Self.event(.queued))

        client.renewSession()
        await #expect(throws: VFSError.cancelled) { try await running.value }
        #expect(client.status == .idle)
        // After `hello` and `listJobs`. The released session cancels its channel once more.
        #expect(first.calls.dropFirst(2).prefix(2) == [.send(.cancelRequest(id)), .cancel])
        client.renewSession()  // there is no session now
        #expect(engine.channels.count == 1)

        let next = Task { [client] in try await client.jobs() }
        let second = try await engine.next(processID: 2)
        try await answer(.listJobs, on: second, with: .jobs([]))
        #expect(try await next.value.isEmpty)
        first.send(Self.event(.failed))
        first.interrupt()
        second.send(Self.event(.running))
        #expect(engine.channels.count == 2)

        client.close()
        var updates: [EngineUpdate] = []
        for await update in client.updates { updates.append(update) }
        #expect(
            updates == [
                .status(.starting), .status(.running(HelloReply(processID: 1))), .event(Self.event(.queued)),
                .status(.idle), .status(.starting), .status(.running(HelloReply(processID: 2))),
                .event(Self.event(.running)), .status(.idle),
            ])
    }

    @Test func renewSessionDoesNothingAfterClose() async throws {
        let running = Task { [client] in try await client.jobs() }
        let channel = try await engine.next()
        _ = try await channel.nextRequest()
        client.close()
        await #expect(throws: VFSError.cancelled) { try await running.value }
        let requests = channel.requests.map(\.request)
        client.renewSession()
        #expect(client.status == .idle)
        #expect(channel.requests.map(\.request) == requests)
        await #expect(throws: VFSError.connectionLost) { try await client.jobs() }
        #expect(engine.channels.count == 1)
    }

    @Test func renewSessionLeavesAStoppedClientStopped() async throws {
        for _ in 0..<3 {
            let running = Task { [client] in try await client.jobs() }
            try await engine.next().interrupt()
            await #expect(throws: VFSError.connectionLost) { try await running.value }
        }
        #expect(client.status == .stopped)
        client.renewSession()
        #expect(client.status == .stopped)
        await #expect(throws: VFSError.connectionLost) { try await client.jobs() }
        #expect(engine.channels.count == 3)
    }

    // MARK: measureTree

    /// Nothing reads a stream before both walks have their replies.
    @Test func measureTreeGivesEveryProgressAndThenTheTotal() async throws {
        let first = client.measureTree(.localRoot)
        let channel = try await engine.next()
        let message = try await channel.nextRequest()
        #expect(message.request == .measureTree(.localRoot))
        let second = client.measureTree(.localRoot)
        let other = try await channel.nextRequest().id

        channel.send(Self.progress(message.id, 1))
        channel.send(Self.progress(other, 100))
        channel.send(Self.progress(RequestID(), 200))
        channel.send(Self.progress(message.id, 2))
        channel.answer(message.id, .treeSize(Self.size(3)))
        channel.send(Self.progress(message.id, 4))  // the reply has overtaken it
        channel.answer(other, .treeSize(Self.size(101)))

        #expect(try await Self.sizes(first) == [Self.size(1), Self.size(2), Self.size(3)])
        #expect(try await Self.sizes(second) == [Self.size(100), Self.size(101)])
        #expect(channel.requests.count == 3, "hello and the two walks, and no cancelRequest")
        client.close()
        var events: [EngineEvent] = []
        for await case .event(let event) in client.updates { events.append(event) }
        #expect(events.isEmpty)
    }

    /// The reader stops after the first element, or its task is cancelled while it waits for the second.
    @Test(arguments: [false, true])
    func endingTheStreamEarlySendsCancelRequestOnce(byCancelling: Bool) async throws {
        let (read, sink) = AsyncStream.makeStream(of: Void.self)
        let reader = Task { [client] in
            for try await _ in client.measureTree(.localRoot) {
                if !byCancelling { break }
                sink.yield()
            }
        }
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        channel.send(Self.progress(id, 1))
        if byCancelling {
            _ = await read.first { _ in true }
            reader.cancel()
            await #expect(throws: VFSError.cancelled) { try await reader.value }
        } else {
            try await reader.value
        }
        #expect(try await channel.nextRequest().request == .cancelRequest(id))
        channel.send(Self.progress(id, 2))
        channel.answer(id, .failure(.cancelled))
        #expect(channel.requests.filter { $0.request == .cancelRequest(id) }.count == 1)
    }

    @Test func anInterruptionEndsTheStreamWithConnectionLost() async throws {
        let stream = client.measureTree(.localRoot)
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        channel.send(Self.progress(id, 1))
        channel.interrupt()
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == Self.size(1))
        await #expect(throws: VFSError.connectionLost) { try await Self.sizes(stream) }
    }

    @Test func closeEndsTheStreamWithCancelled() async throws {
        let stream = client.measureTree(.localRoot)
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        client.close()
        await #expect(throws: VFSError.cancelled) { try await Self.sizes(stream) }
        #expect(channel.requests.filter { $0.request == .cancelRequest(id) }.count == 1)
    }

    @Test(arguments: [
        (Reply.failure(.notFound(.root)), VFSError.notFound(.root)), (Reply.done, VFSError.wrongReply),
    ])
    func aBadReplyEndsTheStreamWithAnError(reply: Reply, error: VFSError) async throws {
        let stream = client.measureTree(.localRoot)
        let channel = try await engine.next()
        channel.answer(try await channel.nextRequest().id, reply)
        await #expect(throws: error) { try await Self.sizes(stream) }
    }

    @Test func measureTreeWithoutAnEngineEndsWithItsError() async throws {
        engine.setMissing(true)
        await #expect(throws: VFSError.self) { try await Self.sizes(client.measureTree(.localRoot)) }
    }
}
