import Dispatch
import EngineProtocol
import VFS

/// One session with one engine process: a channel and the requests that run on it. After an interruption it stays dead,
/// every request fails with `connectionLost`, and `EngineClient` makes a new one.
final class ClientSession: Sendable {
    private let table: RequestTable
    private let channel: any EngineChannel
    private let questions: EngineRequests
    private let interrupt: @Sendable () -> Void
    /// Everything for the channel goes through here in order, so a `cancelRequest` cannot overtake its request, nor the
    /// end of the channel a message.
    private let queue: DispatchQueue

    /// `onEvent` gets every event except the batches of listings, `measureTreeProgress`, `syncCompareProgress` and
    /// `requestCancelled`. `onInterruption` is called once, and not for a `close` of this object. The running requests fail after it, so that
    /// whoever tries again at once gets a new session.
    init(
        queue: DispatchQueue = DispatchQueue(label: "org.crusell.cleanerfiles.EngineClient"),
        handler: any EngineRequestHandler,
        onEvent: @escaping @Sendable (EngineEvent) -> Void, onInterruption: @escaping @Sendable () -> Void,
        makeChannel: (
            _ onEvent: @escaping @Sendable (EngineEvent) -> Void, _ onRequest: @escaping OnEngineRequest,
            _ onInterruption: @escaping @Sendable () -> Void
        ) throws -> any EngineChannel
    ) throws {
        // The closures hold the table and not the session, so that a session that is released reaches its deinit.
        let table = RequestTable()
        self.table = table
        let questions = EngineRequests(handler: handler)
        self.questions = questions
        self.queue = queue
        let interrupt: @Sendable () -> Void = {
            guard let requests = table.interrupt() else { return }
            questions.end()
            onInterruption()
            for request in requests { request.finish(with: .failure(.connectionLost)) }
        }
        self.interrupt = interrupt
        channel = try makeChannel(
            { event in
                switch event {
                case .listingBatch(let batch): table.receive(batch)
                case .measureTreeProgress(let progress): table.receive(progress)
                case .syncCompareProgress(let progress): table.receive(progress)
                case .requestCancelled(let id): questions.cancel(id)
                default: onEvent(event)
                }
            },
            { questions.receive($0, $1, answer: $2) },
            interrupt)
    }

    deinit {
        close()
    }

    /// Must be the first request. Has queued it when it returns, so later requests arrive after it. `completion` is
    /// called once, from any thread, and not at all when the session is dead already.
    func hello(_ hello: Hello, completion: @escaping @Sendable (Result<HelloReply, VFSError>) -> Void) {
        let id = RequestID()
        let waiter = PendingRequest.Waiter.reply { result in
            completion(
                result.flatMap { reply in
                    if case .hello(let reply) = reply { .success(reply) } else { .failure(.wrongReply) }
                })
        }
        _ = table.register(id, waiter) { enqueue(.hello(hello), id: id) }
    }

    /// A `.failure` reply is thrown as its `VFSError`. Cancelling the task ends the wait at once and sends
    /// `cancelRequest`; the engine may have carried out the request already. For `list` use `list(_:)`: the batches would
    /// be lost here.
    func send(_ request: Request) async throws -> Reply {
        let id = RequestID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let waiter = PendingRequest.Waiter.reply { result in
                    continuation.resume(with: result.mapError { $0 })
                }
                guard table.register(id, waiter, enqueue: { enqueue(request, id: id) }) else {
                    continuation.resume(throwing: VFSError.connectionLost)
                    return
                }
                // The handler below did nothing if it ran before the request was registered.
                if Task.isCancelled { cancel(id) }
            }
        } onCancel: {
            cancel(id)
        }
    }

    /// Asks at once, not when the stream is first read. The stream keeps the session, and ending it early cancels
    /// the listing in the engine.
    func list(_ directory: Location) -> AsyncThrowingStream<[Entry], any Error> {
        stream(.list(directory, cursor: nil)) { .listing($0) }
    }

    /// Like `list`, for `measureTree`. The default buffering keeps everything: the engine sends at most 4 elements a second
    /// and a walk ends, while `bufferingNewest(1)` would let the total replace progress that nobody has read.
    func measureTree(_ root: Location) -> AsyncThrowingStream<TreeSize, any Error> {
        stream(.measureTree(root)) { .measuring($0) }
    }

    /// Like `measureTree`, for `syncCompare`.
    func syncCompare(_ spec: SyncSpec) -> AsyncThrowingStream<SyncCompareUpdate, any Error> {
        stream(.syncCompare(spec)) { .comparing($0) }
    }

    private func stream<Element: Sendable>(
        _ request: Request, _ waiter: (AsyncThrowingStream<Element, any Error>.Continuation) -> PendingRequest.Waiter
    ) -> AsyncThrowingStream<Element, any Error> {
        AsyncThrowingStream { continuation in
            let id = RequestID()
            continuation.onTermination = { _ in self.cancel(id) }
            if !table.register(id, waiter(continuation), enqueue: { enqueue(request, id: id) }) {
                continuation.finish(throwing: VFSError.connectionLost)
            }
        }
    }

    /// Running requests fail with `error`, later ones with `connectionLost`. More than one call is fine.
    func close(failingWith error: VFSError = .cancelled) {
        let requests = table.close { ids in
            // XPC ends a session only when its outstanding replies have arrived, so the engine must stop the requests.
            for id in ids { enqueue(.cancelRequest(id)) }
            queue.async { [channel] in channel.cancel() }
        }
        questions.end()
        for request in requests { request.finish(with: .failure(error)) }
    }

    /// Does nothing when the request is finished.
    private func cancel(_ id: RequestID) {
        table.take(id) { enqueue(.cancelRequest(id)) }?.finish(with: .failure(.cancelled))
    }

    private func enqueue(_ request: Request, id: RequestID = RequestID()) {
        queue.async { [channel, table, interrupt] in
            channel.send(request, id: id) { result in
                // The replies can fail before the channel reports its end.
                if case .failure(let error) = result, RequestTable.isDead(error) { interrupt() }
                table.receive(result, for: id)
            }
        }
    }
}
