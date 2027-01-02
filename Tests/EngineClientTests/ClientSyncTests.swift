import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineClient

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_ClientSync {
    /// One of the two calls that wait for one reply, with its request.
    enum Call: CaseIterable {
        case page, discard

        var request: Request {
            switch self {
            case .page: .syncPlanPage(Unit_Engine_ClientSync.planID, page: 2)
            case .discard: .discardSyncPlan(Unit_Engine_ClientSync.planID)
            }
        }

        func run(on client: EngineClient) async throws {
            switch self {
            case .page: _ = try await client.syncPlanPage(Unit_Engine_ClientSync.planID, page: 2)
            case .discard: try await client.discardSyncPlan(Unit_Engine_ClientSync.planID)
            }
        }
    }

    private static let planID = SyncPlanID()
    private static let spec = SyncSpec(left: .localRoot, right: .localRoot)

    private let engine = EngineDouble()
    private let client: EngineClient

    init() {
        client = engine.client()
    }

    private static func plan(_ copies: Int) -> SyncPlan {
        SyncPlan(
            id: planID, spec: spec, createdAt: Date(timeIntervalSince1970: 0), reconnectedDuringCompare: false,
            counts: SyncPlan.Counts(copy: copies))
    }

    private static func progress(_ id: RequestID, _ items: Int) -> SyncCompareProgress {
        SyncCompareProgress(requestID: id, itemsCompared: items, currentPath: .root)
    }

    private static func updates(
        _ stream: AsyncThrowingStream<SyncCompareUpdate, any Error>
    ) async throws -> [SyncCompareUpdate] {
        var updates: [SyncCompareUpdate] = []
        for try await update in stream { updates.append(update) }
        return updates
    }

    // MARK: syncCompare

    /// Nothing reads a stream before both comparisons have their replies.
    @Test func syncCompareGivesEveryProgressAndThenThePlan() async throws {
        let first = client.syncCompare(Self.spec)
        let channel = try await engine.next()
        let message = try await channel.nextRequest()
        #expect(message.request == .syncCompare(Self.spec))
        let second = client.syncCompare(Self.spec)
        let other = try await channel.nextRequest().id

        channel.send(.syncCompareProgress(Self.progress(message.id, 1)))
        channel.send(.syncCompareProgress(Self.progress(other, 100)))
        channel.send(.syncCompareProgress(Self.progress(RequestID(), 200)))
        channel.send(.syncCompareProgress(Self.progress(message.id, 2)))
        channel.answer(message.id, .syncPlan(Self.plan(3)))
        channel.send(.syncCompareProgress(Self.progress(message.id, 4)))  // the reply has overtaken it
        channel.answer(other, .syncPlan(Self.plan(101)))

        #expect(
            try await Self.updates(first) == [
                .progress(Self.progress(message.id, 1)), .progress(Self.progress(message.id, 2)), .plan(Self.plan(3)),
            ])
        #expect(
            try await Self.updates(second) == [.progress(Self.progress(other, 100)), .plan(Self.plan(101))])
        #expect(channel.requests.count == 3, "hello and the two comparisons, and no cancelRequest")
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
            for try await _ in client.syncCompare(Self.spec) {
                if !byCancelling { break }
                sink.yield()
            }
        }
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        channel.send(.syncCompareProgress(Self.progress(id, 1)))
        if byCancelling {
            _ = await read.first { _ in true }
            reader.cancel()
            await #expect(throws: VFSError.cancelled) { try await reader.value }
        } else {
            try await reader.value
        }
        #expect(try await channel.nextRequest().request == .cancelRequest(id))
        channel.send(.syncCompareProgress(Self.progress(id, 2)))
        channel.answer(id, .failure(.cancelled))
        #expect(channel.requests.filter { $0.request == .cancelRequest(id) }.count == 1)
    }

    @Test func anInterruptionEndsTheStreamWithConnectionLost() async throws {
        let stream = client.syncCompare(Self.spec)
        let channel = try await engine.next()
        let id = try await channel.nextRequest().id
        channel.send(.syncCompareProgress(Self.progress(id, 1)))
        channel.interrupt()
        var iterator = stream.makeAsyncIterator()
        #expect(try await iterator.next() == .progress(Self.progress(id, 1)))
        await #expect(throws: VFSError.connectionLost) { try await Self.updates(stream) }
    }

    @Test(arguments: [
        (Reply.failure(.notFound(.root)), VFSError.notFound(.root)), (Reply.done, VFSError.wrongReply),
    ])
    func aBadReplyEndsTheStreamWithAnError(reply: Reply, error: VFSError) async throws {
        let stream = client.syncCompare(Self.spec)
        let channel = try await engine.next()
        channel.answer(try await channel.nextRequest().id, reply)
        await #expect(throws: error) { try await Self.updates(stream) }
    }

    @Test func syncCompareWithoutAnEngineEndsWithItsError() async throws {
        engine.setMissing(true)
        await #expect(throws: VFSError.self) { try await Self.updates(client.syncCompare(Self.spec)) }
    }

    // MARK: One reply

    @Test func pageAndDiscardReturnWhatTheEngineAnswers() async throws {
        let page = SyncPlanPage(entries: [], hasMore: true)

        let first = Task { [client] in try await client.syncPlanPage(Self.planID, page: 2) }
        let channel = try await engine.next()
        var message = try await channel.nextRequest()
        #expect(message.request == .syncPlanPage(Self.planID, page: 2))
        channel.answer(message.id, .syncPlanPage(page))
        #expect(try await first.value == page)

        let discard = Task { [client] in try await client.discardSyncPlan(Self.planID) }
        message = try await channel.nextRequest()
        #expect(message.request == .discardSyncPlan(Self.planID))
        channel.answer(message.id, .done)
        try await discard.value
    }

    @Test(arguments: Call.allCases)
    func aFailureReplyIsThrownAsItsError(call: Call) async throws {
        let task = Task { [client] in try await call.run(on: client) }
        let channel = try await engine.next()
        channel.answer(try await channel.nextRequest().id, .failure(.notFound(.root)))
        await #expect(throws: VFSError.notFound(.root)) { try await task.value }
    }

    @Test(arguments: Call.allCases)
    func aReplyOfAnotherKindIsAProtocolViolation(call: Call) async throws {
        let task = Task { [client] in try await call.run(on: client) }
        let channel = try await engine.next()
        channel.answer(try await channel.nextRequest().id, .jobs([]))
        await #expect(throws: VFSError.wrongReply) { try await task.value }
    }
}
