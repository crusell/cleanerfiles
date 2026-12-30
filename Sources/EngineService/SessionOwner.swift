import Diagnostics
import EngineProtocol
import Synchronization
import XPC

private let log = Log(.engineService)

/// The one owner of the XPC sessions. It holds each until it is cancelled, because releasing an active `XPCSession`
/// ends the process with a trap (ADR 0001, "Spike result").
final class SessionOwner: Sendable {
    private let engine: Engine
    private let requirement: XPCPeerRequirement?
    private let idleExit: IdleExit
    private let peers = Mutex<[ObjectIdentifier: XPCPeer]>([:])

    var peerCount: Int { peers.withLock { $0.count } }

    /// `onIdle` has the rules of `IdleExit`. `EngineHost.run` always passes `EngineHost.peerRequirement`.
    init(
        engine: Engine, requirement: XPCPeerRequirement?, grace: Duration = .seconds(2),
        onIdle: @escaping @Sendable () -> Void
    ) {
        self.engine = engine
        self.requirement = requirement
        idleExit = IdleExit(
            grace: grace, isWorking: { [jobs = engine.jobs] in await jobs.isWorking() },
            beginShutdown: { [jobs = engine.jobs] in jobs.beginShutdown() }, onIdle: onIdle)
    }

    func accept(_ request: XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision {
        request.accept { session in
            // An accepted session does not inherit the requirement of the listener. It is not active yet.
            if let requirement { session.setPeerRequirement(requirement) }
            let peer = XPCPeer(session, engine: engine) { [self] in close($0) }
            // First, so that an idle exit that is under way does not end the process with this session in it.
            idleExit.sessionOpened()
            peers.withLock { $0[ObjectIdentifier(peer)] = peer }
            return peer
        }
    }

    /// The session is already cancelled.
    private func close(_ peer: XPCPeer) {
        peers.withLock { $0[ObjectIdentifier(peer)] = nil }
        idleExit.sessionClosed()
    }
}

/// The engine's end of one XPC session.
private final class XPCPeer: XPCPeerHandler {
    private let session: EngineSession
    private let onClose: @Sendable (XPCPeer) -> Void

    init(_ xpc: XPCSession, engine: Engine, onClose: @escaping @Sendable (XPCPeer) -> Void) {
        session = engine.makeSession(transport: XPCTransport(xpc))
        self.onClose = onClose
    }

    /// Synchronous up to `EngineSession.receive`, which keeps the requests in order.
    func handleIncomingRequest(_ message: XPCReceivedMessage) -> (any Encodable)? {
        let request: RequestMessage
        do {
            request = try message.decode(as: Message<RequestMessage>.self).body
        } catch {
            // The error can quote the message.
            log.error("Refused a message that could not be read: \(.public(String(reflecting: type(of: error))))")
            return Message(
                Reply.failure(.protocolViolation(detail: "The engine cannot read this message or its version.")))
        }
        let answer = PendingReply(message)
        session.receive(request) { answer.send($0) }
        return nil
    }

    /// The other side has gone, or did not meet the requirement.
    func handleCancellation(error: XPCRichError) {
        session.end()
        onClose(self)
    }
}

/// `XPCReceivedMessage` is not Sendable. This is safe because the peer does not use the message after it made this,
/// and `EngineSession` replies exactly once, so only one thread ever touches it.
private struct PendingReply: @unchecked Sendable {
    private let message: XPCReceivedMessage

    init(_ message: XPCReceivedMessage) {
        self.message = message
    }

    func send(_ reply: Reply) {
        message.reply(Message(reply))
    }
}

private final class XPCTransport: EngineTransport {
    private let xpc: XPCSession
    private let hasFailed = Atomic(false)

    init(_ xpc: XPCSession) {
        self.xpc = xpc
    }

    /// Requests that are being cancelled can still send for a moment after the app has gone.
    func send(_ message: EngineMessage) {
        do {
            try xpc.send(Message(message))
        } catch {
            guard !hasFailed.exchange(true, ordering: .relaxed) else { return }
            log.warning("Could not send to the app: \(.public(String(reflecting: type(of: error))))")
        }
    }

    func ask<Answer: Codable & Sendable>(
        _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void
    ) {
        do {
            // XPC calls the handler once, also when the connection breaks. It does not call it when `send` throws.
            try xpc.send(Message(EngineMessage.request(id: id, request))) {
                (result: Result<Message<Answer>, any Error>) in
                reply(result.map(\.body))
            }
        } catch {
            reply(.failure(error))
        }
    }
}
