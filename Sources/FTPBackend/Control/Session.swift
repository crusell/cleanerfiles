import Diagnostics
import NIOCore
import NIOSSL
import VFS

/// The limits of protocols.md section 2.4 and the keep-alive interval of section 6.6.
package struct FTPTimeLimits: Sendable {
    /// From the start to the greeting, without the time in which the certificate is judged.
    package var connect: Duration
    /// From the greeting to the end of the login, without the time in which the certificate is judged or the user is
    /// asked.
    package var login: Duration
    /// Of one command.
    package var reply: Duration
    package var keepAlive: Duration
    /// Of each wait for the server on a data connection.
    package var dataStall: Duration
    /// Of the final reply to a transfer that was given up.
    package var abort: Duration

    package init(
        connect: Duration = .seconds(20), login: Duration = .seconds(30), reply: Duration = .seconds(30),
        keepAlive: Duration = .seconds(30), dataStall: Duration = .seconds(60), abort: Duration = .seconds(10)
    ) {
        self.connect = connect
        self.login = login
        self.reply = reply
        self.keepAlive = keepAlive
        self.dataStall = dataStall
        self.abort = abort
    }
}

/// Who opens a data connection: the client if `passive`, the server if `active`.
typealias FTPDataMode = FTPOptions.Mode

/// One control connection that has logged in (protocols.md section 6.2). It sends one command at a time and `NOOP`
/// when it is idle. A command that runs out of time or is cancelled ends the connection, because its reply could no
/// longer be told from the reply to the next one. `reconnect` replaces the control connection.
actor FTPSession {
    typealias NeedCredential = @Sendable (CredentialRequest) async throws -> Secret

    /// Empty for a server without `FEAT`: no `MLSD` and no `MFMT`.
    nonisolated let features: Features
    /// The reply to `SYST`, nil if the server refuses it.
    nonisolated let system: String?
    /// The text of the greeting, which can name the program of the server.
    nonisolated let greeting: String
    /// The login folder, as the server names it. nil if it does not tell.
    nonisolated let home: [UInt8]?

    /// The present control connection.
    private(set) var connection: ControlConnection
    /// The TLS of the present control connection. nil for plain FTP, and between two control connections.
    private(set) var tls: TLSSession?
    let limits: FTPTimeLimits
    let clock: any Clock<Duration>
    /// The data connections must use TLS as well. It comes from the protocol, never from `tls`.
    let isSecure: Bool
    let mode: FTPDataMode
    let keepsAliveDuringTransfers: Bool
    private let login: Login
    /// Kept until `disconnect`, because a new control connection has to log in again.
    private var password: Secret?

    private var isOpen = true
    var isLost: Bool { !isOpen }
    /// `disconnect` has been called. Unlike a connection that is lost, the session then stays closed.
    private var isDisconnected = false
    /// The server has refused `EPSV`, which is not sent again then.
    var refusesEPSV = false
    /// The same of `EPRT`, where `PORT` can be sent.
    var refusesEPRT = false
    /// A passive transfer failed before it began. The server can take its data connection for a later transfer, if a
    /// proxy passes it on late (protocols.md section 6.8). Never false again: nothing shows when it is gone.
    var hasLeftConnection = false
    /// The data connections that no caller has yet. One whose transfer was refused can still be in its TLS handshake
    /// when the next transfer has the turn.
    var openingData: [Int: DataConnection] = [:]
    private var isBusy = false
    private var lastID = 0
    /// The commands that wait for their turn.
    private var queue: [(id: Int, turn: CheckedContinuation<Void, any Error>)] = []
    private var keepAlive: Task<Void, Never>?
    /// The keep-alives of the present control connection that the server has answered. A test hook.
    private(set) var answeredKeepAlives = 0

    private init(
        connection: ControlConnection, established: Established, login: Login, mode: FTPDataMode,
        keepsAliveDuringTransfers: Bool, limits: FTPTimeLimits, clock: any Clock<Duration>
    ) {
        self.connection = connection
        greeting = established.greeting
        features = established.agreed.features
        system = established.agreed.system
        home = established.agreed.home
        tls = established.tls
        password = established.password
        self.login = login
        isSecure = login.spec.protocol != .ftp
        self.mode = mode
        self.keepsAliveDuringTransfers = keepsAliveDuringTransfers
        self.limits = limits
        self.clock = clock
    }

    deinit {
        keepAlive?.cancel()
        connection.end(.connectionLost, politely: true)
    }

    // Test hooks.
    var holdsPassword: Bool { password != nil }
    var isWaitingForReply: Bool { isBusy }
    var waitingCommands: Int { queue.count }

    // MARK: - Commands

    /// Sends one command and returns the reply, whatever its code. An argument with a line break is `nameInvalid`, and
    /// nothing is sent.
    func command(_ name: String, _ argument: [UInt8]) async throws -> Reply {
        try await command(Self.line(name, argument))
    }

    func command(_ line: CommandLine) async throws -> Reply {
        try await takeTurn()
        defer { endTurn() }
        return try await exchange { try await connection.send(line) }
    }

    static func line(_ name: String, _ argument: [UInt8]?) throws -> CommandLine {
        guard let line = CommandLine(name, argument) else {
            throw VFSError.nameInvalid(String(decoding: argument ?? [], as: UTF8.self))
        }
        return line
    }

    /// Sends a command and waits for the reply to it in `body`, for as long as `limit` or else that of a reply. The
    /// caller has the turn. With `isPrepared` the server has already been told something that is only for this command, so a
    /// cancellation ends the connection also before the command is sent.
    func exchange<T: Sendable>(
        within limit: Duration? = nil, isPrepared: Bool = false, _ body: () async throws -> T
    ) async throws -> T {
        // The turn can come before `leaveQueue`. Nothing has been sent, so the connection stays.
        guard isPrepared || !Task.isCancelled else { throw VFSError.cancelled }
        do {
            return try await connection.limited(to: limit ?? limits.reply, by: clock, body)
        } catch {
            isOpen = false
            throw error
        }
    }

    /// The TLS for a data connection, nil only for plain FTP. An FTPS session that has none at the moment throws
    /// `connectionLost`, so that a data connection can never go out in clear text.
    func dataTLS() throws(VFSError) -> TLSSession? {
        guard isSecure else { return nil }
        guard let tls else { throw VFSError.connectionLost }
        return tls
    }

    /// Forgets the password and closes the connection. A command that is running fails with `connectionLost`.
    func disconnect() {
        isDisconnected = true
        password = nil
        isOpen = false
        keepAlive?.cancel()
        connection.end(.connectionLost, politely: true)
        // Or they could wait for the end of the handshake.
        for data in openingData.values { data.end(.connectionLost) }
    }

    // MARK: - Turns

    /// Returns a number that nobody else gets.
    @discardableResult
    func takeTurn() async throws -> Int {
        lastID += 1
        let id = lastID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (turn: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    turn.resume(throwing: VFSError.cancelled)
                } else if isBusy {
                    queue.append((id, turn))
                } else {
                    isBusy = true
                    keepAlive?.cancel()
                    turn.resume()
                }
            }
        } onCancel: {
            Task { await self.leaveQueue(id) }
        }
        return id
    }

    private func leaveQueue(_ id: Int) {
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        queue.remove(at: index).turn.resume(throwing: VFSError.cancelled)
    }

    /// Gives the turn back after a transfer.
    func endTransfer(isLost: Bool) {
        if isLost { isOpen = false }
        endTurn()
    }

    func endTurn() {
        guard queue.isEmpty else { return queue.removeFirst().turn.resume() }
        isBusy = false
        startKeepAlive()
    }

    private func startKeepAlive() {
        guard isOpen else { return }
        keepAlive = Task { [weak self, clock, interval = limits.keepAlive] in
            do { try await clock.sleep(for: interval) } catch { return }
            await self?.sendKeepAlive()
        }
    }

    private func sendKeepAlive() async {
        // A command that began in the meantime has cancelled this task.
        guard !Task.isCancelled else { return }
        // Or the command below would cancel its own task.
        keepAlive = nil
        if (try? await command(CommandLine("NOOP"))) != nil { answeredKeepAlives += 1 }
    }
}

// MARK: - Connecting

extension FTPSession {
    /// What every control connection of a session logs in with.
    private struct Login: Sendable {
        let spec: ConnectionSpec
        let user: String
        let makeTLSConfiguration: @Sendable () throws -> TLSConfiguration
        let verifyCertificate: CertificateVerifier?
        let reusesTLSSession: Bool
        let asksForUTF8: Bool
    }

    /// What a login gives.
    private struct Established {
        /// The text of it.
        let greeting: String
        let agreed: Agreed
        /// nil if the server wants none.
        let password: Secret?
        /// nil for plain FTP.
        let tls: TLSSession?
    }

    /// What the server said after the login.
    private struct Agreed {
        let features: Features
        let system: String?
        let home: [UInt8]?
    }

    /// Connects and logs in to the host and port of `spec` with its protocol. `needCredential` is asked once, when the
    /// server wants a password, and never for an anonymous login. `makeTLSConfiguration` is called only for FTPS; its
    /// configuration decides which certificates are accepted, unless `verifyCertificate` does it. `mode` and
    /// `keepsAliveDuringTransfers` are options of protocols.md section 6.9. `asksForUTF8` is false if the user has chosen
    /// another encoding for the names: `OPTS UTF8 ON` is then not sent. `reusesTLSSession` false is a test hook: data
    /// connections then offer no TLS session. Throws only `VFSError`, and then the connection is closed.
    static func connect(
        to spec: ConnectionSpec, anonymously: Bool = false, mode: FTPDataMode = .passive,
        keepsAliveDuringTransfers: Bool = true, asksForUTF8: Bool = true,
        makeTLSConfiguration: @escaping @Sendable () throws -> TLSConfiguration = { .makeClientConfiguration() },
        verifyCertificate: CertificateVerifier? = nil, needCredential: NeedCredential,
        limits: FTPTimeLimits = FTPTimeLimits(), clock: any Clock<Duration> = SuspendingClock(),
        reusesTLSSession: Bool = true
    ) async throws -> FTPSession {
        guard let user = anonymously ? "anonymous" : spec.user, !user.isEmpty else {
            throw VFSError.authenticationFailed(reason: "no user name")
        }
        let login = Login(
            spec: spec, user: user, makeTLSConfiguration: makeTLSConfiguration, verifyCertificate: verifyCertificate,
            reusesTLSSession: reusesTLSSession, asksForUTF8: asksForUTF8)
        let connection = ControlConnection()
        do {
            let established = try await logIn(
                on: connection, as: login, use: .control, limits: limits, clock: clock
            ) { userReply in
                if anonymously { return Secret(bytes: "anonymous".utf8) }
                return try await needCredential(
                    CredentialRequest(kind: .password, fileSystem: .connection(spec.id), prompt: userReply.text))
            }
            let session = FTPSession(
                connection: connection, established: established, login: login, mode: mode,
                keepsAliveDuringTransfers: keepsAliveDuringTransfers, limits: limits, clock: clock)
            await session.startKeepAlive()
            return session
        } catch {
            let error = attemptError(error)
            connection.end(error)
            throw error
        }
    }

    /// Closes the control connection, opens a new one and logs in as before, with the password that is held: nobody is
    /// asked (protocols.md section 2.3, rule 4). The caller has the turn and keeps it, also when this throws. Throws
    /// only `VFSError`, and then the session is closed.
    func reconnect() async throws {
        guard !isDisconnected else { throw VFSError.connectionLost }
        isOpen = false
        // Dropped before the new connection is made, so that its session can never be offered again.
        tls = nil
        refusesEPRT = false
        // At once: a server that limits the connections of a user would still count this one at the new login.
        connection.end(.connectionLost)
        answeredKeepAlives = 0
        // In place before the login, so that `disconnect` ends it.
        let connection = ControlConnection()
        self.connection = connection
        do {
            let established = try await Self.logIn(
                on: connection, as: login, use: .reconnection, limits: limits, clock: clock
            ) { _ in
                guard let password else { throw VFSError.authenticationFailed(reason: "no password") }
                return password
            }
            // The last reply can have come just before `disconnect`.
            guard !isDisconnected else { throw VFSError.connectionLost }
            tls = established.tls
            isOpen = true
        } catch {
            connection.end(.connectionLost)
            throw isDisconnected ? VFSError.connectionLost : Self.attemptError(error)
        }
    }

    private static func attemptError(_ error: any Error) -> VFSError {
        error as? VFSError ?? (error is CancellationError ? .cancelled : .connectionLost)
    }

    /// Opens `connection` and logs in: TLS, `USER` and `PASS`, then what is agreed after the login. `password` is called
    /// when the server wants one. The time that it takes does not count, and neither does that of the verifier, which gets
    /// `use`.
    private static func logIn(
        on connection: ControlConnection, as login: Login, use: CertificateUse, limits: FTPTimeLimits,
        clock: any Clock<Duration>, isolation: isolated (any Actor)? = #isolation,
        password: (Reply) async throws -> Secret
    ) async throws -> Established {
        let spec = login.spec
        @Sendable func startTLS() async throws -> TLSSession {
            let configuration = try login.makeTLSConfiguration()
            // A certificate for an address is checked against the address of the socket.
            let isAddress = (try? SocketAddress(ipAddress: spec.host, port: 0)) != nil
            let session = try TLSSession(
                configuration: configuration, serverHostname: isAddress ? nil : spec.host,
                offersSession: login.reusesTLSSession, verifyCertificate: login.verifyCertificate, controlUse: use)
            try await connection.startTLS(session)
            return session
        }
        var tls: TLSSession?
        var connectTime = limits.connect
        try await connection.limited(to: &connectTime, by: clock) {
            // Every FTP protocol has a default port.
            try await connection.open(host: spec.host, port: spec.port ?? spec.protocol.defaultPort ?? 21)
            if spec.protocol == .ftpsImplicit { tls = try await startTLS() }
        }
        try await connection.certificateAccepted()
        let greeting = try await connection.limited(to: &connectTime, by: clock) {
            let greeting = try await connection.reply()
            guard greeting.code == 220 else { throw greeting.loginRefusal(of: "connect") }
            return greeting.text
        }

        var loginTime = limits.login
        if spec.protocol == .ftpsExplicit {
            try await connection.limited(to: &loginTime, by: clock) {
                guard try await connection.send(CommandLine("AUTH TLS")).code == 234 else {
                    throw VFSError.unsupported(operation: "AUTH TLS")
                }
                tls = try await startTLS()
            }
            try await connection.certificateAccepted()
        }
        let userReply = try await connection.limited(to: &loginTime, by: clock) {
            guard let line = CommandLine("USER", login.user.utf8) else {
                throw VFSError.authenticationFailed(reason: "the user name has a line break")
            }
            return try await connection.send(line)
        }
        let secret: Secret?
        switch userReply.code {
        case 230, 232: secret = nil
        case 331:
            let asked = try await password(userReply)
            try await connection.limited(to: &loginTime, by: clock) {
                try await sendPassword(asked, on: connection)
            }
            secret = asked
        default: throw userReply.loginRefusal(of: "USER")
        }
        connection.loggedIn()

        let agreed = try await negotiate(isSecure: spec.protocol != .ftp, asksForUTF8: login.asksForUTF8) { command in
            try await connection.limited(to: limits.reply, by: clock) {
                try await connection.send(command)
            }
        }
        return Established(greeting: greeting, agreed: agreed, password: secret, tls: tls)
    }

    private static func sendPassword(_ password: Secret, on connection: ControlConnection) async throws {
        guard let line = password.withUnsafeBytes({ CommandLine("PASS", $0) }) else {
            throw VFSError.authenticationFailed(reason: "the password has a line break")
        }
        let reply = try await connection.send(line)
        guard reply.code != 230, reply.code != 202 else { return }
        // Some servers repeat the command that they refuse, and the text goes into the error.
        let repeatsPassword = password.withUnsafeBytes { password in
            !password.isEmpty && reply.lines.contains { $0.contains(password) }
        }
        let shown = repeatsPassword ? Reply(code: reply.code, lines: [Array("login refused".utf8)]) : reply
        throw shown.loginRefusal(of: "PASS")
    }

    private static func negotiate(
        isSecure: Bool, asksForUTF8: Bool, isolation: isolated (any Actor)? = #isolation,
        _ send: (CommandLine) async throws -> Reply
    ) async throws -> Agreed {
        if isSecure {
            // If the server refuses this one, it refuses the next one as well.
            _ = try await send(CommandLine("PBSZ 0"))
            guard try await send(CommandLine("PROT P")).code == 200 else {
                throw VFSError.unsupported(operation: "PROT P")
            }
        }
        let features = Features(try await send(CommandLine("FEAT")))
        if asksForUTF8, features.supports("UTF8") { _ = try await send(CommandLine("OPTS UTF8 ON")) }
        let type = try await send(CommandLine("TYPE I"))
        guard type.code == 200 else { throw type.refusal(of: "TYPE I") }
        let system = try await send(CommandLine("SYST"))
        let folder = try await send(CommandLine("PWD"))
        return Agreed(
            features: features, system: system.code == 215 ? system.text : nil,
            home: folder.code == 257 ? folder.quotedPath() : nil)
    }
}
