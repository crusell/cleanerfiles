import NIOCore
import NIOPosix
import VFS

/// `DataHandler` for code outside its event loop: one data connection, which carries one file or one listing. It has no
/// time limits of its own: `end(_:)` makes every wait fail.
struct DataConnection: Sendable {
    enum Direction { case download, upload }

    let loop: any EventLoop
    let handler: NIOLoopBoundBox<DataHandler>

    init(_ direction: Direction, on loop: any EventLoop) {
        self.loop = loop
        handler = .makeBoxSendingValue(DataHandler(direction, loop: loop), eventLoop: loop)
    }

    /// Passive mode.
    func connect(to address: SocketAddress) async throws {
        try await loop.flatSubmit { [handler] in handler.value.connect(to: address) }.get()
    }

    /// Active mode: listens on a port that the kernel chooses on `address` (its port is ignored) and returns the port.
    /// Only a connection from the IP address of `peer` is accepted, and only one.
    func listen(on address: SocketAddress, for peer: SocketAddress) async throws -> Int {
        try await loop.flatSubmit { [handler] in handler.value.listen(on: address, for: peer) }.get()
    }

    /// Waits until the connection is open. Returns at once after `connect`.
    func opened() async throws {
        try await loop.flatSubmit { [handler] in handler.value.opened() }.get()
    }

    /// Download: the next bytes, at most 64 KiB. nil only at an orderly end of the connection.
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

    /// Upload: closes the connection in order after every write was flushed.
    func finish() async throws {
        try await loop.flatSubmit { [handler] in handler.value.finish() }.get()
    }

    /// Closes the socket, the listener and every attempt at once. The first error stays, and every later call fails with
    /// it. Does nothing once `finish()` has closed the connection; before that it also fails a `finish()` that is
    /// waiting.
    func end(_ error: VFSError) {
        // On the loop it must not wait for a later turn, in which bytes or an end could come first.
        if loop.inEventLoop {
            handler.value.end(error)
        } else {
            loop.execute { [handler] in handler.value.end(error) }
        }
    }
}
