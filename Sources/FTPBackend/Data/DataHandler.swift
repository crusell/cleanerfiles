import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import VFS

/// The socket of a data connection. It is used on one event loop only.
///
/// The first error ends the connection, and every later call fails with that error.
final class DataHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    private static let pieceSize = 64 * 1024

    private let direction: DataConnection.Direction
    private let loop: any EventLoop
    private let tls: TLSSession?
    private let certificateCheck = CertificateCheck()
    private(set) var error: VFSError?

    private var listener: (any Channel)?
    private(set) var context: ChannelHandlerContext?
    private let connecting: EventLoopPromise<Void>
    private let opening: EventLoopPromise<Void>
    /// `opening` has succeeded.
    private(set) var isOpen = false
    private(set) var state = DataConnection.State()

    /// Download: what has arrived and was not asked for yet. While the server has not closed the connection this is at
    /// most one piece, with TLS two, because NIOSSL goes on reading until it has delivered data. When the server has
    /// closed it, NIO reads all that the kernel still holds, whether it was asked to or not; the receive buffer of the
    /// kernel is the limit then.
    private(set) var held = CircularBuffer<ByteBuffer>()
    private var reader: EventLoopPromise<ByteBuffer?>?
    /// Download: a piece has arrived since the last `endIfIdle`.
    private var hasArrived = false
    /// Download: the server has closed the connection in order.
    private(set) var isAtEnd = false
    /// The server has begun its part of the TLS handshake.
    fileprivate var hasServerHello = false
    /// What ends the connection when the TLS handshake that is under way has ended.
    private(set) var errorAfterHandshake: VFSError?
    /// Upload: what the kernel had not taken at the last look.
    private var unsent = 0
    /// Upload: `finish()` has closed the connection.
    private var isFinished = false

    init(_ direction: DataConnection.Direction, loop: any EventLoop, tls: TLSSession?) {
        self.direction = direction
        self.loop = loop
        self.tls = tls
        connecting = loop.makePromise()
        opening = loop.makePromise()
    }

    // MARK: - Opening

    /// Does not wait for TLS.
    func connect(to address: SocketAddress) -> EventLoopFuture<Void> {
        if let error { return loop.makeFailedFuture(error) }
        let handler = NIOLoopBound(self, eventLoop: loop)
        ClientBootstrap(group: loop)
            .connectTimeout(.hours(1))
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try handler.value.install(in: channel) }
            }
            .connect(to: address)
            .whenFailure { handler.value.fail(dataError($0)) }
        return connecting.futureResult
    }

    func listen(on address: SocketAddress, for peer: SocketAddress) -> EventLoopFuture<Int> {
        if let error { return loop.makeFailedFuture(error) }
        var address = address
        address.port = 0
        let handler = NIOLoopBound(self, eventLoop: loop)
        return ServerBootstrap(group: loop)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    // The error closes this connection only; the listener goes on.
                    guard let caller = channel.remoteAddress?.ipAddress, caller == peer.ipAddress else {
                        throw VFSError.connectionLost
                    }
                    try handler.value.install(in: channel)
                }
            }
            .bind(to: address)
            .assumeIsolated()
            .flatMapThrowing { try self.startListening($0) }
            .flatMapErrorThrowing { throw self.fail(dataError($0)) }
            .nonisolated()
    }

    private func startListening(_ channel: any Channel) throws -> Int {
        guard error == nil, let port = channel.localAddress?.port else {
            channel.close(promise: nil)
            throw VFSError.connectionLost
        }
        listener = channel
        return port
    }

    /// For both modes. The channel is not active yet, so nothing is read before this handler is in place.
    private func install(in channel: any Channel) throws {
        if let error { throw error }
        // Two connections can wait when the listener looks. The error closes the second one only.
        guard context == nil else { throw VFSError.connectionLost }
        let options = channel.syncOptions
        // Tells an orderly end from every other way in which a connection closes.
        try options?.setOption(.allowRemoteHalfClosure, value: true)
        // On an upload, so that a server that closes the connection is noticed.
        try options?.setOption(.autoRead, value: direction == .upload)
        try options?.setOption(.maxMessagesPerRead, value: 1)
        try options?.setOption(.recvAllocator, value: FixedSizeRecvByteBufferAllocator(capacity: Self.pieceSize))
        // In front, so that no byte passes without TLS. In active mode the client is still the TLS client.
        if let tls {
            try channel.pipeline.syncOperations.addHandlers(ServerHello(self), tls.dataHandler(certificateCheck))
        }
        try channel.pipeline.syncOperations.addHandler(self)
    }

    /// Why the certificate was refused.
    var certificateError: VFSError? {
        certificateCheck.refusal ?? (error?.isCertificateRejection == true ? error : nil)
    }

    func opened() -> EventLoopFuture<Void> {
        // The connection can have been opened before the error.
        if let error { return loop.makeFailedFuture(error) }
        return opening.futureResult
    }

    /// Succeeds when no TLS handshake is under way: at once if the server has not begun it, or else when it has ended in
    /// whatever way.
    func handshakeEnded() -> EventLoopFuture<Void> {
        guard hasServerHello, error == nil else { return loop.makeSucceededVoidFuture() }
        return opening.futureResult.recover { _ in }
    }

    /// `end`, but not before the certificate is known if the server has begun its part of the handshake. No byte of the
    /// file passes in between.
    func endAfterHandshake(_ error: VFSError) {
        guard hasServerHello, !isOpen, self.error == nil else { return end(error) }
        errorAfterHandshake = error
    }

    /// Download: `end`, if a reader has waited since the last call and nothing has come. False when the data has ended, in
    /// this way or another.
    func endIfIdle(_ error: VFSError) -> Bool {
        guard self.error == nil, !isAtEnd else { return false }
        defer { hasArrived = false }
        if reader == nil || hasArrived { return true }
        end(error)
        return false
    }

    // MARK: - Transfer

    func read() -> EventLoopFuture<ByteBuffer?> {
        // Before the error: these bytes arrived before it.
        if let piece = held.popFirst() { return loop.makeSucceededFuture(piece) }
        if let error { return loop.makeFailedFuture(error) }
        if isAtEnd { return loop.makeSucceededFuture(nil) }
        let reader = loop.makePromise(of: ByteBuffer?.self)
        self.reader = reader
        context?.read()
        return reader.futureResult
    }

    func write(_ bytes: ByteBuffer) -> EventLoopFuture<Void> {
        if let error { return loop.makeFailedFuture(error) }
        guard let context else { return loop.makeFailedFuture(VFSError.connectionLost) }
        // Now, because the bytes can be on their way although the write fails later.
        if bytes.readableBytes > 0 { state.hasCarriedData = true }
        let written = loop.makePromise(of: Void.self)
        context.writeAndFlush(wrapOutboundOut(bytes), promise: written)
        // After the part that the kernel took at once.
        _ = hasMoved()
        return written.futureResult
            .assumeIsolated()
            .flatMapErrorThrowing { throw self.fail(dataError($0)) }
            .nonisolated()
    }

    /// Upload: whether the kernel has taken bytes since the last call or the last write.
    func hasMoved() -> Bool {
        let before = unsent
        unsent = (try? context?.channel.syncOptions?.getOption(.bufferedWritableBytes)) ?? 0
        return unsent < before
    }

    func finish() -> EventLoopFuture<Void> {
        if isFinished { return loop.makeSucceededVoidFuture() }
        // Succeeds after every write before it.
        return write(ByteBuffer())
            .assumeIsolated()
            .flatMapThrowing {
                self.isFinished = true
                // A full close of NIOSSL would close the socket after 5 s, although close_notify can still be waiting.
                self.context?.close(mode: self.tls == nil ? .all : .output, promise: nil)
            }
            .nonisolated()
    }

    func end(_ error: VFSError) {
        held.removeAll()
        isAtEnd = false
        fail(error)
        // Also after `finish()`, when the socket still waits for the server.
        context?.closeWithoutTLS()
    }

    /// Closes everything. Returns the error that stays, which is the first one.
    @discardableResult
    private func fail(_ error: VFSError) -> VFSError {
        if let first = self.error { return first }
        guard !isAtEnd, !isFinished else { return error }
        // The refusal of the certificate goes before everything. The other one came before the time ran out.
        let error = certificateCheck.refusal ?? (error == .timedOut ? errorAfterHandshake ?? error : error)
        self.error = error
        certificateCheck.end()
        listener?.close(promise: nil)
        listener = nil
        context?.closeWithoutTLS()
        connecting.fail(error)
        opening.fail(error)
        reader?.fail(error)
        reader = nil
        return error
    }

    // MARK: - Events of the channel

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
    }

    func channelActive(context: ChannelHandlerContext) {
        listener?.close(promise: nil)
        listener = nil
        state.isConnected = true
        connecting.succeed()
        if tls == nil {
            isOpen = true
            opening.succeed()
        } else if direction == .download {
            // Without autoRead nobody else asks for the answer to the handshake.
            context.read()
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard direction == .download, error == nil else { return }
        state.hasCarriedData = true
        hasArrived = true
        let piece = unwrapInboundIn(data)
        if let reader {
            self.reader = nil
            reader.succeed(piece)
        } else {
            held.append(piece)
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent { return handshakeCompleted(context) }
        // With TLS this is close_notify, or the end of TCP right after the error `uncleanShutdown`.
        guard case ChannelEvent.inputClosed = event else { return context.fireUserInboundEventTriggered(event) }
        guard direction == .download, error == nil else {
            fail(.connectionLost)
            return
        }
        isAtEnd = true
        context.close(promise: nil)
        reader?.succeed(nil)
        reader = nil
    }

    private func handshakeCompleted(_ context: ChannelHandlerContext) {
        guard error == nil else { return }
        do {
            let handler = try context.pipeline.syncOperations.handler(type: NIOSSLClientHandler.self)
            try tls?.checkDataConnection(handler)
            if let errorAfterHandshake { return end(errorAfterHandshake) }
            isOpen = true
            opening.succeed()
        } catch {
            fail(dataError(error))
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(.connectionLost)
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        // Even if it is not the first error.
        // After the reply it says nothing about the TLS session.
        if errorAfterHandshake == nil, isAlertFromServer(error) { state.hasAlert = true }
        let error = dataError(error)
        // Only a rejected certificate says more than what came before the end of the handshake.
        if case .certificateRejected = error { fail(error) } else { fail(errorAfterHandshake ?? error) }
    }
}

/// In front of the TLS handler, which does not tell when the server begins the handshake.
private final class ServerHello: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let handler: DataHandler

    init(_ handler: DataHandler) { self.handler = handler }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        handler.hasServerHello = true
        context.fireChannelRead(data)
    }
}
