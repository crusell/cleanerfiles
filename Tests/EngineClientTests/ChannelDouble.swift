import Dispatch
import EngineProtocol
import Synchronization
import TestSupport

@testable import EngineClient

/// Stands in for the session to the engine. The test plays the engine.
final class ChannelDouble: EngineChannel {
    enum Call: Equatable {
        case send(Request)
        case cancel
    }

    struct Broken: Error {}

    private struct State {
        var replies: [RequestID: @Sendable (Result<Reply, any Error>) -> Void] = [:]
        var duringNextSend: (@Sendable () -> Void)?
    }

    private let log = Recorder<RequestMessage?>()  // nil for `cancel`
    private let state = Mutex(State())
    private let onEvent: @Sendable (EngineEvent) -> Void
    private let onRequest: OnEngineRequest
    private let onInterruption: @Sendable () -> Void
    private let failsInline: Bool
    /// The client's queue for the channel.
    private let queue: DispatchQueue
    private let (sent, sink) = AsyncStream.makeStream(of: RequestMessage.self)

    private init(
        failsInline: Bool, queue: DispatchQueue, onEvent: @escaping @Sendable (EngineEvent) -> Void,
        onRequest: @escaping OnEngineRequest, onInterruption: @escaping @Sendable () -> Void
    ) {
        self.failsInline = failsInline
        self.queue = queue
        self.onEvent = onEvent
        self.onRequest = onRequest
        self.onInterruption = onInterruption
    }

    /// With `failsInline` each send calls `reply` with a failure before it returns, as a dead session does.
    static func connect(
        failsInline: Bool = false, handler: any EngineRequestHandler = HandlerDouble(),
        onEvent: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        onInterruption: @escaping @Sendable () -> Void = {}
    ) throws -> (session: ClientSession, channel: ChannelDouble) {
        var channel: ChannelDouble!
        let queue = DispatchQueue(label: "ChannelDouble")
        let session = try ClientSession(
            queue: queue, handler: handler, onEvent: onEvent, onInterruption: onInterruption
        ) {
            channel = ChannelDouble(
                failsInline: failsInline, queue: queue, onEvent: $0, onRequest: $1, onInterruption: $2)
            return channel
        }
        return (session, channel)
    }

    // MARK: EngineChannel

    func send(_ request: Request, id: RequestID, reply: @escaping @Sendable (Result<Reply, any Error>) -> Void) {
        log.append(RequestMessage(id: id, request: request))
        let action = state.withLock { state in
            state.replies[id] = reply
            return state.duringNextSend.take()
        }
        action?()
        if failsInline { answer(id, with: .failure(Broken())) }
        sink.yield(RequestMessage(id: id, request: request))
    }

    func cancel() {
        log.append(nil)
    }

    // MARK: What the client did

    /// Waits for what is queued already.
    var calls: [Call] {
        queue.sync {}
        return log.values.map { $0.map { .send($0.request) } ?? .cancel }
    }

    /// Everything that was sent, also what `nextRequest` has given.
    var requests: [RequestMessage] {
        queue.sync {}
        return log.values.compactMap(\.self)
    }

    /// Each request once, in order. Waits for the next one.
    func nextRequest() async throws -> RequestMessage {
        guard let message = await sent.first(where: { _ in true }) else { throw CancellationError() }
        return message
    }

    // MARK: What the engine does

    func answer(_ id: RequestID, with result: Result<Reply, any Error>) {
        state.withLock { $0.replies.removeValue(forKey: id) }?(result)
    }

    func answer(_ id: RequestID, _ reply: Reply) {
        answer(id, with: .success(reply))
    }

    func send(_ event: EngineEvent) {
        onEvent(event)
    }

    func ask(
        _ request: EngineRequest, id: RequestID = RequestID(),
        answer: @escaping @Sendable (EngineRequestAnswer) -> Void
    ) {
        onRequest(id, request, answer)
    }

    func interrupt() {
        onInterruption()
    }

    /// Runs inside the next `send`, before it returns.
    func duringNextSend(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.duringNextSend = action }
    }
}
