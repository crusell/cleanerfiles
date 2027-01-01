import NIOCore
import NIOPosix
import NIOSSL
import TestSupport
import Testing

/// Proves `FTPPoolServer` with a client of its own, not with the FTP backend.
@Suite(.tags(.unit, .ftp), .timeLimit(.minutes(2)))
struct Unit_Engine_FTPPoolServer {
    @Test func servesTwoControlConnectionsAtOnce() async throws {
        try await serving { server in
            let first = try await RawClient.loggedIn(to: server, as: "one")
            let second = try await RawClient.loggedIn(to: server, as: "two")
            #expect(try await first.send("NOOP") == "200 OK")
            #expect(try await second.send("NOOP") == "200 OK")
            #expect(try await second.send("NOOP") == "200 OK")
            let connections = server.record.connections
            #expect(connections.map(\.user) == ["one", "two"])
            #expect(connections.map(\.isLoggedIn) == [true, true])
            #expect(connections.map(\.passes) == [1, 1])
            #expect(connections.map(\.noops) == [1, 2])
            #expect(server.record.commands.filter { $0 == "USER" }.count == 2)
        }
    }

    @Test func holdsAListingUntilItIsTold() async throws {
        try await serving { server in
            server.set {
                $0.files["/a.txt"] = Array("abc".utf8)
                $0.holdsListings = true
            }
            let client = try await RawClient.loggedIn(to: server)
            let data = try await client.passive()
            #expect(try await client.send("MLSD /").hasPrefix("150"))
            try await server.wait { $0.heldListings == 1 }
            #expect(data.received.isEmpty)
            server.releaseListings()
            let listing = String(decoding: try await data.all(), as: UTF8.self)
            #expect(listing == "type=file;size=3;modify=20270101000000; a.txt\r\n")
            #expect(try await client.reply().hasPrefix("226"))
            #expect(server.record.heldListings == 0)
        }
    }

    @Test func refusesTheNextLoginsWithTheGivenReplies() async throws {
        try await serving { server in
            server.set { $0.loginReplies = [.atUser("421 Too busy"), .atPass("530 Go away")] }
            let first = try await RawClient.connect(to: server)
            #expect(try await first.send("USER user") == "421 Too busy")
            let second = try await RawClient.connect(to: server)
            #expect(try await second.send("USER user") == "331 Password")
            #expect(try await second.send("PASS secret") == "530 Go away")
            #expect(try await second.send("PASS wrong") == "530 Login incorrect")
            #expect(try await second.send("PASS secret") == "230 Logged in")
            #expect(server.record.connections.map(\.passes) == [0, 3])
        }
    }

    @Test func limitsTheSessions() async throws {
        try await serving { server in
            server.set { $0.maximumSessions = 1 }
            let first = try await RawClient.loggedIn(to: server)
            let second = try await RawClient.connect(to: server)
            #expect(try await second.send("USER user") == "331 Password")
            #expect(try await second.send("PASS secret") == "530 Too many connections")
            await first.close()
            try await server.wait { !$0.connections[0].isOpen }
            #expect(try await second.send("PASS secret") == "230 Logged in")
        }
    }

    @Test func hangsUp() async throws {
        try await serving { server in
            server.set { $0.hangsUpAfterUser = 1 }
            let first = try await RawClient.connect(to: server)
            #expect(try await first.send("USER user") == "331 Password")
            await #expect(throws: RawClient.Closed.self) { try await first.reply() }
            let second = try await RawClient.loggedIn(to: server)
            let third = try await RawClient.loggedIn(to: server)
            await server.hangUp()
            await #expect(throws: RawClient.Closed.self) { try await second.reply() }
            await #expect(throws: RawClient.Closed.self) { try await third.reply() }
            try await server.wait { $0.connections.allSatisfy { !$0.isOpen } }
        }
    }

    @Test func cutsAnUploadAndResumesIt() async throws {
        try await serving { server in
            server.set { $0.cutsUploadAfter = 4 }
            let client = try await RawClient.loggedIn(to: server)
            var data = try await client.passive()
            #expect(try await client.send("STOR /up").hasPrefix("150"))
            try await data.write(Array("0123456789".utf8))
            #expect(try await client.reply().hasPrefix("426"))
            #expect(try await client.send("SIZE /up") == "213 4")

            #expect(try await client.send("REST 4").hasPrefix("350"))
            data = try await client.passive()
            #expect(try await client.send("STOR /up").hasPrefix("150"))
            try await data.write(Array("456789".utf8))
            await data.close()
            #expect(try await client.reply().hasPrefix("226"))
            #expect(server.files["/up"] == Array("0123456789".utf8))

            #expect(try await client.send("REST 7").hasPrefix("350"))
            data = try await client.passive()
            #expect(try await client.send("RETR /up").hasPrefix("150"))
            #expect(try await data.all() == Array("789".utf8))
            #expect(try await client.reply().hasPrefix("226"))
        }
    }

    @Test func changesItsFiles() async throws {
        try await serving { server in
            server.set { $0.files["/a"] = [1, 2] }
            let client = try await RawClient.loggedIn(to: server)
            #expect(try await client.send("MKD /d") == "257 \"/d\"")
            #expect(try await client.send("CWD /d").hasPrefix("250"))
            #expect(try await client.send("PWD") == "257 \"/d\"")
            #expect(try await client.send("RNFR /a").hasPrefix("350"))
            #expect(try await client.send("RNTO /d/b").hasPrefix("250"))
            #expect(try await client.send("MLST /d/b").contains("type=file;size=2;"))
            #expect(try await client.send("MLST /a").hasPrefix("550"))
            #expect(try await client.send("DELE b").hasPrefix("250"))
            #expect(try await client.send("SIZE /d/b").hasPrefix("550"))
            #expect(server.files.isEmpty)
            #expect(try await client.send("PASV").hasPrefix("227 Entering Passive Mode (127,0,0,1,"))
        }
    }

    @Test func sendsTheGivenBytesForALIST() async throws {
        try await serving { server in
            // "é" in latin1.
            let line = Array("-rw-r--r-- 1 o g 1 Jan 01 2027 ".utf8) + [0xE9, 13, 10]
            server.set { $0.rawListing = line }
            let client = try await RawClient.loggedIn(to: server)
            #expect(try await !client.send("FEAT").contains("MLST"))
            let data = try await client.passive()
            #expect(try await client.send("LIST -a").hasPrefix("150"))
            #expect(try await data.all() == line)
        }
    }

    @Test(arguments: [FTPPoolServer.Mode.explicitTLS, .implicitTLS])
    func logsInAndListsOverTLS(_ mode: FTPPoolServer.Mode) async throws {
        try await serving(mode) { server in
            server.set { $0.files["/a.txt"] = [1] }
            let certificate = try await TestCertificate.usual()
            let client = try await RawClient.loggedIn(to: server, trusting: certificate)
            let data = try await client.passive()
            #expect(try await client.send("MLSD /").hasPrefix("150"))
            #expect(String(decoding: try await data.all(), as: UTF8.self).hasSuffix(" a.txt\r\n"))
            #expect(try await client.reply().hasPrefix("226"))

            let upload = try await client.passive()
            #expect(try await client.send("STOR /b").hasPrefix("150"))
            try await upload.write([7, 8])
            await upload.close()
            #expect(try await client.reply().hasPrefix("226"))
            #expect(server.files["/b"] == [7, 8])
        }
    }

    @Test func showsTheNewCertificateFromThenOn() async throws {
        try await serving(.implicitTLS) { server in
            let usual = try await TestCertificate.usual()
            let changed = try await TestCertificate.changed()
            #expect(usual.sha256.count == 32)
            #expect(usual.sha256 != changed.sha256)
            server.set { $0.certificate = changed }
            await #expect(throws: (any Error).self) { try await RawClient.loggedIn(to: server, trusting: usual) }
            _ = try await RawClient.loggedIn(to: server, trusting: changed)
        }
    }

    @Test func refusesAUTHTLS() async throws {
        try await serving(.explicitTLS) { server in
            server.set { $0.refusesAuthTLS = true }
            let client = try await RawClient.connect(to: server)
            #expect(try await client.send("AUTH TLS") == "534 Refused")
        }
    }

    @Test func refusesAConnectionAfterStop() async throws {
        let server = try await FTPPoolServer()
        let client = try await RawClient.loggedIn(to: server)
        let port = server.port
        await server.stop()
        await #expect(throws: RawClient.Closed.self) { try await client.reply() }
        await #expect(throws: (any Error).self) { try await RawClient.connect(port: port) }
    }

    private func serving(
        _ mode: FTPPoolServer.Mode = .plain, _ body: (FTPPoolServer) async throws -> Void
    ) async throws {
        let server = try await FTPPoolServer(mode: mode)
        try await withCleanup {
            try await body(server)
        } cleanup: {
            await server.stop()
        }
    }
}

// MARK: - The client

/// One connection of the client, control or data.
private final class RawConnection {
    private let channel: any Channel
    private var pieces: AsyncStream<[UInt8]>.Iterator
    private let collected: Recorder<[UInt8]>

    private init(channel: any Channel, pieces: AsyncStream<[UInt8]>, collected: Recorder<[UInt8]>) {
        self.channel = channel
        self.pieces = pieces.makeAsyncIterator()
        self.collected = collected
    }

    static func open(port: Int, tls: NIOSSLContext? = nil) async throws -> RawConnection {
        let (pieces, continuation) = AsyncStream.makeStream(of: [UInt8].self)
        let collected = Recorder<[UInt8]>()
        let channel = try await ClientBootstrap(group: .singletonMultiThreadedEventLoopGroup)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let pipeline = channel.pipeline.syncOperations
                    if let tls {
                        try pipeline.addHandler(NIOSSLClientHandler(context: tls, serverHostname: "localhost"))
                    }
                    try pipeline.addHandler(Reader(continuation: continuation, collected: collected))
                }
            }
            .connect(host: "127.0.0.1", port: port).get()
        return RawConnection(channel: channel, pieces: pieces, collected: collected)
    }

    func startTLS(_ context: NIOSSLContext) async throws {
        try await channel.eventLoop.submit { [channel] in
            let handler = try NIOSSLClientHandler(context: context, serverHostname: "localhost")
            try channel.pipeline.syncOperations.addHandler(handler, position: .first)
        }.get()
    }

    /// nil once the server has closed the connection.
    func next() async -> [UInt8]? { await pieces.next() }

    /// What has arrived so far.
    var received: [UInt8] { collected.values.flatMap { $0 } }

    /// Everything until the server closes the connection.
    func all() async throws -> [UInt8] {
        while await next() != nil {}
        return received
    }

    func write(_ bytes: [UInt8]) async throws {
        try await channel.writeAndFlush(ByteBuffer(bytes: bytes))
    }

    func close() async {
        try? await channel.close()
    }

    private final class Reader: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let continuation: AsyncStream<[UInt8]>.Continuation
        private let collected: Recorder<[UInt8]>

        init(continuation: AsyncStream<[UInt8]>.Continuation, collected: Recorder<[UInt8]>) {
            self.continuation = continuation
            self.collected = collected
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let bytes = Array(unwrapInboundIn(data).readableBytesView)
            collected.append(bytes)
            continuation.yield(bytes)
        }

        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }

        func channelInactive(context: ChannelHandlerContext) { continuation.finish() }
    }
}

private final class RawClient {
    struct Closed: Error {}

    private let control: RawConnection
    private var input: [UInt8] = []
    /// For the data connections. nil for plain FTP.
    private var tls: NIOSSLContext?

    private init(control: RawConnection, tls: NIOSSLContext?) {
        self.control = control
        self.tls = tls
    }

    /// Connects and reads the greeting. With `trusting`, as the mode of `server` says.
    static func connect(to server: FTPPoolServer, trusting: TestCertificate? = nil) async throws -> RawClient {
        guard let trusting else { return try await connect(port: server.port) }
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.trustRoots = .certificates([trusting.certificate])
        let context = try NIOSSLContext(configuration: configuration)
        let isImplicit = server.mode == .implicitTLS
        let control = try await RawConnection.open(port: server.port, tls: isImplicit ? context : nil)
        let client = RawClient(control: control, tls: context)
        _ = try await client.reply()
        if !isImplicit {
            #expect(try await client.send("AUTH TLS") == "234 Go on")
            try await control.startTLS(context)
        }
        return client
    }

    static func connect(port: Int) async throws -> RawClient {
        let client = RawClient(control: try await RawConnection.open(port: port), tls: nil)
        #expect(try await client.reply() == "220 Ready")
        return client
    }

    static func loggedIn(
        to server: FTPPoolServer, as user: String = "user", trusting: TestCertificate? = nil
    ) async throws -> RawClient {
        let client = try await connect(to: server, trusting: trusting)
        #expect(try await client.send("USER \(user)") == "331 Password")
        #expect(try await client.send("PASS secret") == "230 Logged in")
        if trusting != nil {
            #expect(try await client.send("PBSZ 0") == "200 OK")
            #expect(try await client.send("PROT P") == "200 OK")
        }
        return client
    }

    func send(_ command: String) async throws -> String {
        try await control.write(Array("\(command)\r\n".utf8))
        return try await reply()
    }

    /// One reply, with all of its lines.
    func reply() async throws -> String {
        var lines: [String] = []
        repeat {
            lines.append(try await line())
        } while lines[0].dropFirst(3).first == "-"
            && !(lines.count > 1 && lines[lines.count - 1].hasPrefix(lines[0].prefix(3) + " "))
        return lines.joined(separator: "\n")
    }

    private func line() async throws -> String {
        while true {
            if let end = input.firstIndex(of: 10) {
                let line = String(decoding: input[..<end].filter { $0 != 13 }, as: UTF8.self)
                input.removeSubrange(...end)
                return line
            }
            guard let piece = await control.next() else { throw Closed() }
            input += piece
        }
    }

    /// `EPSV` and the data connection to the port that it names.
    func passive() async throws -> RawConnection {
        let reply = try await send("EPSV")
        let port = try #require(Int(reply.split(separator: "|").dropLast().last ?? ""))
        return try await RawConnection.open(port: port, tls: tls)
    }

    func close() async { await control.close() }
}
