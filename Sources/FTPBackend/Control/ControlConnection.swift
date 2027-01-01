import NIOCore
import NIOPosix
import VFS

/// `ControlHandler` for code outside its event loop.
struct ControlConnection: Sendable {
    /// The loop of the control connection. Its data connections run on it too.
    let loop: any EventLoop
    private let handler: NIOLoopBoundBox<ControlHandler>

    init() {
        loop = MultiThreadedEventLoopGroup.singleton.next()
        handler = .makeBoxSendingValue(ControlHandler(loop: loop), eventLoop: loop)
    }

    func open(host: String, port: UInt16) async throws {
        try await loop.flatSubmit { [handler] in handler.value.open(host: host, port: Int(port)) }.get()
    }

    /// With a verifier, returns when the certificate has come. Nothing may be sent before `certificateAccepted()`.
    func startTLS(_ session: TLSSession) async throws {
        try await loop.flatSubmit { [handler] in handler.value.startTLS(session) }.get()
    }

    /// Waits for the verifier, if there is one. Without a time limit, because the user may be asked. A cancellation ends
    /// the connection.
    func certificateAccepted() async throws {
        do {
            try await withTaskCancellationHandler {
                try await loop.flatSubmit { [handler] in handler.value.certificateAccepted() }.get()
            } onCancel: {
                end(.connectionLost)
            }
        } catch {
            throw Task.isCancelled ? VFSError.cancelled : error
        }
    }

    func reply() async throws -> Reply {
        try await loop.flatSubmit { [handler] in handler.value.reply() }.get()
    }

    func send(_ line: CommandLine) async throws -> Reply {
        try await loop.flatSubmit { [handler] in handler.value.send(line.bytes) }.get()
    }

    /// Both ends of the socket. Fails with the error that ended the connection.
    func addresses() async throws -> (local: SocketAddress, peer: SocketAddress) {
        try await loop.flatSubmit { [handler] in handler.value.addresses() }.get()
    }

    /// Sends a command that starts a transfer. `first` is the first reply, a preliminary one (`1xx`) included. `last` is
    /// the final reply; if `first` is already final it is the same one. `last` fails with the error that ends the
    /// connection.
    func start(_ line: CommandLine) async throws -> (first: Reply, last: EventLoopFuture<Reply>) {
        try await loop.flatSubmit { [handler] in handler.value.start(line.bytes) }.get()
    }

    /// Sends `NOOP` if a transfer is running (its `1xx` has come and its final reply has not) and fewer than two are
    /// unanswered.
    func sendKeepAlive() {
        loop.execute { [handler] in handler.value.sendKeepAlive() }
    }

    /// The user has logged in: from now on a `421` means that the connection is lost.
    func loggedIn() {
        loop.execute { [handler] in handler.value.isLoggedIn = true }
    }

    func end(_ error: VFSError, politely: Bool = false) {
        loop.execute { [handler] in handler.value.end(error, politely: politely) }
    }

    /// Ends the connection when `limit` runs out or the task is cancelled, so that every wait in `body` fails. Only
    /// the cancelled caller gets `cancelled`; for everyone else the connection is lost.
    func limited<T: Sendable>(
        to limit: Duration, by clock: any Clock<Duration>, isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        var remaining = limit
        return try await limited(to: &remaining, by: clock, body)
    }

    /// Takes the time that `body` needs off `remaining`, for a limit with a pause in it.
    func limited<T: Sendable, C: Clock<Duration>>(
        to remaining: inout Duration, by clock: C, isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        try await withLimit(
            &remaining, by: clock, ending: { end($0 == .cancelled ? .connectionLost : $0) }, body)
    }
}

/// Calls `end` with `timedOut` when `limit` runs out and with `cancelled` when the task is cancelled. It must make
/// every wait in `body` fail. When `limit` runs out and `isMoving` is true, it starts again.
func withLimit<T: Sendable>(
    _ limit: Duration, by clock: any Clock<Duration>, isolation: isolated (any Actor)? = #isolation,
    unless isMoving: @escaping @Sendable () async -> Bool = { false },
    ending end: @escaping @Sendable (VFSError) -> Void, _ body: () async throws -> T
) async throws -> T {
    var remaining = limit
    return try await withLimit(&remaining, by: clock, unless: isMoving, ending: end, body)
}

/// Takes the time that `body` needs off `remaining`.
func withLimit<T: Sendable, C: Clock<Duration>>(
    _ remaining: inout Duration, by clock: C, isolation: isolated (any Actor)? = #isolation,
    unless isMoving: @escaping @Sendable () async -> Bool = { false },
    ending end: @escaping @Sendable (VFSError) -> Void, _ body: () async throws -> T
) async throws -> T {
    let start = clock.now
    let timer = Task { [remaining] in
        repeat { try await clock.sleep(for: remaining) } while await isMoving()
        try Task.checkCancellation()
        end(.timedOut)
    }
    defer {
        timer.cancel()
        remaining -= start.duration(to: clock.now)
    }
    do {
        return try await withTaskCancellationHandler(operation: body, onCancel: { end(.cancelled) })
    } catch {
        throw Task.isCancelled ? VFSError.cancelled : error
    }
}

/// One command with its line end.
struct CommandLine: Sendable {
    let bytes: ByteBuffer

    init(_ command: StaticString) {
        bytes = ByteBuffer(string: "\(command)\r\n")
    }

    /// nil if the argument has a line break, which would start a second command.
    init?(_ command: String, _ argument: (some Collection<UInt8>)?) {
        var bytes = ByteBuffer(string: command)
        if let argument {
            let lineBreak = [UInt8(ascii: "\r"), UInt8(ascii: "\n")]
            guard !argument.contains(where: lineBreak.contains) else { return nil }
            bytes.writeString(" ")
            bytes.writeBytes(argument)
        }
        bytes.writeString("\r\n")
        self.bytes = bytes
    }
}
