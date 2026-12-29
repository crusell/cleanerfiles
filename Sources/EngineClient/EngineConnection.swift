import Diagnostics
import EngineProtocol
import Synchronization
import XPC

private let log = Log(.engineClient)

/// Owns one `XPCSession` to the engine and cancels it before releasing it. A dead connection stays dead: make a new one.
/// Keep the object as long as events are expected, also after the last reply.
final class EngineConnection: EngineChannel {
    private let session: XPCSession
    private let cancellation: Cancellation

    /// The closures are called on the session's queue. `onInterruption` is not called for a `cancel` of this object.
    init(
        onEvent: @escaping @Sendable (EngineEvent) -> Void, onRequest: @escaping OnEngineRequest,
        onInterruption: @escaping @Sendable () -> Void
    ) throws {
        // The handlers must not hold `self`: the session holds them, and `self` holds the session.
        let cancellation = Cancellation()
        let receive: @Sendable (XPCReceivedMessage) -> (any Encodable)? = { message in
            do {
                switch try message.decode(as: Message<EngineMessage>.self).body {
                case .event(let event): onEvent(event)
                case .request(let id, let request):
                    let answer = PendingAnswer(message)
                    onRequest(id, request) { answer.send($0) }
                }
            } catch {
                log.error("Cannot read a message of the engine: \(.public(String(reflecting: type(of: error))))")
            }
            return nil
        }
        let ended: @Sendable (XPCRichError) -> Void = { error in
            guard !cancellation.isRequested.load(ordering: .acquiring) else { return }
            log.warning("The connection to the engine was interrupted: \(.public(error.debugDescription))")
            onInterruption()
        }
        self.cancellation = cancellation
        if let peerRequirement {
            session = try XPCSession(
                xpcService: engineServiceName, requirement: peerRequirement, incomingMessageHandler: receive,
                cancellationHandler: ended)
        } else {
            session = try XPCSession(
                xpcService: engineServiceName, incomingMessageHandler: receive, cancellationHandler: ended)
        }
    }

    deinit {
        // Releasing an active session ends the process with a trap (ADR 0001).
        cancel()
    }

    func send(_ request: Request, id: RequestID, reply: @escaping @Sendable (Result<Reply, any Error>) -> Void) {
        do {
            // XPC calls the handler once, also when the connection breaks. It does not call it when `send` throws.
            try session.send(Message(RequestMessage(id: id, request: request))) {
                (result: Result<Message<Reply>, any Error>) in
                reply(result.map(\.body))
            }
        } catch {
            reply(.failure(error))
        }
    }

    /// More than one call is fine. XPC ends the session only when the replies that are outstanding have arrived: a
    /// waiting `send` still gets its reply, and the engine does not see the session end before that.
    func cancel() {
        guard !cancellation.isRequested.exchange(true, ordering: .acquiringAndReleasing) else { return }
        session.cancel(reason: "Closed by the app")
    }
}

/// `XPCReceivedMessage` is not Sendable. This is safe because the handler does not use the message after it made this, and
/// a request is answered exactly once, so only one thread ever touches it.
private struct PendingAnswer: @unchecked Sendable {
    private let message: XPCReceivedMessage

    init(_ message: XPCReceivedMessage) {
        self.message = message
    }

    func send(_ answer: EngineRequestAnswer) {
        switch answer {
        case .credential(let reply): message.reply(Message(reply))
        case .hostKey(let decision): message.reply(Message(decision))
        case .certificate(let decision): message.reply(Message(decision))
        }
    }
}

private final class Cancellation: Sendable {
    let isRequested = Atomic(false)
}
