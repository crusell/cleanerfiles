import FTPBackend
import NIOCore
import NIOPosix
import NIOSSL
import Testing

struct Unit_FTP_TLSSession {
    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func aDataConnectionResumesTheSessionOfItsControlConnection(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let session = TLSSession(context: try server.clientContext(), serverHostname: "localhost")
            let control = try await connect(to: server) { try session.controlHandler() }
            #expect(control == Handshake(version: version, resumed: false))
            // The same session serves every data connection.
            for _ in 1...2 {
                let data = try await connect(to: server) { try session.dataHandler() }
                #expect(data == Handshake(version: version, resumed: true))
            }
        }
    }

    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func aSessionIsNotOfferedOutsideItsControlConnection(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let context = try server.clientContext()
            let first = TLSSession(context: context, serverHostname: "localhost")
            _ = try await connect(to: server) { try first.controlHandler() }
            let second = TLSSession(context: context, serverHostname: "localhost")
            let control = try await connect(to: server) { try second.controlHandler() }
            #expect(!control.resumed)
            let third = TLSSession(context: context, serverHostname: "localhost")
            let data = try await connect(to: server) { try third.dataHandler() }
            #expect(!data.resumed)
        }
    }

    @Test func aSecondControlConnectionIsRefused() async {
        await #expect(processExitsWith: .failure) {
            let context = try NIOSSLContext(configuration: .makeClientConfiguration())
            let session = TLSSession(context: context, serverHostname: "localhost")
            _ = try session.controlHandler()
            _ = try session.controlHandler()
        }
    }

    /// A client without tickets can only resume a session that the server has stored itself.
    @Test func theServerKeepsItsDefaultSessionCache() async throws {
        try await TLSServer.with(.tlsv12) { server in
            let output = try openssl([
                "s_client", "-connect", "127.0.0.1:\(server.port)", "-tls1_2", "-no_ticket", "-reconnect",
            ])
            #expect(output.contains("New, "))
            #expect(output.contains("Reused, "))
        }
    }
}

private struct Handshake: Equatable {
    let version: TLSVersion?
    let resumed: Bool
}

/// Connects with the handler that `makeHandler` returns, waits for the server's byte and closes.
private func connect(
    to server: TLSServer, _ makeHandler: @escaping @Sendable () throws -> NIOSSLClientHandler
) async throws -> Handshake {
    let greeted = MultiThreadedEventLoopGroup.singleton.next().makePromise(of: Void.self)
    let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
        .channelInitializer { channel in
            channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandlers(makeHandler(), Greeted(greeted))
            }
        }
        .connect(host: "127.0.0.1", port: server.port).get()
    try await greeted.futureResult.get()
    // Runs after the turn in which the handler delivers the session.
    let handshake = try await channel.eventLoop.submit {
        let handler = try channel.pipeline.syncOperations.handler(type: NIOSSLClientHandler.self)
        return Handshake(version: handler.tlsVersion, resumed: handler.resumedSession)
    }.get()
    try await channel.close()
    return handshake
}

/// Reports the first data, or why there will be none.
private final class Greeted: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let promise: EventLoopPromise<Void>

    init(_ promise: EventLoopPromise<Void>) { self.promise = promise }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) { promise.succeed() }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        promise.fail(error)
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) { promise.fail(ChannelError.eof) }
}
