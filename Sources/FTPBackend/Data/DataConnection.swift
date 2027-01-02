import NIOCore
import NIOPosix
import VFS

/// `DataHandler` for code outside its event loop: one data connection, which carries one file or one listing. It has no
/// time limits of its own: `end(_:)` makes every wait fail.
struct DataConnection: Sendable {
    enum Direction { case download, upload }

    let loop: any EventLoop
    let handler: NIOLoopBoundBox<DataHandler>

    /// For the decision whether a failed transfer may be repeated. Still valid after the connection has ended.
    struct State: Sendable, Equatable {
        /// The TCP connection was open once.
        var isConnected = false
        /// Download: a byte of the file has arrived. Upload: a byte was handed over for sending, sent or not.
        var hasCarriedData = false
        /// The server ended TLS with an alert.
        var hasAlert = false
    }

    /// With `tls`, which is the one of the control connection, nothing is sent or accepted in clear text. It has no
    /// default, so that nobody can forget it.
    init(_ direction: Direction, on loop: any EventLoop, tls: TLSSession?) {
        self.loop = loop
        handler = .makeBoxSendingValue(DataHandler(direction, loop: loop, tls: tls), eventLoop: loop)
    }

    /// Passive mode. Returns when TCP is open, also with TLS: the server answers the handshake only after the command.
    func connect(to address: SocketAddress) async throws {
        try await loop.flatSubmit { [handler] in handler.value.connect(to: address) }.get()
    }

    /// Active mode: listens on a port that the kernel chooses on `address` (its port is ignored) and returns the port.
    /// Only a connection from the IP address of `peer` is accepted, and only one.
    func listen(on address: SocketAddress, for peer: SocketAddress) async throws -> Int {
        try await loop.flatSubmit { [handler] in handler.value.listen(on: address, for: peer) }.get()
    }

    /// Waits until data can flow: TCP is open and, with TLS, the handshake has completed and the certificate was checked.
    func opened() async throws {
        try await loop.flatSubmit { [handler] in handler.value.opened() }.get()
    }

    func state() async -> State {
        (try? await loop.submit { [handler] in handler.value.state }.get()) ?? State()
    }

    /// Why the certificate was refused, with the error of the verifier if there is one. No reply of the server may hide
    /// it: the transfer would be repeated as if the connection had been lost.
    func certificateError() async -> VFSError? {
        try? await loop.submit { [handler] in handler.value.certificateError }.get()
    }

    /// Waits for the end of a TLS handshake that the server has begun. The certificate is known only then.
    func handshakeEnded() async {
        try? await loop.flatSubmit { [handler] in handler.value.handshakeEnded() }.get()
    }

    /// `end`, after a handshake that the server has begun. `opened()` then fails with `error`, unless the certificate is
    /// rejected.
    func endAfterHandshake(_ error: VFSError) {
        if loop.inEventLoop {
            handler.value.endAfterHandshake(error)
        } else {
            loop.execute { [handler] in handler.value.endAfterHandshake(error) }
        }
    }

    /// Download: the server has said that it failed. What it had sent can still be on its way, and ends by itself: then the
    /// reader gets `error` from the reply. Only if nothing comes for the time of `interval` does this end it.
    func endWhenIdle(_ error: VFSError, interval: Duration, by clock: any Clock<Duration>) {
        loop.execute { [self] in
            // Nothing can come yet, or nothing may.
            guard handler.value.isOpen else { return handler.value.endAfterHandshake(error) }
            _ = Task {
                repeat {
                    try await clock.sleep(for: interval)
                } while try await loop.submit { [handler] in handler.value.endIfIdle(error) }.get()
            }
        }
    }

    /// Download: the next bytes, at most 64 KiB, with TLS one record more. nil only at an orderly end of the
    /// connection, which with TLS is close_notify.
    func read() async throws -> ByteBuffer? {
        try await loop.flatSubmit { [handler] in handler.value.read() }.get()
    }

    /// Upload: returns when the kernel has taken all of `bytes`.
    func write(_ bytes: ByteBuffer) async throws {
        try await loop.flatSubmit { [handler] in handler.value.write(bytes) }.get()
    }

    /// Upload: whether the kernel has taken bytes since the last call or the last write.
    func hasMoved() async -> Bool {
        (try? await loop.submit { [handler] in handler.value.hasMoved() }.get()) ?? false
    }

    /// Upload: closes the connection in order after every write was flushed. With TLS that is close_notify and then the
    /// sending side of TCP; the socket closes when the server closes its side.
    func finish() async throws {
        try await loop.flatSubmit { [handler] in handler.value.finish() }.get()
    }

    /// Closes the socket, the listener and every attempt at once. The first error stays, and every later call fails with
    /// it. Once `finish()` has succeeded it stays a success; before that this also fails a `finish()` that is waiting.
    func end(_ error: VFSError) {
        // On the loop it must not wait for a later turn, in which bytes or an end could come first.
        if loop.inEventLoop {
            handler.value.end(error)
        } else {
            loop.execute { [handler] in handler.value.end(error) }
        }
    }
}

extension VFSError {
    var isCertificateRejection: Bool {
        if case .certificateRejected = self { true } else { false }
    }
}
