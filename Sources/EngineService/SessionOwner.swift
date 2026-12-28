import Diagnostics
import EngineProtocol
import Synchronization
import XPC

private let log = Log(.engineService)

/// The one owner of the XPC sessions. It holds each until it is cancelled, because releasing an active `XPCSession`
/// ends the process with a trap (ADR 0001, "Spike result").
final class SessionOwner: Sendable {
    /// Apart from the owner, so that the `onIdle` of `idleExit` can reach the peers.
    final class Peers: Sendable {
        private let live = Mutex<[ObjectIdentifier: XPCPeer]>([:])

        var count: Int { live.withLock { $0.count } }

        fileprivate func insert(_ peer: XPCPeer) {
            live.withLock { $0[ObjectIdentifier(peer)] = peer }
        }

        /// False when the peer was removed before.
        fileprivate func remove(_ peer: XPCPeer) -> Bool {
            live.withLock { $0.removeValue(forKey: ObjectIdentifier(peer)) } != nil
        }

        /// Does not count the sessions as closed, because `onIdle` may not call `idleExit`.
        func cancelAll() {
            let peers = live.withLock { live in
                defer { live = [:] }
                return live.values
            }
            for peer in peers { peer.cancel() }
        }
    }

    private let engine: Engine
    private let requirement: XPCPeerRequirement?
    private let idleExit: IdleExit
    let peers: Peers

    /// `onIdle` has the rules of `IdleExit`. `EngineHost.run` always passes `EngineHost.peerRequirement`.
    init(
        engine: Engine, requirement: XPCPeerRequirement?, grace: Duration = .seconds(2),
        onIdle: @escaping @Sendable () -> Void
    ) {
        let peers = Peers()
        self.engine = engine
        self.requirement = requirement
        self.peers = peers
        idleExit = IdleExit(grace: grace) {
            peers.cancelAll()
            onIdle()
        }
    }

    func accept(_ request: XPCListener.IncomingSessionRequest) -> XPCListener.IncomingSessionRequest.Decision {
        request.accept { session in
            // An accepted session does not inherit the requirement of the listener. It is not active yet.
            if let requirement { session.setPeerRequirement(requirement) }
            let peer = XPCPeer(session, engine: engine) { [self] in close($0) }
            // First, so that an idle exit that is under way cannot cancel this session before it is active.
            idleExit.sessionOpened()
            peers.insert(peer)
            return peer
        }
    }

    /// The session is already cancelled. A peer that `cancelAll` removed is not counted again.
    private func close(_ peer: XPCPeer) {
        guard peers.remove(peer) else { return }
        idleExit.sessionClosed()
    }
}

/// The engine's end of one XPC session.
private final class XPCPeer: XPCPeerHandler {
    private let transport: XPCTransport
    private let session: EngineSession
    private let onClose: @Sendable (XPCPeer) -> Void

    init(_ xpc: XPCSession, engine: Engine, onClose: @escaping @Sendable (XPCPeer) -> Void) {
        transport = XPCTransport(xpc)
        session = engine.makeSession(transport: transport)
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

    func cancel() {
        session.end()
        transport.xpc.cancel(reason: "The engine is closing its sessions")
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
    let xpc: XPCSession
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
}
