import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Synchronization
import TestSupport

/// An FTP and FTPS server on 127.0.0.1 over files in memory, for the engine tests of the pool. It takes several control
/// connections at once. Whether a data connection resumes the TLS session of its control connection is not checked:
/// `FTPBackendTests` does that.
final class FTPPoolServer: Sendable {
    enum Mode: Sendable {
        case plain
        /// `AUTH TLS`, `PBSZ`, `PROT P`.
        case explicitTLS
        case implicitTLS
    }

    /// A reply in place of the usual one.
    enum LoginReply: Sendable, Equatable {
        case atUser(String)
        case atPass(String)
    }

    /// What a test decides.
    struct Settings: Sendable {
        var password: [UInt8]
        /// For the next logins, used up in order.
        var loginReplies: [LoginReply] = []
        /// So many of the next `USER` commands are answered and then the server hangs up.
        var hangsUpAfterUser = 0
        /// A login beyond them gets `530 Too many connections`.
        var maximumSessions = Int.max
        var refusesAuthTLS = false
        /// Of the connections from now on, and of their data connections.
        var certificate: TestCertificate?
        /// Sends the content and the final reply of a listing only after `releaseListings()`.
        var holdsListings = false
        /// In place of the lines of a `LIST`. `FEAT` then offers no `MLST`, so that the client uses `LIST`.
        var rawListing: [UInt8]?
        /// The next upload is cut after so many bytes, which stay in the file.
        var cutsUploadAfter: Int?
        /// By their whole path.
        var files: [String: [UInt8]] = [:]
        var folders: Set<String> = ["/"]
    }

    /// One control connection.
    struct Connection: Sendable {
        var user: String?
        /// The names only, without their arguments.
        var commands: [String] = []
        var isLoggedIn = false
        var isOpen = true

        var passes: Int { commands.count { $0 == "PASS" } }
        var noops: Int { commands.count { $0 == "NOOP" } }
    }

    struct Record: Sendable {
        var connections: [Connection] = []
        /// The listings that wait for `releaseListings()`.
        var heldListings = 0

        var commands: [String] { connections.flatMap(\.commands) }
    }

    private struct State {
        var settings: Settings
        var record = Record()
        var waiters: [(condition: @Sendable (Record) -> Bool, waiter: Waiter<Bool>)] = []
        /// The listener, and every connection and passive listener.
        var channels: [any Channel] = []
        var controls: [any Channel] = []
        var held: [EventLoopPromise<Void>] = []
        var port = 0
        var isStopped = false
    }

    let mode: Mode
    /// One thread for everything of the server.
    private let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
    private let state: Mutex<State>

    /// Listens at once. Call `stop()` at the end.
    init(mode: Mode = .plain, password: String = "secret") async throws {
        self.mode = mode
        var settings = Settings(password: Array(password.utf8))
        if mode != .plain { settings.certificate = try await TestCertificate.usual() }
        state = Mutex(State(settings: settings))
        let listener = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try self.addControl(channel) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        state.withLock {
            $0.port = listener.localAddress?.port ?? 0
            $0.channels.append(listener)
        }
    }

    var port: Int { state.withLock { $0.port } }
    var record: Record { state.withLock { $0.record } }
    var files: [String: [UInt8]] { state.withLock { $0.settings.files } }

    func set(_ change: (inout Settings) -> Void) { state.withLock { change(&$0.settings) } }

    /// Returns when `condition` holds. Throws when the task is cancelled first.
    func wait(until condition: @escaping @Sendable (Record) -> Bool) async throws {
        let holds = await cancellableWait(cancelled: false) { waiter in
            let isMet = state.withLock {
                if condition($0.record) { return true }
                $0.waiters.append((condition, waiter))
                return false
            }
            if isMet { waiter.resume(returning: true) }
        }
        guard holds else { throw CancellationError() }
    }

    func releaseListings() {
        let held = state.withLock {
            defer { $0.held = [] }
            return $0.held
        }
        for promise in held { promise.succeed() }
    }

    /// Closes the socket of every control connection, without the end of TLS.
    func hangUp() async {
        await close(state.withLock { $0.controls })
    }

    func stop() async {
        let (channels, held) = state.withLock {
            $0.isStopped = true
            defer { $0.held = [] }
            return ($0.channels, $0.held)
        }
        for promise in held { promise.fail(ChannelError.ioOnClosedChannel) }
        await close(channels)
        try? await group.shutdownGracefully()
    }

    private func close(_ channels: [any Channel]) async {
        for channel in channels {
            channel.eventLoop.execute { Self.abort(channel) }
        }
        for channel in channels { try? await channel.closeFuture.get() }
    }

    /// Closes the socket at once: from the context of the TLS handler a close does not pass through it. On the loop of
    /// the channel only.
    private static func abort(_ channel: any Channel) {
        if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLServerHandler.self) {
            tls.close(promise: nil)
        } else {
            channel.close(promise: nil)
        }
    }

    /// Changes what is recorded and wakes those who have waited for it.
    @discardableResult
    private func note<T: Sendable>(_ change: (inout Record) -> T) -> T {
        let (result, met) = state.withLock { state in
            let result = change(&state.record)
            let record = state.record
            let met = state.waiters.filter { $0.condition(record) }
            state.waiters.removeAll { $0.condition(record) }
            return (result, met)
        }
        // `resume` of a cancelled waiter does nothing.
        for next in met { next.waiter.resume(returning: true) }
        return result
    }

    private func register(_ channel: any Channel) throws {
        try state.withLock {
            guard !$0.isStopped else { throw ChannelError.ioOnClosedChannel }
            $0.channels.append(channel)
        }
    }

    private func addControl(_ channel: any Channel) throws {
        try register(channel)
        state.withLock { $0.controls.append(channel) }
        let certificate = state.withLock { $0.settings.certificate }
        let tls = try certificate.map { certificate in
            try NIOSSLContext(
                configuration: .makeServerConfiguration(
                    certificateChain: [.certificate(certificate.certificate)],
                    privateKey: .privateKey(certificate.key)))
        }
        let number = note {
            $0.connections.append(Connection())
            return $0.connections.count - 1
        }
        let pipeline = channel.pipeline.syncOperations
        if mode == .implicitTLS, let tls { try pipeline.addHandler(NIOSSLServerHandler(context: tls)) }
        try pipeline.addHandler(Control(server: self, number: number, tls: tls))
    }

    // MARK: - Control connection

    private final class Control: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        typealias OutboundOut = ByteBuffer

        private let server: FTPPoolServer
        private let number: Int
        private let tls: NIOSSLContext?
        private var isEncrypted: Bool
        /// `PROT P`.
        private var protectsData = false
        private var context: ChannelHandlerContext?
        private var input: [UInt8] = []
        private var folder = "/"
        /// The data connection, from `EPSV` or `PASV` to the transfer command.
        private var passive: (listener: any Channel, data: EventLoopFuture<any Channel>)?
        private var offset = 0
        private var renamed: String?

        init(server: FTPPoolServer, number: Int, tls: NIOSSLContext?) {
            self.server = server
            self.number = number
            self.tls = tls
            isEncrypted = server.mode == .implicitTLS
        }

        func handlerAdded(context: ChannelHandlerContext) { self.context = context }
        func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }
        func channelActive(context: ChannelHandlerContext) { send("220 Ready") }
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }

        func channelInactive(context: ChannelHandlerContext) {
            passive?.listener.close(promise: nil)
            server.note { $0.connections[number].isOpen = false }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            input += unwrapInboundIn(data).readableBytesView
            while let end = input.firstIndex(of: 10) {
                var line = input[..<end]
                if line.last == 13 { line = line.dropLast() }
                let parts = line.split(separator: 32, maxSplits: 1)
                let name = String(decoding: parts.first ?? [], as: UTF8.self)
                let argument = Array(parts.count > 1 ? parts[1] : [])
                input.removeSubrange(...end)
                server.note { $0.connections[number].commands.append(name) }
                obey(name, argument, context)
            }
        }

        private func obey(_ name: String, _ bytes: [UInt8], _ context: ChannelHandlerContext) {
            let argument = String(decoding: bytes, as: UTF8.self)
            let settings = server.state.withLock { $0.settings }
            let path = resolved(argument)
            switch name {
            case "AUTH": startTLS(context, refused: settings.refusesAuthTLS)
            case "PBSZ", "OPTS", "TYPE", "NOOP": send("200 OK")
            case "PROT":
                protectsData = argument == "P"
                send("200 OK")
            case "USER": user(argument)
            case "PASS": password(bytes)
            case "FEAT":
                let mlst = settings.rawListing == nil ? " MLST type*;size*;modify*;\r\n" : ""
                send("211-Features\r\n\(mlst) REST STREAM\r\n SIZE\r\n UTF8\r\n211 End")
            case "SYST": send("215 UNIX Type: L8")
            case "PWD": send("257 \"\(folder)\"")
            case "CWD":
                guard settings.folders.contains(path) else { return send("550 No such folder") }
                folder = path
                send("250 OK")
            case "EPSV": listen(context, isExtended: true)
            case "PASV": listen(context, isExtended: false)
            case "MLSD": list(resolved(argument), settings, facts: true, context)
            case "LIST": list(resolved(argument == "-a" ? "" : argument), settings, facts: false, context)
            case "MLST":
                guard let facts = facts(path, settings) else { return send("550 No such file") }
                send("250-Facts\r\n \(facts) \(path)\r\n250 End")
            case "SIZE":
                guard let file = settings.files[path] else { return send("550 No such file") }
                send("213 \(file.count)")
            case "REST":
                offset = Int(argument) ?? 0
                send("350 Go on")
            case "RETR":
                guard let file = settings.files[path] else { return send("550 No such file") }
                download(Array(file.dropFirst(offset)), context)
                offset = 0
            case "STOR": upload(path, context)
            case "RNFR":
                guard settings.files[path] != nil || settings.folders.contains(path) else {
                    return send("550 No such file")
                }
                renamed = path
                send("350 Go on")
            case "RNTO": rename(to: path)
            case "DELE":
                var removed = false
                server.set { removed = $0.files.removeValue(forKey: path) != nil }
                send(removed ? "250 Deleted" : "550 No such file")
            case "MKD":
                server.set { _ = $0.folders.insert(path) }
                send("257 \"\(path)\"")
            default: send("502 Not implemented")
            }
        }

        private func startTLS(_ context: ChannelHandlerContext, refused: Bool) {
            guard server.mode == .explicitTLS, !refused, !isEncrypted, let tls else { return send("534 Refused") }
            send("234 Go on")
            isEncrypted = true
            do {
                try context.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: tls), position: .first)
            } catch {
                context.close(promise: nil)
            }
        }

        private func user(_ name: String) {
            server.note { $0.connections[number].user = name }
            let (reply, hangsUp): (String?, Bool) = server.state.withLock {
                if case .atUser(let reply) = $0.settings.loginReplies.first {
                    $0.settings.loginReplies.removeFirst()
                    return (reply, false)
                }
                let hangsUp = $0.settings.hangsUpAfterUser > 0
                if hangsUp { $0.settings.hangsUpAfterUser -= 1 }
                return (nil, hangsUp)
            }
            send(reply ?? "331 Password")
            if hangsUp, let channel = context?.channel {
                // In a turn of its own, after the reply.
                channel.eventLoop.execute { FTPPoolServer.abort(channel) }
            }
        }

        /// The password is compared and kept nowhere.
        private func password(_ bytes: [UInt8]) {
            let reply = server.state.withLock { state in
                if case .atPass(let reply) = state.settings.loginReplies.first {
                    state.settings.loginReplies.removeFirst()
                    return reply
                }
                guard bytes == state.settings.password else { return "530 Login incorrect" }
                let sessions = state.record.connections.count { $0.isOpen && $0.isLoggedIn }
                return sessions < state.settings.maximumSessions ? "230 Logged in" : "530 Too many connections"
            }
            if reply.hasPrefix("230") { server.note { $0.connections[number].isLoggedIn = true } }
            send(reply)
        }

        private func resolved(_ argument: String) -> String {
            if argument.isEmpty { return folder }
            if argument.hasPrefix("/") { return argument }
            return folder == "/" ? "/\(argument)" : "\(folder)/\(argument)"
        }

        /// The facts of `MLSD` and `MLST`. nil if there is nothing.
        private func facts(_ path: String, _ settings: Settings) -> String? {
            if let file = settings.files[path] { return "type=file;size=\(file.count);modify=20270101000000;" }
            return settings.folders.contains(path) ? "type=dir;modify=20270101000000;" : nil
        }

        private func rename(to path: String) {
            guard let from = renamed else { return send("503 RNFR first") }
            renamed = nil
            // A folder moves without what is in it.
            server.set {
                if let file = $0.files.removeValue(forKey: from) {
                    $0.files[path] = file
                } else if $0.folders.remove(from) != nil {
                    $0.folders.insert(path)
                }
            }
            send("250 Renamed")
        }

        // MARK: Transfers

        private func listen(_ context: ChannelHandlerContext, isExtended: Bool) {
            passive?.listener.close(promise: nil)
            passive = nil
            let loop = context.eventLoop
            let opened = loop.makePromise(of: (any Channel).self)
            let (server, tls) = (server, protectsData ? tls : nil)
            ServerBootstrap(group: loop)
                .childChannelInitializer { channel in
                    channel.eventLoop.makeCompletedFuture {
                        try server.register(channel)
                        // Tells the end of the upload from the end of the connection.
                        try channel.syncOptions?.setOption(.allowRemoteHalfClosure, value: true)
                        let data = DataEnd(channel: channel, opened: opened, usesTLS: tls != nil)
                        let pipeline = channel.pipeline.syncOperations
                        if let tls { try pipeline.addHandler(NIOSSLServerHandler(context: tls)) }
                        try pipeline.addHandler(data)
                    }
                }
                .bind(host: "127.0.0.1", port: 0)
                .assumeIsolated()
                .whenComplete { result in
                    do {
                        let listener = try result.get()
                        // Does nothing after a connection.
                        listener.closeFuture.whenComplete { _ in opened.fail(ChannelError.eof) }
                        try server.register(listener)
                        self.passive = (listener, opened.futureResult)
                        let port = listener.localAddress?.port ?? 0
                        self.send(
                            isExtended
                                ? "229 Entering Extended Passive Mode (|||\(port)|)"
                                : "227 Entering Passive Mode (127,0,0,1,\(port / 256),\(port % 256))")
                    } catch {
                        opened.fail(error)
                        if case .success(let listener) = result { listener.close(promise: nil) }
                        context.close(promise: nil)
                    }
                }
        }

        /// Runs `body` with the data connection when the client has opened it.
        private func transfer(_ context: ChannelHandlerContext, _ body: @escaping (DataEnd) -> Void) {
            guard let passive else { return send("425 Use EPSV first") }
            self.passive = nil
            passive.data.assumeIsolated().whenSuccess { channel in
                guard let data = try? channel.pipeline.syncOperations.handler(type: DataEnd.self) else {
                    return self.send("425 No data connection")
                }
                self.send("150 Go on")
                body(data)
            }
        }

        private func download(
            _ bytes: [UInt8], _ context: ChannelHandlerContext, after held: EventLoopFuture<Void>? = nil
        ) {
            transfer(context) { data in
                let ready = data.ready.futureResult
                (held.map { held in ready.and(held).map { _ in } } ?? ready).assumeIsolated().whenComplete { result in
                    guard case .success = result else { return self.send("426 No data connection") }
                    data.channel.writeAndFlush(ByteBuffer(bytes: bytes)).assumeIsolated().whenComplete { result in
                        data.channel.close(promise: nil)
                        guard case .success = result else { return self.send("426 Transfer aborted") }
                        self.send("226 Done")
                    }
                }
            }
        }

        private func list(
            _ path: String, _ settings: Settings, facts: Bool, _ context: ChannelHandlerContext
        ) {
            guard settings.folders.contains(path) else { return send("550 No such folder") }
            let prefix = path == "/" ? path : path + "/"
            let lines = (Array(settings.files.keys) + settings.folders)
                .filter { $0 != path && $0.hasPrefix(prefix) && !$0.dropFirst(prefix.count).contains("/") }
                .sorted()
                .map { child in
                    let name = child.dropFirst(prefix.count)
                    guard !facts else { return "\(self.facts(child, settings) ?? "") \(name)\r\n" }
                    let file = settings.files[child]
                    let kind = file == nil ? "drwxr-xr-x" : "-rw-r--r--"
                    return "\(kind) 1 owner group \(file?.count ?? 0) Jan 01 2027 \(name)\r\n"
                }
            let content = facts ? nil : settings.rawListing
            var held: EventLoopFuture<Void>?
            if settings.holdsListings {
                let promise = context.eventLoop.makePromise(of: Void.self)
                server.state.withLock { $0.held.append(promise) }
                server.note { $0.heldListings += 1 }
                promise.futureResult.whenComplete { [server] _ in server.note { $0.heldListings -= 1 } }
                held = promise.futureResult
            }
            download(content ?? Array(lines.joined().utf8), context, after: held)
        }

        private func upload(_ path: String, _ context: ChannelHandlerContext) {
            let start = offset
            offset = 0
            let limit = server.state.withLock {
                defer { $0.settings.cutsUploadAfter = nil }
                return $0.settings.cutsUploadAfter
            }
            transfer(context) { data in
                data.take(limit: limit) { bytes, isComplete in
                    self.server.set { $0.files[path] = Array(($0.files[path] ?? []).prefix(start)) + bytes }
                    self.send(isComplete ? "226 Done" : "426 Transfer aborted")
                }
            }
        }

        private func send(_ reply: String) {
            context?.writeAndFlush(wrapOutboundOut(ByteBuffer(string: reply + "\r\n")), promise: nil)
        }
    }

    // MARK: - Data connection

    /// Behind the TLS handler, if there is one.
    private final class DataEnd: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        let channel: any Channel
        /// TCP is open and, with TLS, the handshake has completed.
        let ready: EventLoopPromise<Void>
        private let opened: EventLoopPromise<any Channel>
        private let usesTLS: Bool
        private var bytes: [UInt8] = []
        private var limit: Int?
        private var end: ((_ bytes: [UInt8], _ isComplete: Bool) -> Void)?
        /// Whether the upload has ended, and in order.
        private var isInOrder: Bool?

        init(channel: any Channel, opened: EventLoopPromise<any Channel>, usesTLS: Bool) {
            self.channel = channel
            self.opened = opened
            self.usesTLS = usesTLS
            ready = channel.eventLoop.makePromise()
        }

        /// `done` gets what the client sends, once: at the end, or after `limit` bytes.
        func take(limit: Int?, done: @escaping (_ bytes: [UInt8], _ isComplete: Bool) -> Void) {
            self.limit = limit
            end = done
            report()
        }

        func channelActive(context: ChannelHandlerContext) {
            opened.succeed(context.channel)
            // The listener takes one connection only.
            context.channel.parent?.close(promise: nil)
            if !usesTLS { ready.succeed() }
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            if case .handshakeCompleted = event as? TLSUserEvent {
                ready.succeed()
            } else if case ChannelEvent.inputClosed = event {
                // The end of TCP, or close_notify.
                isInOrder = isInOrder ?? true
                report()
                context.close(promise: nil)
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            bytes += unwrapInboundIn(data).readableBytesView
            report()
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) {
            isInOrder = isInOrder ?? false
            FTPPoolServer.abort(channel)
        }

        /// Also without `channelInactive`. Does nothing after success.
        func handlerRemoved(context: ChannelHandlerContext) { ready.fail(ChannelError.eof) }

        func channelInactive(context: ChannelHandlerContext) {
            ready.fail(ChannelError.eof)
            isInOrder = isInOrder ?? false
            report()
        }

        private func report() {
            guard let end else { return }
            if let limit, bytes.count >= limit {
                self.end = nil
                let channel = channel
                channel.eventLoop.execute { FTPPoolServer.abort(channel) }
                end(Array(bytes.prefix(limit)), false)
            } else if let isInOrder {
                self.end = nil
                end(bytes, isInOrder)
            }
        }
    }
}
