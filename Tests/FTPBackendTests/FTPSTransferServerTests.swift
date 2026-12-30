import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// The checks of `FTPSTransferServer` itself, with a client that does no more than each of them needs.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_TransferServer {
    private static let versions = [TLSVersion.tlsv12, .tlsv13]
    private static let content = Array("hello".utf8)
    /// More than the sockets hold, so that the server still has bytes to write when it begins to close.
    private static let much = transferPattern(4 << 20)

    @Test(arguments: versions, [true, false])
    func contentEndsWithCloseNotifyAndTheSessionIsResumed(version: TLSVersion, isImplicit: Bool) async throws {
        let server = try FTPSTransferServer(isImplicit: isImplicit, version: version) { control, transfer in
            .init(content: Array("\(control)/\(transfer)".utf8))
        }
        try await server.run { server in
            let client = try await logIn(to: server, isImplicit: isImplicit)
            defer { client.control.end(.connectionLost) }
            for number in 0...1 {
                let data = try await client.passiveData()
                let (first, last) = try await client.control.start(CommandLine("RETR a"))
                #expect(first.code == 150)
                #expect(try await data.handshake.get().resumed)
                let end = try await data.end.get()
                #expect(end.bytes == Array("0/\(number)".utf8))
                #expect(end.error == nil)
                #expect(try await last.get().code == 226)
            }
            try await waitUntil { server.closedDataConnections == 2 }
            #expect(server.openedDataConnections == 2)
        }
        let expected =
            (isImplicit ? [] : ["AUTH TLS"])
            + ["USER demo", "PASS secret", "PBSZ 0", "PROT P", "EPSV", "RETR a", "EPSV", "RETR a"]
        #expect(server.commands == [expected])
    }

    @Test(arguments: versions)
    func muchContentArrivesBeforeCloseNotify(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in .init(content: Self.much) }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (_, last) = try await client.control.start(CommandLine("RETR a"))
            let end = try await data.end.get()
            #expect(end.bytes == Self.much)
            #expect(end.error == nil)
            #expect(try await last.get().code == 226)
        }
    }

    @Test(arguments: versions)
    func withoutCloseNotifyTheEndIsUnclean(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in
            .init(content: Self.much, sendsCloseNotify: false)
        }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (_, last) = try await client.control.start(CommandLine("RETR a"))
            let end = try await data.end.get()
            #expect(end.bytes == Self.much)
            #expect(end.error as? NIOSSLError == .uncleanShutdown)
            #expect(try await last.get().code == 226)
            try await waitUntil { server.closedDataConnections == 1 }
        }
    }

    @Test(arguments: versions)
    func anAlertTakesThePlaceOfTheHandshake(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in
            .init(handshake: .alert, last: "425 No TLS")
        }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (first, last) = try await client.control.start(CommandLine("RETR a"))
            #expect(first.code == 150)
            await #expect(throws: (any Error).self) { try await data.handshake.get() }
            #expect(try await data.end.get().error.map(isAlertFromServer) == true)
            #expect(try await last.get().code == 425)
            try await waitUntil { server.closedDataConnections == 1 }
        }
    }

    @Test func aSilentHandshakeLastsUntilTheClientCloses() async throws {
        let server = try FTPSTransferServer { _, _ in .init(handshake: .silent, last: "425 No TLS") }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (_, last) = try await client.control.start(CommandLine("RETR a"))
            let isAnswered = Flag()
            data.handshake.whenComplete { _ in isAnswered.set() }
            try await Task.sleep(for: .milliseconds(100))
            #expect(!isAnswered.isSet)
            #expect(server.closedDataConnections == 0)
            try await data.cut()
            await #expect(throws: (any Error).self) { try await data.handshake.get() }
            #expect(try await last.get().code == 425)
            #expect(server.closedDataConnections == 1)
        }
    }

    @Test(arguments: versions, [true, false])
    func anUploadTellsWhetherCloseNotifyCame(version: TLSVersion, isOrderly: Bool) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in .init() }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (_, last) = try await client.control.start(CommandLine("STOR a"))
            _ = try await data.handshake.get()
            try await data.channel.writeAndFlush(ByteBuffer(bytes: Self.content))
            if isOrderly {
                data.channel.close(promise: nil)
            } else {
                try await data.cut(mode: .output)
            }
            #expect(try await last.get().code == 226)
            #expect(server.uploads == [.init(bytes: Self.content, endedInOrder: isOrderly)])
            #expect(try await data.end.get().error == nil || !isOrderly)
            try await waitUntil { server.closedDataConnections == 1 }
        }
    }

    @Test(arguments: versions, [0, 1])
    func anUploadIsCutAfterSoManyBytes(version: TLSVersion, limit: Int) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in .init(takesOnly: limit, last: "552 Full") }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (first, last) = try await client.control.start(CommandLine("STOR a"))
            #expect(first.code == 150)
            _ = try await data.handshake.get()
            if limit > 0 {
                let isAnswered = Flag()
                last.whenComplete { _ in isAnswered.set() }
                try await Task.sleep(for: .milliseconds(100))
                #expect(!isAnswered.isSet)
                #expect(server.uploads.isEmpty)
                try await data.channel.writeAndFlush(ByteBuffer(bytes: Self.content))
            }
            #expect(try await last.get().code == 552)
            _ = try await data.end.get()
            #expect(server.uploads == [.init(bytes: Array(Self.content.prefix(limit)), endedInOrder: false)])
            try await waitUntil { server.closedDataConnections == 1 }
        }
    }

    @Test(arguments: versions)
    func theOtherCertificateComesWithAFullHandshake(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { _, transfer in
            .init(usesOtherCertificate: transfer == 1, content: Self.content)
        }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            var handshakes: [DataClient.Handshake] = []
            for _ in 0...1 {
                let data = try await client.passiveData()
                let (_, last) = try await client.control.start(CommandLine("RETR a"))
                handshakes.append(try await data.handshake.get())
                #expect(try await data.end.get().bytes == Self.content)
                #expect(try await last.get().code == 226)
            }
            #expect(handshakes.map(\.resumed) == [true, false])
            #expect(handshakes[0].certificate != handshakes[1].certificate)
        }
    }

    /// The data connection of one control connection is offered the session of another.
    @Test(arguments: versions)
    func aSessionIsNotResumedWithAnotherControlConnection(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { control, _ in
            .init(content: Array("\(control)".utf8))
        }
        try await server.run { server in
            let first = try await logIn(to: server)
            defer { first.control.end(.connectionLost) }
            let second = try await logIn(to: server)
            defer { second.control.end(.connectionLost) }
            let port = try await second.passivePort()
            let data = try await DataClient.connect(to: port) { try first.session.dataHandler() }
            let (_, last) = try await second.control.start(CommandLine("RETR a"))
            #expect(try await !data.handshake.get().resumed)
            #expect(try await data.end.get().bytes == Array("1".utf8))
            #expect(try await last.get().code == 226)
        }
    }

    @Test func theControlConnectionEndsAfterTheFinalReply() async throws {
        let server = try FTPSTransferServer { _, _ in .init(content: Self.content, endsControl: true) }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let data = try await client.passiveData()
            let (_, last) = try await client.control.start(CommandLine("RETR a"))
            #expect(try await data.end.get().bytes == Self.content)
            #expect(try await last.get().code == 226)
            await #expect(throws: VFSError.connectionLost) {
                _ = try await client.control.send(CommandLine("PWD"))
            }
        }
    }

    @Test func aLoginCanBeRefused() async throws {
        let server = try FTPSTransferServer(refusesLogin: { $0 == 0 }, answer: { _, _ in .init() })
        try await server.run { server in
            let refused = try await logIn(to: server, passwordReply: 530)
            defer { refused.control.end(.connectionLost) }
            let accepted = try await logIn(to: server)
            defer { accepted.control.end(.connectionLost) }
            #expect(try await accepted.control.send(CommandLine("MLSD")).code == 502)
        }
    }

    /// A final first reply ends the data connection, and a failure as the last one takes the place of the content.
    @Test func aRefusedTransferSendsNoContent() async throws {
        let server = try FTPSTransferServer { _, transfer in
            transfer == 0
                ? .init(first: "550 No such file", content: Self.content)
                : .init(content: Self.content, last: "522 Session reuse required")
        }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            var data = try await client.passiveData()
            var (first, last) = try await client.control.start(CommandLine("RETR a"))
            #expect(first.code == 550)
            #expect(try await last.get().code == 550)
            #expect(try await data.end.get().bytes == [])

            data = try await client.passiveData()
            (first, last) = try await client.control.start(CommandLine("LIST"))
            #expect(first.code == 150)
            _ = try await data.handshake.get()
            #expect(try await data.end.get().bytes == [])
            #expect(try await last.get().code == 522)
            try await waitUntil { server.closedDataConnections == 2 }
        }
    }

    @Test(arguments: versions)
    func inActiveModeTheServerDialsAndIsStillTheTLSServer(version: TLSVersion) async throws {
        let server = try FTPSTransferServer(version: version) { _, _ in .init(content: Self.content) }
        try await server.run { server in
            let client = try await logIn(to: server)
            defer { client.control.end(.connectionLost) }
            let loop = MultiThreadedEventLoopGroup.singleton.next()
            let accepted = loop.makePromise(of: DataClient.self)
            let session = client.session
            let listener = try await ServerBootstrap(group: loop)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        accepted.succeed(try DataClient.add(to: channel) { try session.dataHandler() })
                    }
                }
                .bind(host: "127.0.0.1", port: 0).get()
            defer { listener.close(promise: nil) }
            let argument = "|1|127.0.0.1|\(listener.localAddress?.port ?? 0)|"
            let eprt = try #require(CommandLine("EPRT", Array(argument.utf8)))
            #expect(try await client.control.send(eprt).code == 200)
            let (first, last) = try await client.control.start(CommandLine("RETR a"))
            #expect(first.code == 150)
            let data = try await accepted.futureResult.get()
            #expect(try await data.handshake.get().resumed)
            #expect(try await data.end.get().bytes == Self.content)
            #expect(try await last.get().code == 226)
            #expect(server.openedDataConnections == 1)
        }
    }

    @Test func clearTextOnADataConnectionIsAFailure() async throws {
        let server = try FTPSTransferServer { _, _ in .init() }
        try await withKnownIssue {
            try await server.run { server in
                let client = try await logIn(to: server)
                defer { client.control.end(.connectionLost) }
                let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                    .connect(host: "127.0.0.1", port: try await client.passivePort()).get()
                try await channel.writeAndFlush(ByteBuffer(string: "hello\r\n"))
                try await channel.closeFuture.get()
            }
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("PROT P was broken") }
        }
    }

    /// A listener that was never used and a transfer that never ended are closed too.
    @Test func nothingStaysOpenAfterRun() async throws {
        let server = try FTPSTransferServer { _, _ in .init(handshake: .silent) }
        let ports = Mutex<[Int]>([])
        let left = Mutex<DataClient?>(nil)
        try await server.run { server in
            let client = try await logIn(to: server)
            let data = try await client.passiveData()
            _ = try await client.control.start(CommandLine("RETR a"))
            left.withLock { $0 = data }
            let other = try await logIn(to: server)
            let unused = try await other.passivePort()
            ports.withLock { $0 = [server.port, unused] }
        }
        _ = try await left.withLock { $0 }?.end.get()
        #expect(server.closedDataConnections == 1)
        for port in ports.withLock({ $0 }) {
            await #expect(throws: (any Error).self) {
                _ = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
                    .connect(host: "127.0.0.1", port: port).get()
            }
        }
    }
}

/// A control connection, with the TLS session that its data connections take their handlers from.
private struct Client {
    let session: TLSSession
    let control: ControlConnection

    func passivePort() async throws -> Int {
        try await control.send(CommandLine("EPSV")).passivePort()
    }

    func passiveData() async throws -> DataClient {
        try await DataClient.connect(to: passivePort()) { try session.dataHandler() }
    }
}

private func logIn(
    to server: FTPSTransferServer, isImplicit: Bool = true, passwordReply: Int = 230
) async throws -> Client {
    let session = try TLSSession(configuration: server.clientConfiguration, serverHostname: "localhost")
    let control = ControlConnection()
    try await control.open(host: "127.0.0.1", port: UInt16(server.port))
    if isImplicit { try await control.startTLS(session) }
    #expect(try await control.reply().code == 220)
    if !isImplicit {
        #expect(try await control.send(CommandLine("AUTH TLS")).code == 234)
        try await control.startTLS(session)
    }
    #expect(try await control.send(CommandLine("USER demo")).code == 331)
    #expect(try await control.send(CommandLine("PASS secret")).code == passwordReply)
    if passwordReply == 230 {
        #expect(try await control.send(CommandLine("PBSZ 0")).code == 200)
        #expect(try await control.send(CommandLine("PROT P")).code == 200)
    }
    return Client(session: session, control: control)
}

/// The client's end of one data connection.
private struct DataClient: Sendable {
    struct Handshake: Sendable {
        let resumed: Bool
        let certificate: NIOSSLCertificate?
    }

    struct End: Sendable {
        let bytes: [UInt8]
        let error: (any Error)?
    }

    let channel: any Channel
    /// Fails if the connection ends without one.
    let handshake: EventLoopFuture<Handshake>
    let end: EventLoopFuture<End>

    static func add(
        to channel: any Channel, _ makeHandler: () throws -> NIOSSLClientHandler
    ) throws -> DataClient {
        let tls = try makeHandler()
        let handshake = channel.eventLoop.makePromise(of: Handshake.self)
        let end = channel.eventLoop.makePromise(of: End.self)
        try channel.pipeline.syncOperations.addHandlers(tls, Collector(handshake: handshake, end: end))
        return DataClient(channel: channel, handshake: handshake.futureResult, end: end.futureResult)
    }

    static func connect(
        to port: Int, _ makeHandler: @escaping @Sendable () throws -> NIOSSLClientHandler
    ) async throws -> DataClient {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let made = loop.makePromise(of: DataClient.self)
        ClientBootstrap(group: loop)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { made.succeed(try add(to: channel, makeHandler)) }
            }
            .connect(host: "127.0.0.1", port: port)
            .whenFailure { made.fail($0) }
        return try await made.futureResult.get()
    }

    /// Closes the socket, or its output only, past the TLS handler: no close_notify is sent.
    func cut(mode: CloseMode = .all) async throws {
        let channel = channel
        try await channel.eventLoop.submit {
            try channel.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self)
                .close(mode: mode, promise: nil)
        }.get()
    }

    private final class Collector: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let handshake: EventLoopPromise<Handshake>
        private let end: EventLoopPromise<End>
        private var bytes: [UInt8] = []
        private var error: (any Error)?

        init(handshake: EventLoopPromise<Handshake>, end: EventLoopPromise<End>) {
            self.handshake = handshake
            self.end = end
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            guard case .handshakeCompleted = event as? TLSUserEvent,
                let tls = try? context.pipeline.syncOperations.handler(type: NIOSSLClientHandler.self)
            else { return }
            handshake.succeed(Handshake(resumed: tls.resumedSession, certificate: tls.peerCertificate))
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            bytes += unwrapInboundIn(data).readableBytesView
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            if self.error == nil { self.error = error }
            context.close(promise: nil)
        }

        func channelInactive(context: ChannelHandlerContext) {
            // Does nothing after a handshake.
            handshake.fail(error ?? ChannelError.eof)
            end.succeed(End(bytes: bytes, error: error))
        }
    }
}
