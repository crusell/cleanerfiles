import NIOCore
import NIOSSL
import Synchronization
import TestSupport

@testable import FTPBackend

/// The control connection of an FTPS server. The transcript server of `TestSupport` has no TLS.
final class FTPSServer: Sendable {
    struct Line: Equatable {
        let text: String
        let isEncrypted: Bool
    }

    /// What a hook lets the server do with a command instead of what it does anyway.
    enum Answer {
        case reply(String)
        /// From this command on the server answers nothing, not even the end of TLS.
        case silence
    }

    /// Gets the number of the control connection, from 0, and the command. nil is nothing special.
    typealias Hook = @Sendable (_ connection: Int, _ command: String) -> Answer?

    private let received = Recorder<Line>()
    private let receivedByConnection = Mutex<[[Line]]>([])
    private let ended = Mutex(false)
    private let channels = Mutex<[any Channel]>([])
    private let hook: Hook

    /// Every other command is accepted. After `lastCommand` the server answers nothing, not even the end of TLS.
    init(refusing refused: Set<String> = [], silentAfter lastCommand: String? = nil) {
        hook = { _, command in
            if command == lastCommand { return .silence }
            return refused.contains(command) ? .reply("534 Refused") : nil
        }
    }

    init(answering hook: @escaping Hook) {
        self.hook = hook
    }

    /// Whether the client has closed the socket. Only for a server that has fallen silent.
    var hasEnded: Bool { ended.withLock { $0 } }

    var lines: [Line] { received.values }

    /// The same lines, for each control connection that the server has accepted.
    var linesByConnection: [[Line]] { receivedByConnection.withLock { $0 } }

    /// Closes the socket of every control connection, without the end of TLS.
    func closeConnections() {
        for channel in channels.withLock({ $0 }) {
            channel.eventLoop.execute {
                // From there the close does not pass through the TLS handler.
                let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self)
                if let tls { tls.close(promise: nil) } else { channel.close(promise: nil) }
            }
        }
    }

    /// Runs `body` while this server listens. With `isImplicit` it reads nothing any more once `silence` is set.
    func run(
        isImplicit: Bool, version: TLSVersion = .tlsv13, certificateNames: String? = nil, silence: Flag? = nil,
        _ body: (TLSServer) async throws -> Void
    ) async throws {
        try await TLSServer.with(
            version, certificateNames: certificateNames,
            accept: { channel, context in
                let pipeline = channel.pipeline.syncOperations
                self.channels.withLock { $0.append(channel) }
                if let silence { try pipeline.addHandler(Silence(server: self, when: silence)) }
                if isImplicit { try pipeline.addHandler(NIOSSLServerHandler(context: context)) }
                let number = self.receivedByConnection.withLock { connections in
                    connections.append([])
                    return connections.count - 1
                }
                let handler = Handler(server: self, number: number, context: context, isEncrypted: isImplicit)
                try pipeline.addHandler(handler)
            }, body)
    }

    private func answer(to line: Line, on connection: Int) -> Answer {
        received.append(line)
        receivedByConnection.withLock { $0[connection].append(line) }
        return hook(connection, line.text) ?? .reply(usualReply(to: line.text))
    }

    private func usualReply(to command: String) -> String {
        switch command.prefix(4) {
        case "AUTH": "234 Go on"
        case "USER": "331 Password"
        case "PASS": "230 Logged in"
        case "FEAT": "211 None"
        case "SYST": "215 UNIX"
        case "PWD": "257 \"/\""
        default: "200 OK"
        }
    }

    /// In front of the TLS handler, which then sees nothing any more, or nothing once `flag` is set.
    private final class Silence: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let server: FTPSServer

        private let flag: Flag?

        init(server: FTPSServer, when flag: Flag? = nil) {
            self.server = server
            self.flag = flag
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            if flag?.isSet == false { context.fireChannelRead(data) }
        }

        func channelInactive(context: ChannelHandlerContext) {
            server.ended.withLock { $0 = true }
            context.fireChannelInactive()
        }
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let server: FTPSServer
        private let number: Int
        private let context: NIOSSLContext
        private var isEncrypted: Bool
        private var input = ByteBuffer()

        init(server: FTPSServer, number: Int, context: NIOSSLContext, isEncrypted: Bool) {
            self.server = server
            self.number = number
            self.context = context
            self.isEncrypted = isEncrypted
        }

        func channelActive(context: ChannelHandlerContext) { send("220 Ready", context) }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            input.writeBuffer(&bytes)
            while let bytes = try? input.readLine() {
                let line = Line(text: String(decoding: bytes, as: UTF8.self), isEncrypted: isEncrypted)
                guard case .reply(let reply) = server.answer(to: line, on: number) else {
                    try? context.pipeline.syncOperations.addHandler(Silence(server: server), position: .first)
                    return
                }
                send(reply, context)
                guard reply.hasPrefix("234") else { continue }
                isEncrypted = true
                do {
                    let tls = NIOSSLServerHandler(context: self.context)
                    try context.pipeline.syncOperations.addHandler(tls, position: .first)
                } catch {
                    context.close(promise: nil)
                }
            }
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }

        private func send(_ reply: String, _ context: ChannelHandlerContext) {
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply + "\r\n")), promise: nil)
        }
    }
}
