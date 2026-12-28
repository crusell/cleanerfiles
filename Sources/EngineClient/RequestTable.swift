import Diagnostics
import EngineProtocol
import Synchronization
import VFS

private let log = Log(.engineClient)

/// A request that waits for the engine. Whoever takes it out of the table finishes it, outside the lock, so nothing
/// finishes twice.
struct PendingRequest: Sendable {
    enum Waiter: Sendable {
        case reply(CheckedContinuation<Reply, any Error>)
        case listing(AsyncThrowingStream<[Entry], any Error>.Continuation)
    }

    fileprivate let waiter: Waiter
    fileprivate var isSent = false
    fileprivate var batchesReceived = 0
    fileprivate var batchCount: Int?  // known when the reply has arrived

    /// Runs the `onTermination` of a listing before it returns.
    func finish(with result: Result<Reply, VFSError>) {
        switch (waiter, result) {
        case (.reply(let continuation), _): continuation.resume(with: result.mapError { $0 })
        case (.listing(let continuation), .success(.list)): continuation.finish()
        case (.listing(let continuation), .success): continuation.finish(throwing: VFSError.wrongReply)
        case (.listing(let continuation), .failure(let error)): continuation.finish(throwing: error)
        }
    }
}

/// The running requests of one `EngineClient` by id. It never calls the channel, because a reply can run inside `send`
/// and needs the lock.
final class RequestTable: Sendable {
    private struct State {
        var requests: [RequestID: PendingRequest] = [:]
        var isInterrupted = false
        var isClosed = false
        /// What is about to be sent. `close` must not cancel the channel before these are out.
        var unsentMessages = 0

        mutating func takeIfComplete(_ id: RequestID) -> PendingRequest? {
            guard let request = requests[id], let batchCount = request.batchCount,
                request.batchesReceived >= batchCount
            else { return nil }
            return requests.removeValue(forKey: id)
        }
    }

    private let state = Mutex(State())

    // MARK: What the client does. After each of these that says so, the caller sends one message and calls `didSend`.

    /// False when the connection is dead or closed. Otherwise the caller sends the request.
    func register(_ id: RequestID, _ waiter: PendingRequest.Waiter) -> Bool {
        state.withLock { state in
            guard !state.isInterrupted, !state.isClosed else { return false }
            state.requests[id] = PendingRequest(waiter: waiter)
            state.unsentMessages += 1
            return true
        }
    }

    /// From now on the request can be cancelled. The request can be gone already. Returns whether the client was closed
    /// while it was being sent: then the caller must cancel it.
    func markSent(_ id: RequestID) -> Bool {
        state.withLock { state in
            state.requests[id]?.isSent = true
            return state.isClosed
        }
    }

    /// Takes a request out to cancel it; the caller sends its `cancelRequest`. nil when it is gone or not sent yet.
    func takeSent(_ id: RequestID) -> PendingRequest? {
        state.withLock { state in
            guard state.requests[id]?.isSent == true else { return nil }
            state.unsentMessages += 1
            return state.requests.removeValue(forKey: id)
        }
    }

    /// Returns whether the client is closed and this was its last message, so that the channel can be cancelled.
    func didSend() -> Bool {
        state.withLock { state in
            state.unsentMessages -= 1
            return state.isClosed && state.unsentMessages == 0
        }
    }

    /// Refuses new requests. Returns the ids to cancel; `markSent` tells the sender of any other request to cancel it.
    /// Counts as one message, so the caller calls `didSend` when it has cancelled them.
    func close() -> [RequestID] {
        state.withLock { state in
            state.isClosed = true
            state.unsentMessages += 1
            return state.requests.filter(\.value.isSent).map(\.key)
        }
    }

    // MARK: What the engine does

    func receive(_ batch: ListingBatch) {
        let id = batch.requestID
        let complete: PendingRequest? = state.withLock { state in
            guard case .listing(let continuation)? = state.requests[id]?.waiter else { return nil }
            continuation.yield(batch.entries)
            state.requests[id]?.batchesReceived += 1
            return state.takeIfComplete(id)
        }
        complete?.finish(with: .success(.list(batchCount: 0)))
    }

    func receive(_ result: Result<Reply, any Error>, for id: RequestID) {
        let complete: PendingRequest? = state.withLock { state in
            if case .listing? = state.requests[id]?.waiter, case .success(.list(let batchCount)) = result {
                // The reply can overtake the last batches.
                state.requests[id]?.batchCount = batchCount
                return state.takeIfComplete(id)
            }
            return state.requests.removeValue(forKey: id)
        }
        complete?.finish(with: Self.outcome(result))
    }

    /// The connection is dead: fails everything, now and later.
    func interrupt() {
        let requests = state.withLock { state in
            state.isInterrupted = true
            defer { state.requests = [:] }
            return state.requests
        }
        for request in requests.values { request.finish(with: .failure(.connectionLost)) }
    }

    private static func outcome(_ result: Result<Reply, any Error>) -> Result<Reply, VFSError> {
        switch result {
        case .success(.failure(let error)): return .failure(error)
        case .success(let reply): return .success(reply)
        case .failure(let error as VFSError): return .failure(error)
        case .failure(let error):
            log.warning("A request failed with an error of type \(.public(String(reflecting: type(of: error))))")
            guard error is DecodingError || error is ProtocolVersionMismatch else { return .failure(.connectionLost) }
            return .failure(.protocolViolation(detail: "The app cannot read a reply of the engine."))
        }
    }
}

extension VFSError {
    static let wrongReply = VFSError.protocolViolation(detail: "The engine gave a wrong kind of reply.")
}
