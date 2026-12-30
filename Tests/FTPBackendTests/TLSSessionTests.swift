import NIOCore
import NIOPosix
import NIOSSL
import Testing
import VFS

@testable import FTPBackend

struct Unit_FTP_TLSSession {
    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func aDataConnectionResumesTheSessionOfItsControlConnection(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let session = try TLSSession(configuration: server.clientConfiguration(), serverHostname: "localhost")
            let control = try await connect(to: server) { try session.controlHandler() }
            #expect(control == Handshake(version: version, resumed: false))
            // The same session serves every data connection.
            for count in 1...2 {
                let data = try await connect(to: server) {
                    try session.dataHandler()
                } then: {
                    try session.checkDataConnection($0)
                }
                #expect(data == Handshake(version: version, resumed: true))
                #expect(session.resumedConnections == count)
            }
        }
    }

    /// The test hook of testing.md F12. The server then shows its certificate again.
    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func withoutReuseADataConnectionWithTheSameCertificatePasses(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let session = try TLSSession(
                configuration: server.clientConfiguration(), serverHostname: "localhost", offersSession: false)
            _ = try await connect(to: server) {
                try session.controlHandler()
            } then: {
                session.controlHandshakeCompleted($0)
            }
            let data = try await connect(to: server) {
                try session.dataHandler()
            } then: {
                try session.checkDataConnection($0)
            }
            #expect(!data.resumed)
            #expect(session.resumedConnections == 0)
        }
    }

    /// A data connection without a session passes only if the control connection has kept its certificate.
    @Test func theControlConnectionKeepsItsCertificate() async throws {
        try await FTPSServer().run(isImplicit: true) { server in
            let session = try TLSSession(
                configuration: server.clientConfiguration(), serverHostname: "localhost", offersSession: false)
            let control = ControlConnection()
            defer { control.end(.connectionLost) }
            try await control.open(host: "127.0.0.1", port: UInt16(server.port))
            try await control.startTLS(session)
            #expect(try await control.reply().code == 220)
            _ = try await connect(to: server) {
                try session.dataHandler()
            } then: {
                try session.checkDataConnection($0)
            }
        }
    }

    /// The certificate is trusted and names the host, but it is not the one of the control connection.
    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func aDataConnectionWithAnotherCertificateFails(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            try await TLSServer.with(version, certificateNames: "DNS:localhost") { other in
                var configuration = server.clientConfiguration()
                configuration.trustRoots = .certificates([server.certificate, other.certificate])
                let session = try TLSSession(configuration: configuration, serverHostname: "localhost")
                _ = try await connect(to: server) {
                    try session.controlHandler()
                } then: {
                    session.controlHandshakeCompleted($0)
                }
                await #expect(
                    throws: VFSError.certificateRejected(reason: "the data connection has another certificate")
                ) {
                    _ = try await connect(to: other) {
                        try session.dataHandler()
                    } then: {
                        try session.checkDataConnection($0)
                    }
                }
            }
        }
    }

    @Test func withoutTheCertificateOfTheControlConnectionADataConnectionFails() async throws {
        try await TLSServer.with(.tlsv13) { server in
            let session = try TLSSession(configuration: server.clientConfiguration(), serverHostname: "localhost")
            await #expect(throws: VFSError.certificateRejected(reason: "the data connection has another certificate")) {
                _ = try await connect(to: server) {
                    try session.dataHandler()
                } then: {
                    try session.checkDataConnection($0)
                }
            }
        }
    }

    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func aSessionIsNotOfferedOutsideItsControlConnection(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let configuration = server.clientConfiguration()
            let first = try TLSSession(configuration: configuration, serverHostname: "localhost")
            _ = try await connect(to: server) { try first.controlHandler() }
            let second = try TLSSession(configuration: configuration, serverHostname: "localhost")
            let control = try await connect(to: server) { try second.controlHandler() }
            #expect(!control.resumed)
            let third = try TLSSession(configuration: configuration, serverHostname: "localhost")
            let data = try await connect(to: server) { try third.dataHandler() }
            #expect(!data.resumed)
        }
    }

    @Test func aSecondControlConnectionIsRefused() async {
        await #expect(processExitsWith: .failure) {
            let session = try TLSSession(configuration: .makeClientConfiguration(), serverHostname: "localhost")
            _ = try session.controlHandler()
            _ = try session.controlHandler()
        }
    }

    /// The test hook of testing.md F12.
    @Test(arguments: [TLSVersion.tlsv12, .tlsv13])
    func withoutReuseNoSessionIsOffered(version: TLSVersion) async throws {
        try await TLSServer.with(version) { server in
            let session = try TLSSession(
                configuration: server.clientConfiguration(), serverHostname: "localhost", offersSession: false)
            _ = try await connect(to: server) { try session.controlHandler() }
            let data = try await connect(to: server) { try session.dataHandler() }
            #expect(!data.resumed)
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

    /// Alerts in the handshake and after it, which NIOSSL reports in two forms. What we find ourselves is none.
    @Test func anAlertFromTheServerIsToldFromWhatWeFind() async throws {
        let (certificate, key) = try TLSServer.newCertificate()
        // A client without a certificate learns of the refusal after its TLS 1.3 handshake.
        var demanding = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(key))
        demanding.certificateVerification = .noHostnameVerification
        demanding.trustRoots = .certificates([certificate])
        let context = try NIOSSLContext(configuration: demanding)
        try await TLSServer.with(.tlsv13) { channel, _ in
            try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context))
        } _: { server in
            var trusting = TLSConfiguration.makeClientConfiguration()
            trusting.trustRoots = .certificates([certificate])
            let afterTheHandshake = await failure(to: server, trusting)
            #expect(afterTheHandshake is BoringSSLError)
            #expect(afterTheHandshake.map(isAlertFromServer) == true)
        }
        try await TLSServer.with(.tlsv12) { server in
            var tooNew = server.clientConfiguration()
            tooNew.minimumTLSVersion = .tlsv13
            tooNew.maximumTLSVersion = .tlsv13
            let inTheHandshake = await failure(to: server, tooNew)
            #expect(inTheHandshake is NIOSSLError)
            #expect(inTheHandshake.map(isAlertFromServer) == true)

            var trustsNothing = server.clientConfiguration()
            trustsNothing.trustRoots = .certificates([])
            let found = await failure(to: server, trustsNothing)
            #expect(found.map(isAlertFromServer) == false)
        }
        #expect(!isAlertFromServer(NIOSSLError.uncleanShutdown))
    }

    private func failure(to server: TLSServer, _ configuration: TLSConfiguration) async -> (any Error)? {
        await #expect(throws: (any Error).self) {
            let session = try TLSSession(configuration: configuration, serverHostname: "localhost")
            _ = try await connect(to: server) { try session.dataHandler() }
        }
    }
}

private struct Handshake: Equatable {
    let version: TLSVersion?
    let resumed: Bool
}

/// Connects with the handler that `makeHandler` returns, waits for the server's byte, gives the handler to `then` and
/// closes.
private func connect(
    to server: TLSServer, _ makeHandler: @escaping @Sendable () throws -> NIOSSLClientHandler,
    then: @escaping @Sendable (NIOSSLClientHandler) throws -> Void = { _ in }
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
        try then(handler)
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
