import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let versions: [TLSVersion] = [.tlsv12, .tlsv13]
private let otherCertificate = VFSError.certificateRejected(reason: "the data connection has another certificate")

/// TLS on one data connection. No server here speaks FTP, except for the greeting of the control connection.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_DataTLS {
    // MARK: - Opening

    /// An FTP server answers the handshake only after the command, which the client sends after `connect`.
    @Test(arguments: versions)
    func connectReturnsBeforeTheHandshake(version: TLSVersion) async throws {
        let end = ServerEnd(waits: true) { $0.send(Array("hello".utf8), closing: .withTLS) }
        try await withServer(version, end) { server in
            let connection = try await open(.download, to: server)
            let isOpen = Flag()
            async let opening: Void = {
                try await connection.opened()
                isOpen.set()
            }()
            try await Task.sleep(for: .milliseconds(200))
            #expect(!isOpen.isSet)
            #expect(await connection.state() == .init(isConnected: true))
            try await end.goOn()
            try await opening
            #expect(await drain(connection) == Drained(bytes: Array("hello".utf8), error: nil))
        }
    }

    @Test(arguments: [DataConnection.Direction.download, .upload])
    func endDuringASilentHandshakeClosesTheSocket(direction: DataConnection.Direction) async throws {
        let listener = try LoopbackSocket.listen()
        let connection = try await open(direction, port: Int(listener.port), silentTLS())
        let server = try await onDedicatedThread { try listener.accept(deadline: .now + .seconds(5)) }
        let opening = connection.loop.flatSubmit { connection.handler.value.opened() }
        // The client has begun its handshake.
        #expect(try await !onDedicatedThread { try server.read(deadline: .now + .seconds(5)) }.isEmpty)
        connection.end(.cancelled)
        let limit = ContinuousClock.now + .seconds(1)
        await #expect(throws: VFSError.cancelled) { try await opening.get() }
        try await onDedicatedThread {
            do { while try !server.read(deadline: limit).isEmpty {} } catch LoopbackSocket.Failure.reset {}
        }
        #expect(await connection.state() == .init(isConnected: true))
    }

    /// The server is the one that dials, but it is still the TLS server.
    @Test(arguments: versions)
    func inActiveModeTheClientIsTheTLSClient(version: TLSVersion) async throws {
        let content = transferPattern(1 << 20)
        try await withServer(version, ServerEnd()) { server in
            let sender = ServerEnd { $0.send(content, closing: .withTLS) }
            let download = makeConnection(.download, server.tls)
            #expect(await download.state() == .init())
            try await sender.dial(download.listen(on: loopback(port: 0), for: loopback(port: 0)), server.context)
            try await download.opened()
            #expect(await drain(download) == Drained(bytes: content, error: nil))

            let receiver = ServerEnd()
            let upload = makeConnection(.upload, server.tls)
            try await receiver.dial(upload.listen(on: loopback(port: 0), for: loopback(port: 0)), server.context)
            try await upload.opened()
            try await upload.write(ByteBuffer(bytes: content))
            try await upload.finish()
            try await waitUntil { receiver.isEndedInOrder }
            #expect(receiver.bytes == content)
        }
    }

    // MARK: - Refusals

    @Test(arguments: versions, [DataConnection.Direction.download, .upload])
    func anUntrustedCertificateIsRejected(version: TLSVersion, direction: DataConnection.Direction) async throws {
        let end = ServerEnd { $0.send([1, 2, 3], closing: .withTLS) }
        try await withServer(version, end) { server in
            var trustsNothing = server.configuration
            trustsNothing.trustRoots = .certificates([])
            let tls = try TLSSession(configuration: trustsNothing, serverHostname: "localhost")
            let connection = try await open(direction, port: server.port, tls)
            await #expect(
                throws: VFSError.certificateRejected(reason: "the certificate could not be verified")
            ) { try await connection.opened() }
            #expect(await connection.state() == .init(isConnected: true))
        }
    }

    /// `checkDataConnection` fails here, because this session has no certificate of a control connection.
    @Test(arguments: versions)
    func anotherCertificateEndsTheConnectionBeforeAnyByte(version: TLSVersion) async throws {
        let end = ServerEnd { $0.send([1, 2, 3], closing: .withTLS) }
        try await withServer(version, end) { server in
            let tls = try TLSSession(configuration: server.configuration, serverHostname: "localhost")
            let connection = try await open(.download, port: server.port, tls)
            #expect(await drain(connection) == Drained(bytes: [], error: otherCertificate))
            await #expect(throws: otherCertificate) { try await connection.opened() }
            #expect(await connection.state() == .init(isConnected: true))
        }
        let receiver = ServerEnd()
        try await withServer(version, receiver) { server in
            let tls = try TLSSession(configuration: server.configuration, serverHostname: "localhost")
            let connection = try await open(.upload, port: server.port, tls)
            await #expect(throws: otherCertificate) { try await connection.write(ByteBuffer(string: "secret")) }
            try await waitUntil { receiver.isClosed }
            #expect(receiver.bytes.isEmpty)
        }
    }

    @Test(arguments: [DataConnection.Direction.download, .upload])
    func anAlertDuringTheHandshakeIsRemembered(direction: DataConnection.Direction) async throws {
        try await withServer(.tlsv12, ServerEnd()) { server in
            var tooNew = server.configuration
            tooNew.minimumTLSVersion = .tlsv13
            tooNew.maximumTLSVersion = .tlsv13
            let tls = try TLSSession(configuration: tooNew, serverHostname: "localhost")
            let connection = try await open(direction, port: server.port, tls)
            await #expect(throws: VFSError.certificateRejected(reason: "TLS version")) {
                try await connection.opened()
            }
            #expect(await connection.state() == .init(isConnected: true, hasAlert: true))
        }
    }

    /// A TLS 1.3 server refuses the client when the client has already finished its handshake.
    @Test(arguments: [DataConnection.Direction.download, .upload])
    func anAlertAfterTheHandshakeIsRemembered(direction: DataConnection.Direction) async throws {
        let (certificate, key) = try TLSServer.newCertificate()
        let context = try TLSServer.serverContext(certificate, key, .tlsv13)
        var demanding = TLSConfiguration.makeServerConfiguration(
            certificateChain: [.certificate(certificate)], privateKey: .privateKey(key))
        demanding.certificateVerification = .noHostnameVerification
        demanding.trustRoots = .certificates([certificate])
        let demandingContext = try NIOSSLContext(configuration: demanding)
        let hasControl = Flag()
        try await TLSServer.with(.tlsv13) { channel, _ in
            let isControl = !hasControl.isSet
            hasControl.set()
            let end = isControl ? ServerEnd.greeting() : ServerEnd()
            try end.install(in: channel, isControl ? context : demandingContext)
        } _: { server in
            var configuration = server.clientConfiguration()
            configuration.trustRoots = .certificates([certificate])
            let tls = try TLSSession(configuration: configuration, serverHostname: "localhost")
            try await openControl(tls, port: server.port)
            let connection = try await open(direction, port: server.port, tls)
            try await waitUntil { await connection.state().hasAlert }
            #expect(await connection.state() == .init(isConnected: true, hasAlert: true))
            await #expect(throws: VFSError.connectionLost) {
                if direction == .download {
                    _ = try await connection.read()
                } else {
                    try await connection.write(ByteBuffer(string: "hello"))
                }
            }
            #expect(await !connection.state().hasCarriedData)
        }
    }

    // MARK: - Download

    @Test(arguments: versions, [true, false])
    func aDownloadArrivesWhole(version: TLSVersion, offersSession: Bool) async throws {
        let content = transferPattern(3 << 20)
        let end = ServerEnd { $0.send(content, closing: .withTLS) }
        try await withServer(version, offersSession: offersSession, end) { server in
            let connection = try await open(.download, to: server)
            try await connection.opened()
            let first = try #require(try await connection.read())
            #expect(await connection.state() == .init(isConnected: true, hasCarriedData: true))
            let rest = await drain(connection)
            #expect(rest.error == nil)
            #expect(Array(first.readableBytesView) + rest.bytes == content)
            #expect(try await connection.read() == nil)
            #expect(server.tls.resumedConnections == (offersSession ? 1 : 0))
            try await waitUntil { end.isClosed }
            #expect(end.isEndedInOrder)
        }
    }

    @Test(arguments: versions)
    func anEmptyDownloadCarriesNoData(version: TLSVersion) async throws {
        try await withServer(version, ServerEnd { $0.send([], closing: .withTLS) }) { server in
            let connection = try await open(.download, to: server)
            #expect(try await connection.read() == nil)
            #expect(await connection.state() == .init(isConnected: true))
        }
    }

    /// Anyone on the way can close TCP, so without close_notify nothing says that this was all.
    @Test(arguments: versions, [0, 3 << 20])
    func aDownloadWithoutCloseNotifyIsNeverComplete(version: TLSVersion, size: Int) async throws {
        let content = transferPattern(size)
        try await withServer(version, ServerEnd { $0.send(content, closing: .withoutTLS) }) { server in
            let connection = try await open(.download, to: server)
            #expect(await drain(connection) == Drained(bytes: content, error: .connectionLost))
            await #expect(throws: VFSError.connectionLost) { try await connection.read() }
            #expect(await connection.state() == .init(isConnected: true, hasCarriedData: size > 0))
        }
    }

    @Test(arguments: versions)
    func theServerIsHeldBackWhileNobodyReads(version: TLSVersion) async throws {
        let isSent = Flag()
        let end = ServerEnd {
            $0.send([UInt8](repeating: 7, count: 32 << 20)).whenSuccess { isSent.set() }
        }
        try await withServer(version, end) { server in
            let connection = try await open(.download, to: server)
            try await connection.opened()
            try await waitUntil { await held(by: connection) > 0 }
            try await Task.sleep(for: .milliseconds(500))
            // The piece that came with the end of the handshake and one more, each with the rest of a TLS record.
            #expect(await held(by: connection) <= 2 * (64 + 16) * 1024)
            #expect(!isSent.isSet)
            connection.end(.cancelled)
        }
    }

    // MARK: - Upload

    /// `finish` returns while the server has not read everything yet.
    @Test(arguments: versions)
    func aSlowServerGetsTheWholeUploadAndThenCloseNotify(version: TLSVersion) async throws {
        let content = transferPattern(32 << 20)
        let end = ServerEnd { $0.channel?.setOption(.autoRead, value: false).whenFailure { Issue.record($0) } }
        try await withServer(version, end) { server in
            let connection = try await open(.upload, to: server)
            try await connection.opened()
            let written = Mutex(0)
            async let resuming: Void = {
                // Until the client makes no more progress.
                var before = 0
                var now = 0
                repeat {
                    before = now
                    try await Task.sleep(for: .milliseconds(300))
                    now = written.withLock { $0 }
                } while now != before || now == 0
                #expect(now < content.count)
                try await end.goOn()
            }()
            var rest = ByteBuffer(bytes: content)
            while let piece = rest.readSlice(length: min(64 * 1024, rest.readableBytes)), piece.readableBytes > 0 {
                try await connection.write(piece)
                written.withLock { $0 += piece.readableBytes }
            }
            try await connection.finish()
            try await resuming
            // Only close_notify counts as this, and everything before it has been read then.
            try await waitUntil { end.isEndedInOrder }
            #expect(end.bytes == content)
            try await waitUntil { await isGone(connection) }
        }
    }

    @Test(arguments: versions)
    func anEmptyUploadCarriesNoData(version: TLSVersion) async throws {
        let end = ServerEnd()
        try await withServer(version, end) { server in
            let connection = try await open(.upload, to: server)
            try await connection.opened()
            #expect(await connection.state() == .init(isConnected: true))
            try await connection.finish()
            try await waitUntil { end.isEndedInOrder }
            #expect(end.bytes.isEmpty)
            #expect(await connection.state() == .init(isConnected: true))
        }
    }

    @Test(arguments: versions)
    func endAfterFinishClosesTheSocket(version: TLSVersion) async throws {
        let end = ServerEnd(staysOpen: true)
        try await withServer(version, end) { server in
            let connection = try await open(.upload, to: server)
            try await connection.write(ByteBuffer(string: "hello"))
            try await connection.finish()
            // The end of TCP follows without an answer to close_notify.
            try await waitUntil { end.isEndedInOrder && end.hasTCPEnded }
            // The client still waits for the server. Only a closed socket would answer this with a reset.
            for _ in 1...10 {
                _ = end.send([7])
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(!end.isClosed)
            #expect(await !isGone(connection))
            connection.end(.cancelled)
            let limit = ContinuousClock.now + .seconds(1)
            while !end.isClosed, ContinuousClock.now < limit {
                _ = end.send([7])
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(end.isClosed)
            // The upload stays finished.
            try await connection.finish()
        }
    }

    @Test(arguments: versions, [Closing.withTLS, .withoutTLS])
    func afterFinishTheSocketClosesWithTheServer(version: TLSVersion, closing: Closing) async throws {
        let end = ServerEnd(staysOpen: true)
        try await withServer(version, end) { server in
            let connection = try await open(.upload, to: server)
            try await connection.write(ByteBuffer(string: "hello"))
            try await connection.finish()
            try await waitUntil { end.isEndedInOrder }
            #expect(await !isGone(connection))
            end.close(closing)
            try await waitUntil { await isGone(connection) }
            try await connection.finish()
        }
    }

    @Test(arguments: versions, [Closing.withTLS, .withoutTLS])
    func anUploadFailsWhenTheServerCloses(version: TLSVersion, closing: Closing) async throws {
        let end = ServerEnd { $0.close(closing) }
        try await withServer(version, end) { server in
            let connection = try await open(.upload, to: server)
            await #expect(throws: VFSError.connectionLost) {
                while true { try await connection.write(ByteBuffer(repeating: 7, count: 1024)) }
            }
            await #expect(throws: VFSError.connectionLost) { try await connection.finish() }
        }
    }

    // MARK: - Whether data was sent

    @Test func aRefusedWriteCarriesNoData() async throws {
        try await withServer(.tlsv13, ServerEnd()) { server in
            let connection = try await open(.upload, to: server)
            try await connection.opened()
            connection.end(.cancelled)
            await #expect(throws: VFSError.cancelled) { try await connection.write(ByteBuffer(string: "hello")) }
            #expect(await connection.state() == .init(isConnected: true))

            let unopened = makeConnection(.upload, server.tls)
            await #expect(throws: VFSError.connectionLost) { try await unopened.write(ByteBuffer(string: "hello")) }
            #expect(await unopened.state() == .init())
            unopened.end(.cancelled)
        }
    }

    /// The write waits for the handshake, so its promise cannot have succeeded before the end.
    @Test func aWriteThatWasHandedOverCarriesData() async throws {
        let listener = try LoopbackSocket.listen()
        let connection = try await open(.upload, port: Int(listener.port), silentTLS())
        let hasCarriedData = Flag()
        let writing = connection.loop.flatSubmit {
            let handler = connection.handler.value
            let written = handler.write(ByteBuffer(string: "hello"))
            if handler.state.hasCarriedData { hasCarriedData.set() }
            connection.end(.cancelled)
            return written
        }
        await #expect(throws: VFSError.cancelled) { try await writing.get() }
        #expect(hasCarriedData.isSet)
        #expect(await connection.state() == .init(isConnected: true, hasCarriedData: true))
    }
}

// MARK: - The client

private func makeConnection(_ direction: DataConnection.Direction, _ tls: TLSSession) -> DataConnection {
    DataConnection(direction, on: MultiThreadedEventLoopGroup.singleton.next(), tls: tls)
}

private func open(_ direction: DataConnection.Direction, port: Int, _ tls: TLSSession) async throws -> DataConnection {
    let connection = makeConnection(direction, tls)
    try await connection.connect(to: loopback(port: port))
    return connection
}

private func open(_ direction: DataConnection.Direction, to server: Server) async throws -> DataConnection {
    try await open(direction, port: server.port, server.tls)
}

private func loopback(port: Int) throws -> SocketAddress {
    try SocketAddress(ipAddress: "127.0.0.1", port: port)
}

/// For a server that never gets as far as its certificate.
private func silentTLS() throws -> TLSSession {
    try TLSSession(configuration: .makeClientConfiguration(), serverHostname: "localhost")
}

private struct Drained: Equatable {
    var bytes: [UInt8] = []
    /// nil at an orderly end.
    var error: VFSError?
}

private func drain(_ connection: DataConnection) async -> Drained {
    var result = Drained()
    do {
        while let piece = try await connection.read() { result.bytes += piece.readableBytesView }
    } catch {
        result.error = error as? VFSError ?? .protocolViolation(detail: "\(error)")
    }
    return result
}

private func held(by connection: DataConnection) async -> Int {
    let count = try? await connection.loop.submit {
        connection.handler.value.held.reduce(0) { $0 + $1.readableBytes }
    }.get()
    return count ?? 0
}

/// Whether the client has closed its socket.
private func isGone(_ connection: DataConnection) async -> Bool {
    (try? await connection.loop.submit { connection.handler.value.context == nil }.get()) ?? false
}

/// A control connection, which ends at once: its TLS session and its certificate stay in `tls`.
private func openControl(_ tls: TLSSession, port: Int) async throws {
    let control = ControlConnection()
    defer { control.end(.connectionLost) }
    try await control.open(host: "127.0.0.1", port: UInt16(port))
    try await control.startTLS(tls)
    #expect(try await control.reply().code == 220)
    // Runs after the turn in which the TLS session arrives.
    _ = try await control.addresses()
}

// MARK: - The server

private struct Server {
    let port: Int
    let context: NIOSSLContext
    let configuration: TLSConfiguration
    /// Has the TLS session and the certificate of a control connection to this server.
    let tls: TLSSession
}

/// `end` gets every connection but the first one, which is the control connection.
private func withServer(
    _ version: TLSVersion, offersSession: Bool = true, _ end: ServerEnd, _ body: (Server) async throws -> Void
) async throws {
    let used = Mutex<NIOSSLContext?>(nil)
    try await TLSServer.with(version) { channel, context in
        let isControl = used.withLock {
            defer { $0 = context }
            return $0 == nil
        }
        try (isControl ? ServerEnd.greeting() : end).install(in: channel, context)
    } _: { server in
        let configuration = server.clientConfiguration()
        let tls = try TLSSession(
            configuration: configuration, serverHostname: "localhost", offersSession: offersSession)
        try await openControl(tls, port: server.port)
        let context = try #require(used.withLock { $0 })
        try await body(Server(port: server.port, context: context, configuration: configuration, tls: tls))
    }
}

enum Closing {
    /// close_notify, then the end of TCP.
    case withTLS
    /// Only the end of TCP.
    case withoutTLS
}

/// The server's end of one connection. Its handshake has completed when `start` is called.
private final class ServerEnd: Sendable {
    fileprivate struct State {
        var channel: (any Channel)?
        var bytes: [UInt8] = []
        var isEndedInOrder = false
        var hasTCPEnded = false
        var isClosed = false
    }

    fileprivate let state = Mutex(State())
    fileprivate let staysOpen: Bool
    fileprivate let start: @Sendable (ServerEnd) -> Void
    private let waits: Bool

    /// `waits`: reads nothing, not even the start of the handshake, before `goOn`. `staysOpen`: does not close the
    /// connection when the client has closed it.
    init(
        waits: Bool = false, staysOpen: Bool = false, _ start: @escaping @Sendable (ServerEnd) -> Void = { _ in }
    ) {
        self.waits = waits
        self.staysOpen = staysOpen
        self.start = start
    }

    static func greeting() -> ServerEnd {
        ServerEnd { _ = $0.send(Array("220 hello\r\n".utf8)) }
    }

    var channel: (any Channel)? { state.withLock { $0.channel } }
    var bytes: [UInt8] { state.withLock { $0.bytes } }
    /// close_notify has come, and before it no end of TCP.
    var isEndedInOrder: Bool { state.withLock { $0.isEndedInOrder } }
    /// The client sends nothing more, not even in clear text.
    var hasTCPEnded: Bool { state.withLock { $0.hasTCPEnded } }
    var isClosed: Bool { state.withLock { $0.isClosed } }

    func install(in channel: any Channel, _ context: NIOSSLContext) throws {
        state.withLock { $0.channel = channel }
        try channel.syncOptions?.setOption(.allowRemoteHalfClosure, value: true)
        if waits { try channel.syncOptions?.setOption(.autoRead, value: false) }
        try channel.pipeline.syncOperations.addHandlers(
            TCPRecorder(self), NIOSSLServerHandler(context: context), Recorder(self))
    }

    /// Connects as a server does in active mode.
    func dial(_ port: Int, _ context: NIOSSLContext) async throws {
        _ = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try self.install(in: channel, context) }
            }
            .connect(host: "127.0.0.1", port: port).get()
    }

    /// Reads from now on.
    func goOn() async throws {
        try await waitUntil { self.channel != nil }
        try await channel?.setOption(.autoRead, value: true).get()
    }

    func send(_ bytes: [UInt8]) -> EventLoopFuture<Void> {
        guard let channel else { preconditionFailure("not connected") }
        return channel.writeAndFlush(ByteBuffer(bytes: bytes))
    }

    func send(_ bytes: [UInt8], closing: Closing) {
        _ = send(bytes)
        close(closing)
    }

    /// Closes the sending side after everything that was sent.
    func close(_ closing: Closing) {
        guard let channel else { preconditionFailure("not connected") }
        channel.eventLoop.execute {
            let operations = channel.pipeline.syncOperations
            switch closing {
            case .withTLS: channel.close(mode: .output, promise: nil)
            case .withoutTLS:
                // From its own context the close does not pass through the TLS handler.
                let tls = try? operations.context(handlerType: NIOSSLServerHandler.self)
                tls?.close(mode: .output, promise: nil)
            }
        }
    }
}

/// In front of TLS, which does not tell of the end of TCP after close_notify.
private final class TCPRecorder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let end: ServerEnd

    init(_ end: ServerEnd) { self.end = end }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event { end.state.withLock { $0.hasTCPEnded = true } }
        context.fireUserInboundEventTriggered(event)
    }
}

private final class Recorder: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer

    private let end: ServerEnd
    private var hasFailed = false

    init(_ end: ServerEnd) { self.end = end }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        end.state.withLock { $0.bytes += bytes.readableBytesView }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            context.eventLoop.execute { [end] in end.start(end) }
        } else if case ChannelEvent.inputClosed = event {
            // Without close_notify an error comes first.
            if !hasFailed { end.state.withLock { $0.isEndedInOrder = true } }
            if !end.staysOpen { context.close(promise: nil) }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        hasFailed = true
    }

    func channelInactive(context: ChannelHandlerContext) {
        end.state.withLock { $0.isClosed = true }
    }
}
