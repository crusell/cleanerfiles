import NIOCore
import NIOSSL
import Synchronization

/// The control connection of an FTPS server. The transcript server of `TestSupport` has no TLS.
final class FTPSServer: Sendable {
    struct Line: Equatable {
        let text: String
        let isEncrypted: Bool
    }

    private let received = Mutex<[Line]>([])
    private let ended = Mutex(false)
    private let refused: Set<String>
    private let lastCommand: String?

    /// Every other command is accepted. After `lastCommand` the server answers nothing, not even the end of TLS.
    init(refusing refused: Set<String> = [], silentAfter lastCommand: String? = nil) {
        self.refused = refused
        self.lastCommand = lastCommand
    }

    /// Whether the client has closed the socket. Only for a server that has fallen silent.
    var hasEnded: Bool { ended.withLock { $0 } }

    var lines: [Line] { received.withLock { $0 } }

    /// Runs `body` while this server listens.
    func run(isImplicit: Bool, _ body: (TLSServer) async throws -> Void) async throws {
        try await TLSServer.with(
            .tlsv13,
            accept: { channel, context in
                let pipeline = channel.pipeline.syncOperations
                if isImplicit { try pipeline.addHandler(NIOSSLServerHandler(context: context)) }
                try pipeline.addHandler(Handler(server: self, context: context, isEncrypted: isImplicit))
            }, body)
    }

    private func reply(to line: Line) -> String {
        received.withLock { $0.append(line) }
        if refused.contains(line.text) { return "534 Refused" }
        return switch line.text.prefix(4) {
        case "AUTH": "234 Go on"
        case "USER": "331 Password"
        case "PASS": "230 Logged in"
        case "FEAT": "211 None"
        case "SYST": "215 UNIX"
        case "PWD": "257 \"/\""
        default: "200 OK"
        }
    }

    /// In front of the TLS handler, which then sees nothing any more.
    private final class Silence: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let server: FTPSServer

        init(server: FTPSServer) { self.server = server }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {}

        func channelInactive(context: ChannelHandlerContext) {
            server.ended.withLock { $0 = true }
            context.fireChannelInactive()
        }
    }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let server: FTPSServer
        private let context: NIOSSLContext
        private var isEncrypted: Bool
        private var input = ByteBuffer()

        init(server: FTPSServer, context: NIOSSLContext, isEncrypted: Bool) {
            self.server = server
            self.context = context
            self.isEncrypted = isEncrypted
        }

        func channelActive(context: ChannelHandlerContext) { send("220 Ready", context) }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            input.writeBuffer(&bytes)
            while let end = input.readableBytesView.firstIndex(of: UInt8(ascii: "\n")) {
                let text = input.readString(length: end - input.readerIndex + 1) ?? ""
                let line = Line(text: String(text.unicodeScalars.dropLast(2)), isEncrypted: isEncrypted)
                let reply = server.reply(to: line)
                if text.hasPrefix(server.lastCommand ?? "\n") {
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
