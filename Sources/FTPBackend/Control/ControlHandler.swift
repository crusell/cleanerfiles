import NIOCore
import NIOPosix
import NIOSSL
import VFS

/// The socket of a control connection and the replies that arrive on it. It is used on one event loop only.
///
/// The first error ends the connection, and every later call fails with that error. The server owes one reply for the
/// greeting, one for each command and one for each `NOOP` that is sent while a transfer runs. A reply that it does not
/// owe ends the connection too, or it would be taken for the answer to the next command.
final class ControlHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// Decides what a `421` means (protocols.md section 6.5).
    var isLoggedIn = false

    private let loop: any EventLoop
    private var error: VFSError?

    private var opening: EventLoopPromise<Void>?
    /// The sockets that are being connected, one for each address that was tried.
    private var attempts: [any Channel] = []
    private var context: ChannelHandlerContext?

    private var input = ByteBuffer()
    private var parser = ReplyParser()
    /// The reply to the greeting or to the command, not the ones to `NOOP` during a transfer.
    private var owesReply = true
    /// A greeting that arrived before anyone waited for it.
    private var unread: Reply?
    private var waiter: EventLoopPromise<Reply>?
    /// From its command to its final reply.
    private var transfer: Transfer?
    /// How many `NOOP` commands of a transfer the server has not answered. Some servers do it only after the transfer.
    private var unansweredNOOPs = 0

    /// The `1xx` of the transfer has come, and its final reply has not.
    private var isTransferring: Bool { transfer != nil && transfer?.first == nil }

    private struct Transfer {
        /// nil once the first reply has come. If the transfer still runs then, that was a preliminary one.
        var first: EventLoopPromise<Reply>?
        let last: EventLoopPromise<Reply>
        var hasSentNOOP = false
    }

    init(loop: any EventLoop) {
        self.loop = loop
    }

    // MARK: - Calls of the session

    /// Has no time limit of its own.
    func open(host: String, port: Int) -> EventLoopFuture<Void> {
        if let error { return loop.makeFailedFuture(error) }
        let opening = loop.makePromise(of: Void.self)
        self.opening = opening
        let handler = NIOLoopBound(self, eventLoop: loop)
        ClientBootstrap(group: loop)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            // Nothing may be read before this handler is in place.
            .channelOption(.autoRead, value: false)
            .connectTimeout(.hours(1))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try handler.value.add(channel) }
            }
            .connect(host: host, port: port)
            .whenComplete { handler.value.finishOpening($0, host: host) }
        return opening.futureResult
    }

    /// Fails with `protocolViolation` if the server has sent anything in clear text that was not asked for: it must
    /// not count as a part of the TLS session. What is sent from now on waits for the end of the handshake.
    func startTLS(_ session: TLSSession) -> EventLoopFuture<Void> {
        if let error { return loop.makeFailedFuture(error) }
        guard let context, unread == nil, input.readableBytes == 0, !parser.isInsideReply else {
            return failed(.protocolViolation(detail: "the FTP server sent clear text before TLS"))
        }
        do {
            try context.pipeline.syncOperations.addHandler(session.controlHandler(), position: .first)
            return loop.makeSucceededVoidFuture()
        } catch {
            return failed(Self.sessionError(error))
        }
    }

    /// Sends one line, end included, and waits for the reply to it.
    func send(_ line: ByteBuffer) -> EventLoopFuture<Reply> {
        if error == nil, let context {
            owesReply = true
            context.writeAndFlush(wrapOutboundOut(line), promise: nil)
        }
        return reply()
    }

    /// The reply that the server owes. Preliminary replies (`1xx`) are left out.
    func reply() -> EventLoopFuture<Reply> {
        // Before the error: a server can say why it refuses the client and hang up at once.
        if let reply = unread {
            unread = nil
            return loop.makeSucceededFuture(reply)
        }
        if let error { return loop.makeFailedFuture(error) }
        let waiter = loop.makePromise(of: Reply.self)
        self.waiter = waiter
        return waiter.futureResult
    }

    /// Sends a command that starts a transfer and waits for the first reply to it, a preliminary one included.
    func start(_ line: ByteBuffer) -> EventLoopFuture<(first: Reply, last: EventLoopFuture<Reply>)> {
        guard error == nil, let context else { return loop.makeFailedFuture(error ?? .connectionLost) }
        let first = loop.makePromise(of: Reply.self)
        // Made now, because the final reply can come in the same packet as the first one.
        let last = loop.makePromise(of: Reply.self)
        transfer = Transfer(first: first, last: last)
        owesReply = true
        context.writeAndFlush(wrapOutboundOut(line), promise: nil)
        return first.futureResult.map { [last = last.futureResult] in ($0, last) }
    }

    func sendKeepAlive() {
        guard let context, isTransferring, unansweredNOOPs < 2 else { return }
        transfer?.hasSentNOOP = true
        unansweredNOOPs += 1
        context.writeAndFlush(wrapOutboundOut(CommandLine("NOOP").bytes), promise: nil)
    }

    func addresses() -> EventLoopFuture<(local: SocketAddress, peer: SocketAddress)> {
        guard error == nil, let local = context?.localAddress, let peer = context?.remoteAddress else {
            return loop.makeFailedFuture(error ?? .connectionLost)
        }
        return loop.makeSucceededFuture((local, peer))
    }

    /// Closes the socket at once. With `politely`, TLS is closed first, which can take the server some seconds.
    func end(_ error: VFSError, politely: Bool = false) {
        guard self.error == nil else { return }
        self.error = error
        opening?.fail(error)
        opening = nil
        waiter?.fail(error)
        waiter = nil
        transfer?.first?.fail(error)
        transfer?.last.fail(error)
        transfer = nil
        for channel in attempts { channel.close(promise: nil) }
        // From its own context the close does not pass through the TLS handler, which would wait for the server.
        let tls = try? context?.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self)
        if let tls, !politely { tls.close(promise: nil) } else { context?.close(promise: nil) }
    }

    private func failed<T>(_ error: VFSError) -> EventLoopFuture<T> {
        end(error)
        return loop.makeFailedFuture(error)
    }

    // MARK: - Connecting

    private func add(_ channel: any Channel) throws {
        if let error { throw error }
        attempts.append(channel)
    }

    private func finishOpening(_ result: Result<any Channel, any Error>, host: String) {
        attempts = []
        switch result {
        case .success(let channel):
            guard error == nil else { return channel.close(promise: nil) }
            do {
                try channel.pipeline.syncOperations.addHandler(self)
                channel.setOption(.autoRead, value: true).whenFailure { _ in channel.close(promise: nil) }
                opening?.succeed()
                opening = nil
            } catch {
                channel.close(promise: nil)
                end(.connectionLost)
            }
        case .failure(let error):
            end(Self.connectError(error, host: host))
        }
    }

    // MARK: - Events of the channel

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard error == nil else { return }
        var bytes = unwrapInboundIn(data)
        input.writeBuffer(&bytes)
        do {
            while error == nil, let reply = try parser.decode(buffer: &input) { receive(reply) }
            input.discardReadBytes()
        } catch {
            end(Self.sessionError(error))
        }
    }

    private func receive(_ reply: Reply) {
        // Also comes unasked, when the server closes an idle connection.
        if reply.code == 421 { return end(isLoggedIn ? .connectionLost : .serverBusy) }
        // The server answers in order: what a transfer left unanswered comes before the reply to the next command.
        if !isTransferring, unansweredNOOPs > 0 {
            if reply.code >= 200 { unansweredNOOPs -= 1 }
            return
        }
        guard owesReply else { return end(.protocolViolation(detail: "FTP reply without a command")) }
        guard reply.code >= 200 else {
            let first = transfer?.first
            transfer?.first = nil
            first?.succeed(reply)
            return
        }
        if isTransferring, transfer?.hasSentNOOP == true, ![226, 250].contains(reply.code) {
            let isSuccess = reply.code < 300
            if unansweredNOOPs > 0, isSuccess || (500...503).contains(reply.code) {
                unansweredNOOPs -= 1
                return
            }
            // The failure of the transfer was taken for the answer to NOOP.
            if isSuccess { return end(.protocolViolation(detail: "FTP reply without a command")) }
        }
        owesReply = false
        if let transfer {
            self.transfer = nil
            transfer.first?.succeed(reply)
            transfer.last.succeed(reply)
        } else if let waiter {
            self.waiter = nil
            waiter.succeed(reply)
        } else {
            unread = reply
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        end(.connectionLost)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        end(Self.sessionError(error))
    }

    // MARK: - Errors

    private static func connectError(_ error: any Error, host: String) -> VFSError {
        guard let failure = error as? NIOConnectionError else { return sessionError(error) }
        // One of the two address lookups can fail although the host has an address.
        guard !failure.connectionErrors.isEmpty else { return .hostNotFound(host) }
        let errors = failure.connectionErrors.compactMap { $0.error as? IOError }
        if errors.contains(where: { $0.errnoCode == ECONNREFUSED }) { return .connectionRefused }
        guard let first = errors.first else { return .connectionLost }
        if first.errnoCode == ETIMEDOUT { return .timedOut }
        return .other(domain: "network", code: Int(first.errnoCode), message: first.description)
    }

    private static func sessionError(_ error: any Error) -> VFSError {
        let unverified = VFSError.certificateRejected(reason: "the certificate could not be verified")
        switch error {
        case let error as VFSError:
            return error
        case NIOSSLError.unableToValidateCertificate, NIOSSLError.noCertificateToValidate:
            return unverified
        case NIOSSLError.handshakeFailed(.sslError(let stack)):
            if stack.contains(.eofDuringHandshake) { return .connectionLost }
            let text = stack.map(\.description).joined()
            if text.contains("CERTIFICATE_VERIFY_FAILED") { return unverified }
            // Found by us or reported by the server.
            if text.contains("UNSUPPORTED_PROTOCOL") || text.contains("PROTOCOL_VERSION") {
                return .certificateRejected(reason: "TLS version")
            }
            return .other(domain: "tls", code: 0, message: "TLS handshake failed")
        case let error as NIOSSLExtraError:
            if error == .failedToValidateHostname { return unverified }
            return .other(domain: "tls", code: 0, message: "TLS could not be started")
        default:
            return .connectionLost
        }
    }
}
