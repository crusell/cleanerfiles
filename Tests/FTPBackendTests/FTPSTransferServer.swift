import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import TestSupport
import Testing

@testable import FTPBackend

/// An FTPS server on 127.0.0.1. Each control connection has its own NIOSSLContext with its own ticket keys, which its
/// data connections share: only a session of that same control connection can be resumed.
final class FTPSTransferServer: Sendable {
    /// What happens with one RETR, LIST or STOR.
    struct Answer: Sendable {
        /// `alert`: a fatal handshake_failure record in place of the ServerHello. `silent`: takes the bytes and never
        /// answers.
        enum Handshake: Sendable { case complete, alert, silent }

        /// A code from 200 up is also the final reply, and the data connection is closed. nil: never comes, and `last`
        /// is the only reply, after the handshake.
        var first: String? = "150 Go on"
        var handshake = Handshake.complete
        /// A second certificate for the same name, with its own context, so the handshake is a full one.
        var usesOtherCertificate = false
        /// TLS 1.2, a full handshake: sends `last` before the end of the handshake, which follows after this time. As if
        /// the client saw the two connections in that order.
        var answersBeforeHandshakeEnds: TimeAmount? = nil
        /// Holds the server's part of the handshake until this is set, and sends `last` right after it.
        var answersWithCertificate: Flag? = nil
        /// Sends `last` when this is set, whatever the handshake does.
        var answersWhen: Flag? = nil
        /// Ends the time of `answersBeforeHandshakeEnds` at once when it is set.
        var endsHandshake: Flag? = nil
        /// Then sends a fatal alert in place of the end.
        var endsHandshakeWithAlert = false
        /// After the handshake the server does nothing until this is set.
        var waitsFor: Flag? = nil
        /// `RETR` and `LIST`.
        var content: [UInt8] = []
        var sendsCloseNotify = true
        /// `STOR`: closes the data connection after so many bytes and then sends `last`. 0 refuses right after the
        /// handshake, without waiting for a byte; from 1 on `last` is sent only after that many bytes have come.
        var takesOnly: Int? = nil
        /// Sends `last` then without closing the data connection.
        var refusesWithoutClosing = false
        /// nil: never comes. With a code from 300 up on `RETR` and `LIST`: sent after the handshake in place of the
        /// content, or after it with `refusesAfterContent`.
        var last: String? = "226 Done"
        var refusesAfterContent = false
        /// Closes the control connection right after the final reply.
        var endsControl = false
    }

    struct Upload: Sendable, Equatable {
        let bytes: [UInt8]
        /// close_notify came before the end of TCP.
        let endedInOrder: Bool
    }

    private struct State {
        var port = 0
        var commands: [[String]] = []
        var uploads: [Upload] = []
        var openedDataConnections = 0
        var closedDataConnections = 0
        var clearTextConnections = 0
        var stoppedHandshakes = 0
        var sentCertificates = 0
        var isClosed = false
        /// Every listener and connection.
        var channels: [any Channel] = []
    }

    /// The usual one and the other one. Made once for all servers, because new keys take longer than most transfers.
    private static let certificates = Result { (try TLSServer.newCertificate(), try TLSServer.newCertificate()) }

    private let isImplicit: Bool
    private let version: TLSVersion
    private let features: [String]
    private let refusesLogin: @Sendable (Int) -> Bool
    private let ignoresLogin: @Sendable (Int) -> Bool
    private let answer: @Sendable (Int, Int) -> Answer
    private let certificate: NIOSSLCertificate
    private let key: NIOSSLPrivateKey
    private let otherCertificate: NIOSSLCertificate
    private let otherContext: NIOSSLContext
    /// Everything of the server runs on this one loop.
    /// Not the threads of the client, which a test can stop for a moment.
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
    private let loop = group.next()
    private let state = Mutex(State())

    /// `answer` gets the number of the control connection and of the transfer on it, both from 0. `refusesLogin` gets
    /// the number of the control connection; true answers `PASS` with 530. `ignoresLogin` gets it too; true never
    /// answers `PASS`.
    init(
        isImplicit: Bool = true, version: TLSVersion = .tlsv13, features: [String] = [],
        refusesLogin: @escaping @Sendable (_ control: Int) -> Bool = { _ in false },
        ignoresLogin: @escaping @Sendable (_ control: Int) -> Bool = { _ in false },
        answer: @escaping @Sendable (_ control: Int, _ transfer: Int) -> Answer
    ) throws {
        self.isImplicit = isImplicit
        self.version = version
        self.features = features
        self.refusesLogin = refusesLogin
        self.ignoresLogin = ignoresLogin
        self.answer = answer
        let (usual, (other, otherKey)) = try Self.certificates.get()
        (certificate, key) = usual
        otherCertificate = other
        otherContext = try TLSServer.serverContext(other, otherKey, version)
    }

    /// Runs `body` while this server listens, and closes everything afterwards. Call it once.
    func run(_ body: (FTPSTransferServer) async throws -> Void) async throws {
        let listener = try await ServerBootstrap(group: loop)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try self.addControl(channel) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        state.withLock {
            $0.port = listener.localAddress?.port ?? 0
            $0.channels.append(listener)
        }
        try await withCleanup {
            try await body(self)
        } cleanup: {
            await self.close()
        }
    }

    var port: Int { state.withLock { $0.port } }

    /// Trusts both certificates of this server. They name localhost and 127.0.0.1.
    var clientConfiguration: TLSConfiguration {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([certificate, otherCertificate])
        return configuration
    }

    /// The commands of each control connection, in order.
    var commands: [[String]] { state.withLock { $0.commands } }
    var uploads: [Upload] { state.withLock { $0.uploads } }
    /// How many data connections the client has opened, and how many of them are closed.
    var openedDataConnections: Int { state.withLock { $0.openedDataConnections } }
    var closedDataConnections: Int { state.withLock { $0.closedDataConnections } }
    /// How many handshakes `answersBeforeHandshakeEnds` has held back.
    var stoppedHandshakes: Int { state.withLock { $0.stoppedHandshakes } }
    /// How often `answersWithCertificate` has sent both the certificate and `last`.
    var sentCertificates: Int { state.withLock { $0.sentCertificates } }

    // MARK: - Channels

    private func register(_ channel: any Channel) throws {
        try state.withLock {
            guard !$0.isClosed else { throw ChannelError.ioOnClosedChannel }
            $0.channels.append(channel)
        }
    }

    private func addControl(_ channel: any Channel) throws {
        try register(channel)
        let context = try TLSServer.serverContext(certificate, key, version)
        let number = state.withLock {
            $0.commands.append([])
            return $0.commands.count - 1
        }
        let pipeline = channel.pipeline.syncOperations
        if isImplicit { try pipeline.addHandler(NIOSSLServerHandler(context: context)) }
        try pipeline.addHandler(Control(server: self, number: number, tls: context, isEncrypted: isImplicit))
    }

    /// `opened` gets the channel when it is connected. Its listener then closes.
    private func addData(_ channel: any Channel, opened: EventLoopPromise<any Channel>?) throws {
        try register(channel)
        state.withLock { $0.openedDataConnections += 1 }
        channel.closeFuture.whenComplete { _ in self.state.withLock { $0.closedDataConnections += 1 } }
        // Tells the end of TCP from close_notify.
        try channel.syncOptions?.setOption(.allowRemoteHalfClosure, value: true)
        try channel.pipeline.syncOperations.addHandlers(Gate(server: self, opened: opened), DataEnd(server: self))
    }

    private func close() async {
        let channels = state.withLock {
            $0.isClosed = true
            return $0.channels
        }
        try? await loop.submit { for channel in channels { Self.abort(channel) } }.get()
        for channel in channels { try? await channel.closeFuture.get() }
        for _ in 0..<state.withLock({ $0.clearTextConnections }) {
            Issue.record("a data connection did not start with TLS: PROT P was broken")
        }
    }

    /// Closes the socket at once: from the context of the TLS handler a close does not pass through it. On the loop of
    /// the channel only.
    private static func abort(_ channel: any Channel, mode: CloseMode = .all) {
        if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) {
            tls.close(mode: mode, promise: nil)
        } else {
            channel.close(mode: mode, promise: nil)
        }
    }

    private static func code(_ reply: String?) -> Int {
        reply.flatMap { Int($0.prefix(3)) } ?? 0
    }

    // MARK: - Control connection

    private final class Control: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let server: FTPSTransferServer
        private let number: Int
        private let tls: NIOSSLContext
        private var isEncrypted: Bool
        private var context: ChannelHandlerContext?
        private var input = ByteBuffer()
        private var transfers = 0
        /// The data connection, from `EPSV` to the transfer command.
        private var passive: EventLoopFuture<any Channel>?
        /// Where to dial, from `EPRT` to the transfer command.
        private var active: SocketAddress?
        private var isOver = false

        init(server: FTPSTransferServer, number: Int, tls: NIOSSLContext, isEncrypted: Bool) {
            self.server = server
            self.number = number
            self.tls = tls
            self.isEncrypted = isEncrypted
        }

        func handlerAdded(context: ChannelHandlerContext) { self.context = context }
        func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }
        func channelActive(context: ChannelHandlerContext) { send("220 Ready") }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            input.writeBuffer(&bytes)
            while !isOver, let bytes = try? input.readLine() {
                let line = String(decoding: bytes, as: UTF8.self)
                server.state.withLock { $0.commands[number].append(line) }
                obey(line, context)
            }
        }

        private func obey(_ line: String, _ context: ChannelHandlerContext) {
            switch line.split(separator: " ").first {
            case "AUTH" where line == "AUTH TLS" && !isEncrypted:
                send("234 Go on")
                isEncrypted = true
                do {
                    let handler = NIOSSLServerHandler(context: tls)
                    try context.pipeline.syncOperations.addHandler(handler, position: .first)
                } catch {
                    context.close(promise: nil)
                }
            case "USER": send("331 Password")
            case "PASS" where server.ignoresLogin(number): break
            case "PASS": send(server.refusesLogin(number) ? "530 Login incorrect" : "230 Logged in")
            case "PBSZ", "PROT", "TYPE", "NOOP", "CWD": send("200 OK")
            case "FEAT":
                let features = server.features.map { " \($0)\r\n" }.joined()
                send(features.isEmpty ? "211 No features" : "211-Features\r\n\(features)211 End")
            case "SYST": send("215 UNIX Type: L8")
            case "PWD": send("257 \"/\"")
            case "EPSV": listen(context.eventLoop)
            case "EPRT":
                let fields = line.split(separator: "|")
                guard fields.count == 4, let port = Int(fields[3]),
                    let address = try? SocketAddress(ipAddress: String(fields[2]), port: port)
                else { return send("501 Bad address") }
                active = address
                send("200 OK")
            case "RETR", "LIST": transfer(isUpload: false, context.eventLoop)
            case "STOR": transfer(isUpload: true, context.eventLoop)
            default: send("502 Not implemented")
            }
        }

        private func listen(_ loop: any EventLoop) {
            let data = loop.makePromise(of: (any Channel).self)
            passive = data.futureResult
            let server = server
            ServerBootstrap(group: loop)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture { try server.addData(channel, opened: data) }
                }
                .bind(host: "127.0.0.1", port: 0)
                .assumeIsolated()
                .whenComplete { result in
                    do {
                        let listener = try result.get()
                        // Does nothing after a connection.
                        listener.closeFuture.whenComplete { _ in data.fail(ChannelError.eof) }
                        try server.register(listener)
                        self.send("229 Entering Extended Passive Mode (|||\(listener.localAddress?.port ?? 0)|)")
                    } catch {
                        data.fail(error)
                        if case .success(let listener) = result { listener.close(promise: nil) }
                    }
                }
        }

        private func transfer(isUpload: Bool, _ loop: any EventLoop) {
            let answer = server.answer(number, transfers)
            transfers += 1
            let isFinal = FTPSTransferServer.code(answer.first) >= 200
            let (passive, active) = (passive, active)
            (self.passive, self.active) = (nil, nil)
            if let passive {
                // The reply waits until the connection has been accepted.
                passive.assumeIsolated().whenSuccess { channel in
                    self.send(answer.first)
                    if isFinal {
                        FTPSTransferServer.abort(channel)
                        if answer.endsControl { self.hangUp() }
                    } else {
                        self.start(answer, isUpload: isUpload, on: channel)
                    }
                }
            } else if let active {
                send(answer.first)
                if isFinal {
                    if answer.endsControl { hangUp() }
                    return
                }
                let server = server
                ClientBootstrap(group: loop)
                    .channelInitializer { channel in
                        channel.eventLoop.makeCompletedFuture { try server.addData(channel, opened: nil) }
                    }
                    .connect(to: active)
                    .assumeIsolated()
                    .whenComplete { result in
                        guard case .success(let channel) = result else { return self.send("425 No data connection") }
                        self.start(answer, isUpload: isUpload, on: channel)
                    }
            } else {
                send("425 Use EPSV first")
            }
        }

        private func start(_ answer: Answer, isUpload: Bool, on channel: any Channel) {
            let pipeline = channel.pipeline.syncOperations
            guard channel.isActive, let end = try? pipeline.handler(type: DataEnd.self),
                let gate = try? pipeline.context(handlerType: Gate.self), let handler = gate.handler as? Gate
            else { return finish(answer) }
            end.transfer = DataEnd.Transfer(answer: answer, isUpload: isUpload, control: self)
            handler.beforeEnd = answer.answersBeforeHandshakeEnds.map { delay in
                (delay, answer.endsHandshake, answer.endsHandshakeWithAlert, { end.answerLast() })
            }
            handler.withCertificate = answer.answersWithCertificate.map { ($0, { end.answerLast() }) }
            if let flag = answer.answersWhen { end.answerLast(when: flag, on: channel.eventLoop) }
            handler.open(answer.handshake, answer.usesOtherCertificate ? server.otherContext : tls, gate)
        }

        /// Sends the final reply of a transfer.
        func finish(_ answer: Answer) {
            guard let last = answer.last else { return }
            send(last)
            if answer.endsControl { hangUp() }
        }

        private func hangUp() {
            isOver = true
            guard let channel = context?.channel else { return }
            // In a turn of its own, after the reply.
            channel.eventLoop.execute { channel.close(promise: nil) }
        }

        private func send(_ reply: String?) {
            guard let reply else { return }
            context?.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply + "\r\n")), promise: nil)
        }
    }

    // MARK: - Data connection

    /// In front of the TLS handler. It holds what the client sends until the transfer command has said what happens.
    private final class Gate: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias InboundOut = ByteBuffer

        private let server: FTPSTransferServer
        private let opened: EventLoopPromise<any Channel>?
        private var handshake: Answer.Handshake?
        private var held = ByteBuffer()
        private var isChecked = false
        /// Runs once, when the client's last part of the handshake has come. That part waits a little longer.
        var beforeEnd: (delay: TimeAmount, isOver: Flag?, alerts: Bool, run: () -> Void)?
        private var holdsEnd = false
        /// Runs right after the server's part of the handshake, which waits for the flag.
        var withCertificate: (flag: Flag, run: () -> Void)?

        init(server: FTPSTransferServer, opened: EventLoopPromise<any Channel>?) {
            self.server = server
            self.opened = opened
        }

        func channelActive(context: ChannelHandlerContext) {
            opened?.succeed(context.channel)
            // The listener of a passive connection takes one only.
            context.channel.parent?.close(promise: nil)
            context.fireChannelActive()
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            var bytes = unwrapInboundIn(data)
            if !isChecked, let first = bytes.readableBytesView.first {
                isChecked = true
                // The content type of a TLS handshake record.
                if first != 0x16 {
                    server.state.withLock { $0.clearTextConnections += 1 }
                    context.close(promise: nil)
                    return
                }
            }
            // A handshake record that begins with ClientKeyExchange.
            if handshake == .complete, let beforeEnd, bytes.readableBytesView.dropFirst(5).first == 0x10 {
                self.beforeEnd = nil
                holdsEnd = true
                server.state.withLock { $0.stoppedHandshakes += 1 }
                beforeEnd.run()
                endHandshake(context, at: .now() + beforeEnd.delay, or: beforeEnd.isOver, alerts: beforeEnd.alerts)
            } else if handshake == .complete, !holdsEnd {
                return context.fireChannelRead(data)
            }
            held.writeBuffer(&bytes)
            if handshake == .alert { alert(context) }
        }

        private func endHandshake(
            _ context: ChannelHandlerContext, at time: NIODeadline, or isOver: Flag?, alerts: Bool
        ) {
            guard context.channel.isActive else { return }
            guard isOver?.isSet == true || time <= .now() else {
                context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(1)) {
                    self.endHandshake(context, at: time, or: isOver, alerts: alerts)
                }
                return
            }
            if alerts { return alert(context) }
            holdsEnd = false
            context.fireChannelRead(wrapInboundOut(held))
            context.fireChannelReadComplete()
        }

        func open(_ handshake: Answer.Handshake, _ tls: NIOSSLContext, _ context: ChannelHandlerContext) {
            self.handshake = handshake
            switch handshake {
            case .complete:
                do {
                    let handler = NIOSSLServerHandler(context: tls)
                    try context.pipeline.syncOperations.addHandler(handler, position: .after(self))
                } catch {
                    context.close(promise: nil)
                    return
                }
                if let withCertificate {
                    holdsEnd = true
                    sendCertificate(context, when: withCertificate.flag, andThen: withCertificate.run)
                    return
                }
                guard held.readableBytes > 0 else { return }
                context.fireChannelRead(wrapInboundOut(held))
                held.clear()
                context.fireChannelReadComplete()
            case .alert: alert(context)
            case .silent: break
            }
        }

        private func sendCertificate(
            _ context: ChannelHandlerContext, when flag: Flag, andThen run: @escaping () -> Void
        ) {
            guard context.channel.isActive else { return }
            guard flag.isSet, held.readableBytes > 0 else {
                if held.readableBytes > 0 { server.state.withLock { $0.stoppedHandshakes = 1 } }
                context.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(1)) {
                    self.sendCertificate(context, when: flag, andThen: run)
                }
                return
            }
            holdsEnd = false
            context.fireChannelRead(wrapInboundOut(held))
            held.clear()
            context.fireChannelReadComplete()
            run()
            server.state.withLock { $0.sentCertificates += 1 }
        }

        private func alert(_ context: ChannelHandlerContext) {
            // After the whole ClientHello: closing with a part of it unread would reset the connection.
            guard let length = held.getInteger(at: held.readerIndex + 3, as: UInt16.self),
                held.readableBytes >= 5 + Int(length)
            else { return }
            handshake = .silent
            // A fatal handshake_failure.
            // From here, because a TLS handler behind this one would hold it back.
            let alert = ByteBuffer(bytes: [0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28])
            context.writeAndFlush(wrapInboundOut(alert))
                .assumeIsolated()
                // Not the whole socket, so that the final reply waits until the client has seen the alert and closed. The
                // two connections have no common order.
                .whenComplete { _ in context.close(mode: .output, promise: nil) }
        }
    }

    /// Behind the TLS handler.
    private final class DataEnd: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        struct Transfer {
            let answer: Answer
            let isUpload: Bool
            let control: Control
        }

        private let server: FTPSTransferServer
        var transfer: Transfer?
        private var bytes: [UInt8] = []
        private var isHandshaken = false
        private var hasFailed = false
        /// The server has begun to close.
        private var isClosing = false
        private var isOver = false
        private var isAnswered = false

        init(server: FTPSTransferServer) { self.server = server }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            let channel = context.channel
            if case .handshakeCompleted = event as? TLSUserEvent {
                isHandshaken = true
                // Not from inside the TLS handler.
                context.eventLoop.assumeIsolated().execute { self.handshaken(channel) }
            } else if case ChannelEvent.inputClosed = event {
                // close_notify, which the TLS handler has told without an error. It is answered with one.
                let isInOrder = isHandshaken && !hasFailed && !isClosing
                over(channel, inOrder: isInOrder)
                context.eventLoop.execute {
                    if isInOrder { channel.close(promise: nil) } else { FTPSTransferServer.abort(channel) }
                }
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard let transfer, transfer.isUpload, !isOver else { return }
            bytes += unwrapInboundIn(data).readableBytesView
            guard let limit = transfer.answer.takesOnly, bytes.count >= limit else { return }
            bytes.removeLast(bytes.count - limit)
            refuse(context.channel)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            hasFailed = true
            let channel = context.channel
            context.eventLoop.execute { FTPSTransferServer.abort(channel) }
        }

        func channelInactive(context: ChannelHandlerContext) {
            over(context.channel, inOrder: false)
        }

        private func handshaken(_ channel: any Channel) {
            guard let transfer, !isOver else { return }
            let answer = transfer.answer
            if let flag = answer.waitsFor, !flag.isSet {
                channel.eventLoop.assumeIsolated().scheduleTask(in: .milliseconds(2)) { self.handshaken(channel) }
                return
            }
            if transfer.isUpload {
                if answer.takesOnly == 0 { refuse(channel) }
                return
            }
            let isRefused = FTPSTransferServer.code(answer.last) >= 300 && !answer.refusesAfterContent
            channel.writeAndFlush(ByteBuffer(bytes: isRefused ? [] : answer.content))
                .assumeIsolated()
                .whenComplete { _ in
                    // Not before: the end of the output would drop what has not been written.
                    self.isClosing = true
                    if answer.sendsCloseNotify {
                        channel.close(promise: nil)
                    } else {
                        FTPSTransferServer.abort(channel, mode: .output)
                    }
                    self.answerLast()
                }
        }

        private func refuse(_ channel: any Channel) {
            if transfer?.answer.refusesWithoutClosing == true { return answerLast() }
            over(channel, inOrder: false)
            isClosing = true
            channel.eventLoop.execute { FTPSTransferServer.abort(channel) }
        }

        /// The transfer has ended. The final reply follows once the connection is closed.
        private func over(_ channel: any Channel, inOrder: Bool) {
            guard !isOver, let transfer else { return }
            isOver = true
            if transfer.isUpload, isHandshaken {
                server.state.withLock { $0.uploads.append(Upload(bytes: bytes, endedInOrder: inOrder)) }
            }
            channel.closeFuture.assumeIsolated().whenComplete { _ in self.answerLast() }
        }

        func answerLast(when flag: Flag, on loop: any EventLoop) {
            guard !isAnswered else { return }
            if flag.isSet { return answerLast() }
            loop.assumeIsolated().scheduleTask(in: .milliseconds(1)) { self.answerLast(when: flag, on: loop) }
        }

        func answerLast() {
            guard !isAnswered, let transfer else { return }
            isAnswered = true
            if transfer.isUpload, let limit = transfer.answer.takesOnly, bytes.count < limit { return }
            transfer.control.finish(transfer.answer)
        }
    }
}
