import NIOCore
import NIOPosix
import VFS

/// `ControlHandler` for code outside its event loop.
struct ControlConnection: Sendable {
    private let loop: any EventLoop
    private let handler: NIOLoopBoundBox<ControlHandler>

    init() {
        loop = MultiThreadedEventLoopGroup.singleton.next()
        handler = .makeBoxSendingValue(ControlHandler(loop: loop), eventLoop: loop)
    }

    func open(host: String, port: UInt16) async throws {
        try await loop.flatSubmit { [handler] in handler.value.open(host: host, port: Int(port)) }.get()
    }

    func startTLS(_ session: TLSSession) async throws {
        try await loop.flatSubmit { [handler] in handler.value.startTLS(session) }.get()
    }

    func reply() async throws -> Reply {
        try await loop.flatSubmit { [handler] in handler.value.reply() }.get()
    }

    func send(_ line: CommandLine) async throws -> Reply {
        try await loop.flatSubmit { [handler] in handler.value.send(line.bytes) }.get()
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
        let start = clock.now
        let timer = Task { [remaining] in
            try await clock.sleep(for: remaining)
            end(.timedOut)
        }
        defer {
            timer.cancel()
            remaining -= start.duration(to: clock.now)
        }
        do {
            return try await withTaskCancellationHandler(operation: body, onCancel: { end(.connectionLost) })
        } catch {
            throw Task.isCancelled ? VFSError.cancelled : error
        }
    }
}

/// One command with its line end.
struct CommandLine: Sendable {
    let bytes: ByteBuffer

    init(_ command: StaticString) {
        bytes = ByteBuffer(string: "\(command)\r\n")
    }

    /// nil if the argument has a line break, which would start a second command.
    init?(_ command: String, _ argument: some Collection<UInt8>) {
        guard !argument.contains(where: { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }) else { return nil }
        var bytes = ByteBuffer(string: command + " ")
        bytes.writeBytes(argument)
        bytes.writeString("\r\n")
        self.bytes = bytes
    }
}
