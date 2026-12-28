import Dispatch
import EngineProtocol
import VFS

/// The app's side of one connection to the engine. After an interruption it stays dead: every request fails with
/// `connectionLost`.
public final class EngineClient: Sendable {
    private let table: RequestTable
    private let channel: any EngineChannel
    /// Everything for the channel goes through here in order, so a `cancelRequest` cannot overtake its request, nor the
    /// end of the channel a message.
    private let queue: DispatchQueue
    private let helloTimeout: Duration

    /// Both closures are called on the session's queue. `onEvent` gets every event except the batches of listings.
    /// `onInterruption` is called after all running requests have failed, and not for a `close` of this object.
    /// Throws the error of XPC, not a `VFSError`, when the service is not found.
    public convenience init(
        onEvent: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        onInterruption: @escaping @Sendable () -> Void = {}
    ) throws {
        try self.init(
            onEvent: onEvent, onInterruption: onInterruption,
            makeChannel: { try EngineConnection(onEvent: $0, onInterruption: $1) })
    }

    /// launchd can hold the engine's launch for up to 10 s, so the time limit of `hello` is longer.
    init(
        helloTimeout: Duration = .seconds(15),
        queue: DispatchQueue = DispatchQueue(label: "org.crusell.cleanerfiles.EngineClient"),
        onEvent: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        onInterruption: @escaping @Sendable () -> Void = {},
        makeChannel: (
            _ onEvent: @escaping @Sendable (EngineEvent) -> Void, _ onInterruption: @escaping @Sendable () -> Void
        ) throws -> any EngineChannel
    ) throws {
        // The closures hold the table and not the client, so that a client that is released reaches its deinit.
        let table = RequestTable()
        self.table = table
        self.helloTimeout = helloTimeout
        self.queue = queue
        channel = try makeChannel(
            { event in
                if case .listingBatch(let batch) = event { table.receive(batch) } else { onEvent(event) }
            },
            {
                table.interrupt()
                onInterruption()
            })
    }

    deinit {
        close()
    }

    /// Must be the first request. Closes the connection when the engine does not answer in time.
    @discardableResult
    public func hello(_ hello: Hello) async throws -> HelloReply {
        let reply = try await withThrowingTaskGroup(of: Reply?.self) { group in
            group.addTask { try await self.send(.hello(hello)) }
            group.addTask { [helloTimeout] in
                try? await Task.sleep(for: helloTimeout)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
        switch reply {
        case .hello(let reply): return reply
        case nil where Task.isCancelled: throw VFSError.cancelled
        case nil:
            close()
            throw VFSError.timedOut
        default: throw VFSError.wrongReply
        }
    }

    /// A `.failure` reply is thrown as its `VFSError`. Cancelling the task ends the wait at once and sends
    /// `cancelRequest`; the engine may have carried out the request already. For `list` use `list(_:)`: the batches would
    /// be lost here.
    public func send(_ request: Request) async throws -> Reply {
        let id = RequestID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard table.register(id, .reply(continuation), enqueue: { enqueue(request, id: id) }) else {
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

    /// Asks at once, not when the stream is first read. The stream keeps the connection, and ending it early cancels
    /// the listing in the engine.
    public func list(_ directory: Location) -> AsyncThrowingStream<[Entry], any Error> {
        AsyncThrowingStream { continuation in
            let id = RequestID()
            continuation.onTermination = { _ in self.cancel(id) }
            let request = Request.list(directory, cursor: nil)
            if !table.register(id, .listing(continuation), enqueue: { enqueue(request, id: id) }) {
                continuation.finish(throwing: VFSError.connectionLost)
            }
        }
    }

    /// Running requests fail with `cancelled`, later ones with `connectionLost`. More than one call is fine.
    public func close() {
        let requests = table.close { ids in
            // XPC ends a session only when its outstanding replies have arrived, so the engine must stop the requests.
            for id in ids { enqueue(.cancelRequest(id)) }
            queue.async { [channel] in channel.cancel() }
        }
        for request in requests { request.finish(with: .failure(.cancelled)) }
    }

    /// Does nothing when the request is finished.
    private func cancel(_ id: RequestID) {
        table.take(id) { enqueue(.cancelRequest(id)) }?.finish(with: .failure(.cancelled))
    }

    private func enqueue(_ request: Request, id: RequestID = RequestID()) {
        queue.async { [channel, table] in
            channel.send(request, id: id) { table.receive($0, for: id) }
        }
    }
}
