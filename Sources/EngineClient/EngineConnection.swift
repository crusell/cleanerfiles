import Diagnostics
import EngineProtocol
import Foundation
import Synchronization
import VFS
import XPC

private let log = Log(.engineClient)

/// Owns one `XPCSession` to the engine and cancels it before releasing it. A dead connection stays dead: make a new one.
/// Keep the object as long as events are expected, also after the last reply.
public final class EngineConnection: Sendable {
    private let session: XPCSession
    private let cancellation: Cancellation

    /// Both closures are called on the session's queue. `onInterruption` is not called for a `cancel` of this object.
    public init(
        onEvent: @escaping @Sendable (EngineEvent) -> Void = { _ in },
        onInterruption: @escaping @Sendable () -> Void = {}
    ) throws {
        // The handlers must not hold `self`: the session holds them, and `self` holds the session.
        let cancellation = Cancellation()
        let receive: @Sendable (XPCReceivedMessage) -> (any Encodable)? = { message in
            do {
                switch try message.decode(as: Message<EngineMessage>.self).body {
                case .event(let event): onEvent(event)
                case .request: log.warning("Ignored a request of the engine, which this version cannot answer")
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

    /// A `.failure` reply is thrown as its `VFSError`.
    public func send(_ request: Request, id: RequestID = RequestID()) async throws -> Reply {
        let message = Message(RequestMessage(id: id, request: request))
        let reply: Reply = try await withCheckedThrowingContinuation { continuation in
            do {
                // XPC calls the handler once, also when the connection breaks. It does not call it when `send` throws.
                try session.send(message) { (result: Result<Message<Reply>, any Error>) in
                    continuation.resume(with: result.map(\.body))
                }
            } catch {
                continuation.resume(throwing: error)
            }
        }
        if case .failure(let error) = reply { throw error }
        return reply
    }

    public func hello(_ hello: Hello) async throws -> HelloReply {
        switch try await send(.hello(hello)) {
        case .hello(let reply): return reply
        default: throw VFSError.protocolViolation(detail: "The engine gave a wrong kind of reply to hello.")
        }
    }

    /// More than one call is fine. XPC ends the session only when the replies that are outstanding have arrived: a
    /// waiting `send` still gets its reply, and the engine does not see the session end before that.
    public func cancel() {
        guard !cancellation.isRequested.exchange(true, ordering: .acquiringAndReleasing) else { return }
        session.cancel(reason: "Closed by the app")
    }
}

private final class Cancellation: Sendable {
    let isRequested = Atomic(false)
}
