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

    func send(_ line: ByteBuffer) async throws -> Reply {
        try await loop.flatSubmit { [handler] in handler.value.send(line) }.get()
    }

    /// The user has logged in: from now on a `421` means that the connection is lost.
    func loggedIn() {
        loop.execute { [handler] in handler.value.isLoggedIn = true }
    }

    func end(_ error: VFSError, politely: Bool = false) {
        loop.execute { [handler] in handler.value.end(error, politely: politely) }
    }

    /// Ends the connection when `limit` runs out or the task is cancelled, so that every wait in `body` fails.
    func limited<T: Sendable>(
        to limit: Duration, by clock: any Clock<Duration>, isolation: isolated (any Actor)? = #isolation,
        _ body: () async throws -> T
    ) async throws -> T {
        let timer = Task {
            try await clock.sleep(for: limit)
            end(.timedOut)
        }
        defer { timer.cancel() }
        return try await withTaskCancellationHandler(operation: body, onCancel: { end(.cancelled) })
    }

    /// One command with its line end. nil if the argument has a line break, which would start a second command.
    static func line(_ command: String, _ argument: (some Collection<UInt8>)?) -> ByteBuffer? {
        var line = ByteBuffer(string: command)
        if let argument {
            guard !argument.contains(where: { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: "\n") }) else {
                return nil
            }
            line.writeInteger(UInt8(ascii: " "))
            line.writeBytes(argument)
        }
        line.writeString("\r\n")
        return line
    }
}
