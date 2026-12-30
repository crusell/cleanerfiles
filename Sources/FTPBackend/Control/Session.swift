import Diagnostics
import NIOCore
import NIOSSL
import VFS

/// The limits of protocols.md section 2.4 and the keep-alive interval of section 6.6.
struct FTPTimeLimits: Sendable {
    /// From the start to the greeting.
    var connect: Duration = .seconds(20)
    /// From the greeting to the end of the login, without the time in which the user is asked.
    var login: Duration = .seconds(30)
    /// Of one command.
    var reply: Duration = .seconds(30)
    var keepAlive: Duration = .seconds(30)
    /// Of each wait for the server on a data connection.
    var dataStall: Duration = .seconds(60)
    /// Of the final reply to a transfer that was given up.
    var abort: Duration = .seconds(10)
}

/// Who opens a data connection: the option `ftp.mode` of protocols.md section 6.9.
enum FTPDataMode: Sendable {
    /// The client.
    case passive
    /// The server.
    case active
}

/// One control connection that has logged in (protocols.md section 6.2). It sends one command at a time and `NOOP`
/// when it is idle. A command that runs out of time or is cancelled ends the connection, because its reply could no
/// longer be told from the reply to the next one.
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

    let connection: ControlConnection
    let limits: FTPTimeLimits
    let clock: any Clock<Duration>
    /// The data connections must use TLS as well.
    let isSecure: Bool
    let mode: FTPDataMode
    let keepsAliveDuringTransfers: Bool
    /// Kept until `disconnect`, because a new control connection has to log in again.
    private var password: Secret?

    private var isOpen = true
    /// The server has refused `EPSV`, which is not sent again then.
    var refusesEPSV = false
    /// The same of `EPRT`, where `PORT` can be sent.
    var refusesEPRT = false
    private var isBusy = false
    private var lastID = 0
    /// The commands that wait for their turn.
    private var queue: [(id: Int, turn: CheckedContinuation<Void, any Error>)] = []
    private var keepAlive: Task<Void, Never>?

    private init(
        connection: ControlConnection, greeting: String, agreed: Agreed, isSecure: Bool, mode: FTPDataMode,
        keepsAliveDuringTransfers: Bool, password: Secret?, limits: FTPTimeLimits, clock: any Clock<Duration>
    ) {
        self.connection = connection
        self.greeting = greeting
        features = agreed.features
        system = agreed.system
        home = agreed.home
        self.isSecure = isSecure
        self.mode = mode
        self.keepsAliveDuringTransfers = keepsAliveDuringTransfers
        self.password = password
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

    /// Forgets the password and closes the connection. A command that is running fails with `connectionLost`.
    func disconnect() {
        password = nil
        isOpen = false
        keepAlive?.cancel()
        connection.end(.connectionLost, politely: true)
    }

    // MARK: - Turns

    func takeTurn() async throws {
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
        _ = try? await command(CommandLine("NOOP"))
    }
}

// MARK: - Connecting

extension FTPSession {
    /// What the server said after the login.
    private struct Agreed {
        let features: Features
        let system: String?
        let home: [UInt8]?
    }

    /// Connects and logs in to the host and port of `spec` with its protocol. `needCredential` is asked once, when the
    /// server wants a password, and never for an anonymous login. `makeTLSContext` is called only for FTPS; its context
    /// decides which certificates are accepted. `mode` and `keepsAliveDuringTransfers` are options of protocols.md
    /// section 6.9. Throws only `VFSError`, and then the connection is closed.
    static func connect(
        to spec: ConnectionSpec, anonymously: Bool = false, mode: FTPDataMode = .passive,
        keepsAliveDuringTransfers: Bool = true, makeTLSContext: @Sendable () throws -> NIOSSLContext,
        needCredential: NeedCredential,
        limits: FTPTimeLimits = FTPTimeLimits(), clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> FTPSession {
        guard let user = anonymously ? "anonymous" : spec.user, !user.isEmpty else {
            throw VFSError.authenticationFailed(reason: "no user name")
        }
        let connection = ControlConnection()
        do {
            func startTLS() async throws {
                let context = try makeTLSContext()
                // A certificate for an address is checked against the address of the socket.
                let isAddress = (try? SocketAddress(ipAddress: spec.host, port: 0)) != nil
                try await connection.startTLS(
                    TLSSession(context: context, serverHostname: isAddress ? nil : spec.host))
            }
            let greeting = try await connection.limited(to: limits.connect, by: clock) {
                let port: UInt16 = spec.protocol == .ftpsImplicit ? 990 : 21
                try await connection.open(host: spec.host, port: spec.port ?? port)
                if spec.protocol == .ftpsImplicit { try await startTLS() }
                let greeting = try await connection.reply()
                guard greeting.code == 220 else { throw greeting.loginRefusal(of: "connect") }
                return greeting.text
            }

            var loginTime = limits.login
            let userReply = try await connection.limited(to: &loginTime, by: clock) {
                if spec.protocol == .ftpsExplicit {
                    guard try await connection.send(CommandLine("AUTH TLS")).code == 234 else {
                        throw VFSError.unsupported(operation: "AUTH TLS")
                    }
                    try await startTLS()
                }
                guard let line = CommandLine("USER", user.utf8) else {
                    throw VFSError.authenticationFailed(reason: "the user name has a line break")
                }
                return try await connection.send(line)
            }
            let password: Secret?
            switch userReply.code {
            case 230, 232: password = nil
            case 331:
                let request = CredentialRequest(
                    kind: .password, fileSystem: .connection(spec.id), prompt: userReply.text)
                let secret = anonymously ? Secret(bytes: "anonymous".utf8) : try await needCredential(request)
                try await connection.limited(to: &loginTime, by: clock) {
                    try await logIn(on: connection, with: secret)
                }
                password = secret
            default: throw userReply.loginRefusal(of: "USER")
            }
            connection.loggedIn()

            let agreed = try await negotiate(isSecure: spec.protocol != .ftp) { command in
                try await connection.limited(to: limits.reply, by: clock) {
                    try await connection.send(command)
                }
            }
            let session = FTPSession(
                connection: connection, greeting: greeting, agreed: agreed, isSecure: spec.protocol != .ftp, mode: mode,
                keepsAliveDuringTransfers: keepsAliveDuringTransfers, password: password, limits: limits, clock: clock)
            await session.startKeepAlive()
            return session
        } catch {
            let error = error as? VFSError ?? (error is CancellationError ? .cancelled : .connectionLost)
            connection.end(error)
            throw error
        }
    }

    private static func logIn(on connection: ControlConnection, with password: Secret) async throws {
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
        isSecure: Bool, _ send: (CommandLine) async throws -> Reply
    ) async throws -> Agreed {
        if isSecure {
            // If the server refuses this one, it refuses the next one as well.
            _ = try await send(CommandLine("PBSZ 0"))
            guard try await send(CommandLine("PROT P")).code == 200 else {
                throw VFSError.unsupported(operation: "PROT P")
            }
        }
        let features = Features(try await send(CommandLine("FEAT")))
        if features.supports("UTF8") { _ = try await send(CommandLine("OPTS UTF8 ON")) }
        let type = try await send(CommandLine("TYPE I"))
        guard type.code == 200 else { throw type.refusal(of: "TYPE I") }
        let system = try await send(CommandLine("SYST"))
        let folder = try await send(CommandLine("PWD"))
        return Agreed(
            features: features, system: system.code == 215 ? system.text : nil,
            home: folder.code == 257 ? folder.quotedPath() : nil)
    }
}
