import Diagnostics
import EngineProtocol
import Synchronization
import VFS

private let log = Log(.engineClient)

/// A request that waits for the engine. Whoever takes it out of the table finishes it, outside the lock, so nothing
/// finishes twice.
struct PendingRequest: Sendable {
    enum Waiter: Sendable {
        case reply(@Sendable (Result<Reply, VFSError>) -> Void)
        case listing(AsyncThrowingStream<[Entry], any Error>.Continuation)
        case measuring(AsyncThrowingStream<TreeSize, any Error>.Continuation)
        case comparing(AsyncThrowingStream<SyncCompareUpdate, any Error>.Continuation)
    }

    fileprivate let waiter: Waiter
    fileprivate var batchesReceived = 0
    fileprivate var batchCount: Int?  // known when the reply has arrived

    /// Runs the `onTermination` of a stream before it returns.
    func finish(with result: Result<Reply, VFSError>) {
        switch (waiter, result) {
        case (.reply(let completion), _): completion(result)
        case (.listing(let continuation), .success(.list)): continuation.finish()
        case (.listing(let continuation), .success): continuation.finish(throwing: VFSError.wrongReply)
        case (.listing(let continuation), .failure(let error)): continuation.finish(throwing: error)
        case (.measuring(let continuation), .success(.treeSize(let total))):
            continuation.yield(total)
            continuation.finish()
        case (.measuring(let continuation), .success): continuation.finish(throwing: VFSError.wrongReply)
        case (.measuring(let continuation), .failure(let error)): continuation.finish(throwing: error)
        case (.comparing(let continuation), .success(.syncPlan(let plan))):
            continuation.yield(.plan(plan))
            continuation.finish()
        case (.comparing(let continuation), .success): continuation.finish(throwing: VFSError.wrongReply)
        case (.comparing(let continuation), .failure(let error)): continuation.finish(throwing: error)
        }
    }
}

/// The running requests of one `ClientSession` by id. Its `enqueue` closures run under the lock, so that messages are
/// queued in the order of the changes to the table. They must only queue: a reply can run inside the channel's `send` and
/// needs the lock.
final class RequestTable: Sendable {
    private struct State {
        var requests: [RequestID: PendingRequest] = [:]
        var isInterrupted = false
        var isClosed = false

        mutating func takeIfComplete(_ id: RequestID) -> PendingRequest? {
            guard let request = requests[id], let batchCount = request.batchCount,
                request.batchesReceived >= batchCount
            else { return nil }
            return requests.removeValue(forKey: id)
        }
    }

    private let state = Mutex(State())

    // MARK: What the client does

    /// False, without calling `enqueue`, when the connection is dead or closed.
    func register(_ id: RequestID, _ waiter: PendingRequest.Waiter, enqueue: () -> Void) -> Bool {
        state.withLock { state in
            guard !state.isInterrupted, !state.isClosed else { return false }
            state.requests[id] = PendingRequest(waiter: waiter)
            enqueue()
            return true
        }
    }

    /// nil, without calling `enqueue`, when the request is gone or not registered yet.
    func take(_ id: RequestID, enqueue: () -> Void) -> PendingRequest? {
        state.withLock { state in
            guard let request = state.requests.removeValue(forKey: id) else { return nil }
            enqueue()
            return request
        }
    }

    /// Refuses new requests and takes out the running ones.
    func close(enqueue: ([RequestID]) -> Void) -> [PendingRequest] {
        state.withLock { state in
            state.isClosed = true
            defer { state.requests = [:] }
            enqueue(Array(state.requests.keys))
            return Array(state.requests.values)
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

    /// Dropped when the walk is over: the reply can overtake the last progress.
    func receive(_ progress: MeasureTreeProgress) {
        state.withLock { state in
            guard case .measuring(let continuation)? = state.requests[progress.requestID]?.waiter else { return }
            continuation.yield(progress.size)  // under the lock, so that the total comes after it
        }
    }

    /// Dropped when the comparison is over, like the progress of a walk.
    func receive(_ progress: SyncCompareProgress) {
        state.withLock { state in
            guard case .comparing(let continuation)? = state.requests[progress.requestID]?.waiter else { return }
            continuation.yield(.progress(progress))  // under the lock, so that the plan comes after it
        }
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

    /// The connection is dead: refuses new requests and takes out the running ones. nil when it was dead or closed
    /// already.
    func interrupt() -> [PendingRequest]? {
        state.withLock { state in
            guard !state.isInterrupted, !state.isClosed else { return nil }
            state.isInterrupted = true
            defer { state.requests = [:] }
            return Array(state.requests.values)
        }
    }

    /// Whether a request failed because the connection is dead, and not because a message could not be read or written.
    static func isDead(_ error: any Error) -> Bool {
        !(error is VFSError || error is DecodingError || error is EncodingError || error is ProtocolVersionMismatch)
    }

    private static func outcome(_ result: Result<Reply, any Error>) -> Result<Reply, VFSError> {
        switch result {
        case .success(.failure(let error)): return .failure(error)
        case .success(let reply): return .success(reply)
        case .failure(let error as VFSError): return .failure(error)
        case .failure(let error):
            log.warning("A request failed with an error of type \(.public(String(reflecting: type(of: error))))")
            if isDead(error) { return .failure(.connectionLost) }
            return .failure(.protocolViolation(detail: "The app cannot read a reply of the engine."))
        }
    }
}

extension VFSError {
    static let wrongReply = VFSError.protocolViolation(detail: "The engine gave a wrong kind of reply.")
}
