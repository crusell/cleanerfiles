import Diagnostics
import Foundation
import NIOSSL
import Synchronization
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// Each transcript also proves that the client sends nothing else and closes the connection in the end.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_Login {
    // MARK: - The sequence

    @Test func plainFTPLogsInAndNegotiates() async throws {
        let session = try await play(
            #"""
            S: 220-Welcome
            S: 220 Ready
            C: USER demo
            S[fragment=1]: 331 Password for demo
            C: PASS secret
            S: 230-Hello
            S: 230 Logged in
            C: FEAT
            S: 211-Features:
            S:  MLST type*;size*;
            S:  UTF8
            S:  MFMT
            S: 211 End
            C: OPTS UTF8 ON
            S: 501 Always on
            C: TYPE I
            S: 200 Binary
            C: SYST
            S: 215 UNIX Type: L8
            C: PWD
            S: 257 "/home/a ""b""" is the current folder
            """#
        ) { session in
            #expect(session.features.supports("MLST"))
            #expect(session.features.supports("MFMT"))
            #expect(session.system == "UNIX Type: L8")
            #expect(session.home == Array(#"/home/a "b""#.utf8))
        }
        #expect(
            session.requests == [
                CredentialRequest(kind: .password, fileSystem: .connection(session.id), prompt: "Password for demo")
            ])
    }

    @Test func aServerWithoutFEATGetsTheConservativeDefaults() async throws {
        try await play(
            """
            S: 220 Ready
            C: USER demo
            S: 230 No password needed
            C: FEAT
            S: 500 Unknown command
            C: TYPE I
            S: 200 Binary
            C: SYST
            S: 502 Unknown command
            C: PWD
            S: 550 No
            """
        ) { session in
            for command in ["MLSD", "MLST", "MFMT", "UTF8", "SIZE", "REST"] {
                #expect(!session.features.supports(command))
            }
            #expect(session.system == nil)
            #expect(session.home == nil)
            #expect(await !session.holdsPassword)
        }
    }

    @Test func after120TheClientWaitsFor220() async throws {
        try await play("S: 120 Ready in one minute\nS[delay=50]: " + login.dropFirst(3)) { _ in }
    }

    @Test func anAnonymousLoginAsksForNothing() async throws {
        let session = try await play(
            """
            S: 220 Ready
            C: USER anonymous
            S: 331 Your address as password
            C: PASS anonymous
            S: 230 Logged in

            """ + agreement, anonymously: true
        ) { _ in }
        #expect(session.requests.isEmpty)
    }

    // MARK: - Refusals

    @Test(arguments: [
        ("S: 421 Too many users", VFSError.serverBusy()),
        ("S: 220 Ready\nC: USER demo\nS: 421 Too many users", .serverBusy()),
        ("S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: 421 Too many users", .serverBusy()),
        ("S: 220 Ready\nC: USER demo\nS: 332 Account", .authenticationFailed(reason: "account required")),
        (
            "S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: 332 Account",
            .authenticationFailed(reason: "account required")
        ),
        (
            "S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: 530 Login incorrect",
            .authenticationFailed(reason: "Login incorrect")
        ),
        // The error text reaches the user and the log.
        (
            "S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: 530 'PASS secret' is wrong",
            .authenticationFailed(reason: "login refused")
        ),
        (
            "S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: 599 secret?",
            .other(domain: "ftp", code: 599, message: "login refused")
        ),
        ("S: 220 Ready\nC: USER demo\nS: 331 Password\nC: PASS secret\nS: close", .connectionLost),
        ("S: 450 Try later", .serverBusy()),
        ("S: 530 Not from your address", .authenticationFailed(reason: "Not from your address")),
        ("S: 554 Go away\nS: close", .other(domain: "ftp", code: 554, message: "Go away")),
        ("S: 554 Go away", .other(domain: "ftp", code: 554, message: "Go away")),
        ("S: close", .connectionLost),
        ("S: SSH-2.0-OpenSSH_10.0", .protocolViolation(detail: "not an FTP reply")),
    ])
    func aRefusedLoginFails(script: String, expected: VFSError) async throws {
        #expect(try await failure(of: script) == expected)
    }

    @Test func aLineBreakInTheUserOrThePasswordIsNeverSent() async throws {
        let user = try await failure(of: "S: 220 Ready", user: "demo\r\nDELE x")
        #expect(user == .authenticationFailed(reason: "the user name has a line break"))
        let password = try await failure(
            of: "S: 220 Ready\nC: USER demo\nS: 331 Password", password: "secret\nDELE x")
        #expect(password == .authenticationFailed(reason: "the password has a line break"))
    }

    @Test func whatTheUserRefusesEndsTheConnection() async throws {
        let server = try TranscriptServer(
            Transcript(name: "inline", text: "S: 220 Ready\nC: USER demo\nS: 331 Password"))
        await #expect(throws: VFSError.cancelled) {
            _ = try await FTPSession.connect(
                to: spec(port: server.port), makeTLSConfiguration: noTLS,
                needCredential: { _ in throw CancellationError() })
        }
        try await server.finish()
    }

    @Test func theTimeOfThePromptDoesNotCount() async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: login))
        let clock = ManualClock()
        let session = try await FTPSession.connect(
            to: spec(port: server.port), makeTLSConfiguration: noTLS,
            needCredential: { _ in
                clock.advance(by: .seconds(600))
                return Secret(bytes: "secret".utf8)
            }, clock: clock)
        await session.disconnect()
        try await server.finish()
    }

    @Test func withoutAUserNameNothingIsSent() async throws {
        await #expect(throws: VFSError.authenticationFailed(reason: "no user name")) {
            _ = try await FTPSession.connect(
                to: ConnectionSpec(protocol: .ftp, host: "127.0.0.1"), makeTLSConfiguration: noTLS,
                needCredential: { _ in throw CancellationError() })
        }
    }

    @Test func nobodyListens() async throws {
        // The kernel gives port 1 to nobody, unlike one that was just closed.
        await #expect(throws: VFSError.connectionRefused) {
            _ = try await FTPSession.connect(
                to: spec(port: 1), makeTLSConfiguration: noTLS,
                needCredential: { _ in throw CancellationError() }
            )
        }
    }

    // MARK: - TLS

    @Test func withoutAUTHTLSNoUserNameIsSent() async throws {
        for reply in ["500 Unknown command", "534 No", "200 Fine"] {
            let error = try await failure(of: "S: 220 Ready\nC: AUTH TLS\nS: \(reply)", protocol: .ftpsExplicit)
            #expect(error == .unsupported(operation: "AUTH TLS"))
        }
    }

    @Test(arguments: [
        // A whole reply, which would count as the answer to USER, and the start of one.
        "S: 230 Logged in", "S: 230-Logged in",
    ])
    func clearTextAfter234IsNotPartOfTheTLSSession(injected: String) async throws {
        let error = try await failure(
            of: "S: 220 Ready\nC: AUTH TLS\nS: 234 Go on\n\(injected)", protocol: .ftpsExplicit,
            makeTLSConfiguration: slowTLS)
        guard case .protocolViolation = error else {
            Issue.record("\(String(describing: error))")
            return
        }
    }

    /// A transcript cannot end inside a line.
    @Test func aPartOfALineAfter234IsNotPartOfTheTLSSession() async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        let client = Task { [port = listener.port] in
            _ = try await FTPSession.connect(
                to: spec(.ftpsExplicit, port: port), makeTLSConfiguration: slowTLS,
                needCredential: { _ in throw CancellationError() })
        }
        try await onDedicatedThread {
            let deadline = ContinuousClock.now + .seconds(10)
            let socket = try listener.accept(deadline: deadline)
            try socket.write(Array("220 Ready\r\n".utf8), deadline: deadline)
            #expect(try socket.readLine(deadline: deadline) == Array("AUTH TLS\r\n".utf8))
            try socket.write(Array("234 Go on\r\n230 Log".utf8), deadline: deadline)
            // Not even the first message of the handshake.
            #expect(throws: LoopbackSocket.Failure.closed) { _ = try socket.readLine(deadline: deadline) }
        }
        await #expect(throws: VFSError.protocolViolation(detail: "the FTP server sent clear text before TLS")) {
            try await client.value
        }
    }

    // MARK: - Commands

    @Test(arguments: ["a\rb", "a\nb", "a\r\nDELE b"])
    func aPathWithALineBreakIsNeverSent(path: String) async throws {
        try await play(login) { session in
            await #expect(throws: VFSError.nameInvalid(path)) {
                _ = try await session.command("SIZE", Array(path.utf8))
            }
        }
    }

    @Test func aCommandWaitsForTheReplyToTheOneBefore() async throws {
        try await play(login + "C: SIZE a\nS[delay=100]: 213 1\nC: SIZE a\nS[delay=100]: 213 2\nC: SIZE a\nS: 213 3") {
            session in
            let sizes = try await withThrowingTaskGroup(of: String.self) { group in
                for _ in 1...3 { group.addTask { try await session.command("SIZE", Array("a".utf8)).text } }
                return try await group.reduce(into: []) { $0.append($1) }
            }
            #expect(sizes.sorted() == ["1", "2", "3"])
        }
    }

    @Test func aReplyWithoutACommandEndsTheSession() async throws {
        try await play(login + "C: NOOP\nS: 200 OK\nS: 200 OK") { session in
            _ = try await session.command(CommandLine("NOOP"))
            // A command that is sent before the second reply arrives would take it for its own.
            try await waitUntil { (try? await session.connection.addresses()) == nil }
            await #expect(throws: VFSError.protocolViolation(detail: "FTP reply without a command")) {
                _ = try await session.command(CommandLine("PWD"))
            }
        }
    }

    @Test func a421AfterTheLoginIsALostConnection() async throws {
        try await play(login + "C: NOOP\nS: 421 Idle for too long") { session in
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
        }
    }

    @Test func aCommandWithoutAReplyTimesOut() async throws {
        let clock = ManualClock()
        try await play(login + "C: NOOP", clock: clock) { session in
            let command = Task { try await session.command(CommandLine("NOOP")) }
            // The keep-alive has been cancelled, and only the limit of the command sleeps.
            try await waitUntil { await session.isWaitingForReply && clock.sleeperCount == 1 }
            clock.advance(by: .seconds(30))
            await #expect(throws: VFSError.timedOut) { _ = try await command.value }
        }
    }

    @Test func aServerThatSaysNothingTimesOut() async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        await #expect(throws: VFSError.timedOut) {
            _ = try await FTPSession.connect(
                to: spec(port: listener.port), makeTLSConfiguration: noTLS,
                needCredential: { _ in throw CancellationError() },
                limits: FTPTimeLimits(connect: .milliseconds(100)))
        }
    }

    @Test func aCancelledCommandClosesTheSocketWithinASecond() async throws {
        try await play(login + "C: NOOP") { session in
            let command = Task { try await session.command(CommandLine("NOOP")) }
            try await waitUntil { await session.isWaitingForReply }
            command.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await command.value }
        } closing: { server in
            // Without `disconnect`: the cancellation alone closes the socket.
            let time = try await ContinuousClock().measure { try await server.finish() }
            #expect(time < .seconds(1))
        }
    }

    /// The others may be tried again.
    @Test func cancellingOneCommandLosesTheConnectionForTheOthers() async throws {
        try await play(login + "C: NOOP") { session in
            let first = Task { try await session.command(CommandLine("NOOP")) }
            try await waitUntil { await session.isWaitingForReply }
            let second = Task { try await session.command(CommandLine("PWD")) }
            try await waitUntil { await session.waitingCommands == 1 }
            first.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await first.value }
            await #expect(throws: VFSError.connectionLost) { _ = try await second.value }
        }
    }

    @Test func aCommandThatIsCancelledBeforeItsTurnLeavesTheSessionUsable() async throws {
        try await play(login + "C: NOOP\nS[delay=300]: 200 OK\nC: PWD\nS: 257 \"/\"") { session in
            let first = Task { try await session.command(CommandLine("NOOP")) }
            try await waitUntil { await session.isWaitingForReply }
            let second = Task { try await session.command(CommandLine("SIZE")) }
            second.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await second.value }
            #expect(try await first.value.code == 200)
            #expect(try await session.command(CommandLine("PWD")).code == 257)
        }
    }

    /// The pool asks for a new password after a refusal, and waits after a busy server.
    @Test(
        arguments: [
            ("Sorry, the maximum number of clients (2) for this user are already connected.", true),
            ("Sorry, the maximum number of clients from your host are already connected.", true),
            ("Too many connections (8) from this IP", true),
            ("There are TOO MANY USERS, try again later", true),
            ("Too many clients logged in", true),
            ("Maximum number of allowed connections reached", true),
            ("Connection limit reached", true),
            ("Too many concurrent sessions", true),
            ("Login incorrect.", false),
            ("Not logged in.", false),
            ("Too many login attempts", false),
            ("Maximum login attempts exceeded", false),
            ("Too many failed logins", false),
            ("Too many authentication failures", false),
        ], ["USER", "PASS"])
    func a530ThatIsAboutConnections(_ reply: (text: String, isBusy: Bool), to command: String) async throws {
        let asked = command == "PASS" ? "S: 331 Password\nC: PASS secret\n" : ""
        let error = try await failure(of: "S: 220 Ready\nC: USER demo\n\(asked)S: 530 \(reply.text)")
        #expect(error == (reply.isBusy ? .serverBusy() : .authenticationFailed(reason: reply.text)))
    }

    // MARK: - Keep-alive and the end

    @Test func anIdleSessionSendsNOOP() async throws {
        let clock = ManualClock()
        try await play(login + "C: NOOP\nS: 200 OK\nC: NOOP\nS: 200 OK\nC: PWD\nS: 257 \"/\"", clock: clock) {
            session in
            for _ in 1...2 {
                await clock.waitForSleeper()
                clock.advance(by: .seconds(30))
                try await waitUntil { await !session.isWaitingForReply && clock.sleeperCount == 1 }
            }
            #expect(try await session.command(CommandLine("PWD")).code == 257)
        }
    }

    @Test func disconnectForgetsThePassword() async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: login))
        let isErased = Mutex(false)
        let session = try await FTPSession.connect(
            to: spec(port: server.port), makeTLSConfiguration: noTLS,
            needCredential: { _ in
                Secret(bytes: "secret".utf8) { bytes in isErased.withLock { $0 = bytes.allSatisfy { $0 == 0 } } }
            })
        #expect(await session.holdsPassword)
        #expect(!isErased.withLock { $0 })
        await session.disconnect()
        #expect(await !session.holdsPassword)
        #expect(isErased.withLock { $0 })
        try await server.finish()
        await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
    }

    @Test func aSessionThatNobodyUsesClosesItsSocket() async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: login))
        _ = try await FTPSession.connect(
            to: spec(port: server.port), makeTLSConfiguration: noTLS,
            needCredential: { _ in Secret(bytes: "secret".utf8) })
        try await server.finish()
    }

    // MARK: - Helpers

    struct Played {
        let id: ConnectionID
        let requests: [CredentialRequest]
    }

    /// Plays `script` to a session that logs in as `demo` with the password `secret`.
    @discardableResult
    private func play(
        _ script: String, anonymously: Bool = false, clock: any Clock<Duration> = SuspendingClock(),
        _ body: (FTPSession) async throws -> Void, closing: ((TranscriptServer) async throws -> Void)? = nil
    ) async throws -> Played {
        let server = try TranscriptServer(Transcript(name: "inline", text: script))
        let spec = spec(port: server.port)
        let requests = Mutex<[CredentialRequest]>([])
        let session = try await FTPSession.connect(
            to: spec, anonymously: anonymously, makeTLSConfiguration: noTLS,
            needCredential: { request in
                requests.withLock { $0.append(request) }
                return Secret(bytes: "secret".utf8)
            }, clock: clock)
        try await body(session)
        try await closing?(server)
        await session.disconnect()
        try await server.finish()
        return Played(id: spec.id, requests: requests.withLock { $0 })
    }

    /// The error of a connection attempt, which must also close the connection.
    private func failure(
        of script: String, protocol: ConnectionProtocol = .ftp, user: String = "demo", password: String = "secret",
        makeTLSConfiguration: @escaping @Sendable () throws -> TLSConfiguration = noTLS
    ) async throws -> VFSError? {
        let server = try TranscriptServer(Transcript(name: "inline", text: script))
        let error = await #expect(throws: VFSError.self) {
            _ = try await FTPSession.connect(
                to: spec(`protocol`, port: server.port, user: user), makeTLSConfiguration: makeTLSConfiguration,
                needCredential: { _ in Secret(bytes: password.utf8) })
        }
        try await server.finish()
        return error
    }
}

/// The control connection of FTPS with a real TLS server.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_ControlTLS {
    @Test(arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit])
    func everythingAfterAUTHTLSIsEncrypted(protocol: ConnectionProtocol) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: `protocol` == .ftpsImplicit) { tls in
            let session = try await logIn(`protocol`, to: tls)
            await session.disconnect()
        }
        var expected = [
            "USER demo", "PASS secret", "PBSZ 0", "PROT P", "FEAT", "TYPE I", "SYST", "PWD",
        ].map { FTPSServer.Line(text: $0, isEncrypted: true) }
        if `protocol` == .ftpsExplicit { expected.insert(.init(text: "AUTH TLS", isEncrypted: false), at: 0) }
        #expect(server.lines == expected)
    }

    @Test func aRefusedPROTPFailsTheConnection() async throws {
        let server = FTPSServer(refusing: ["PROT P"])
        try await server.run(isImplicit: false) { tls in
            await #expect(throws: VFSError.unsupported(operation: "PROT P")) {
                _ = try await logIn(.ftpsExplicit, to: tls)
            }
        }
        #expect(server.lines.last?.text == "PROT P")
    }

    @Test(arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit])
    func aCertificateThatIsNotTrustedEndsTheConnectionBeforeUSER(protocol: ConnectionProtocol) async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: `protocol` == .ftpsImplicit) { tls in
            var configuration = TLSConfiguration.makeClientConfiguration()
            configuration.trustRoots = .certificates([])
            let trustsNothing = configuration
            let error = await #expect(throws: VFSError.self) {
                _ = try await logIn(`protocol`, to: tls, configuration: trustsNothing)
            }
            #expect(error == .certificateRejected(reason: "the certificate could not be verified"))
        }
        #expect(!server.lines.contains { $0.text != "AUTH TLS" })
    }

    @Test func theCertificateHasToNameTheHost() async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: false, certificateNames: "DNS:localhost") { tls in
            await #expect(throws: VFSError.certificateRejected(reason: "the certificate could not be verified")) {
                _ = try await logIn(.ftpsExplicit, to: tls)
            }
            #expect(!server.lines.contains { $0.text != "AUTH TLS" })
            // The only connection to `localhost` in this target. Somebody else can have the port on `::1`, but rarely.
            let session = try await logIn(.ftpsExplicit, to: tls, host: "localhost")
            await session.disconnect()
        }
    }

    @Test func implicitTLSDoesNotAcceptAGreetingInClear() async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: "S: 220 Ready"))
        await #expect(throws: VFSError.protocolViolation(detail: "the FTP server sent clear text before TLS")) {
            _ = try await FTPSession.connect(
                to: spec(.ftpsImplicit, port: server.port), makeTLSConfiguration: slowTLS,
                needCredential: { _ in throw CancellationError() })
        }
        try await server.finish()
    }

    /// The end of TLS would wait for the server, which no longer answers.
    @Test func cancellationDoesNotWaitForTheEndOfTLS() async throws {
        let server = FTPSServer(silentAfter: "NOOP")
        try await server.run(isImplicit: true) { tls in
            let session = try await logIn(.ftpsImplicit, to: tls)
            let command = Task { try await session.command(CommandLine("NOOP")) }
            try await waitUntil { server.lines.last?.text == "NOOP" }
            let time = try await ContinuousClock().measure {
                command.cancel()
                try await waitUntil { server.hasEnded }
            }
            #expect(time < .seconds(1))
            await #expect(throws: VFSError.cancelled) { _ = try await command.value }
        }
    }

    @Test func cancellationEndsAConnectionAttempt() async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        let task = Task { [port = listener.port] in
            _ = try await FTPSession.connect(
                to: spec(.ftpsImplicit, port: port),
                makeTLSConfiguration: { .makeClientConfiguration() },
                needCredential: { _ in throw CancellationError() })
        }
        let time = try await onDedicatedThread {
            let deadline = ContinuousClock.now + .seconds(10)
            let socket = try listener.accept(deadline: deadline)
            // The first message of the handshake.
            _ = try socket.read(deadline: deadline)
            task.cancel()
            return try ContinuousClock().measure {
                while try !socket.read(deadline: deadline).isEmpty {}
            }
        }
        #expect(time < .seconds(1))
        await #expect(throws: VFSError.cancelled) { try await task.value }
    }
}

/// Logs in as `demo`, and trusts the certificate of `server` if `configuration` does not say otherwise.
func logIn(
    _ protocol: ConnectionProtocol, to server: TLSServer, host: String = "127.0.0.1",
    configuration: TLSConfiguration? = nil
) async throws -> FTPSession {
    let configuration = configuration ?? server.clientConfiguration()
    var spec = spec(`protocol`, port: UInt16(server.port))
    spec.host = host
    return try await FTPSession.connect(
        to: spec, makeTLSConfiguration: { configuration }, needCredential: { _ in Secret(bytes: "secret".utf8) })
}

func spec(_ protocol: ConnectionProtocol = .ftp, port: UInt16, user: String = "demo") -> ConnectionSpec {
    var spec = ConnectionSpec(protocol: `protocol`, host: "127.0.0.1")
    spec.port = port
    spec.user = user
    return spec
}

private struct UnexpectedTLS: Error {}
/// Leaves time for the text that the server sends too early.
private let slowTLS: @Sendable () throws -> TLSConfiguration = {
    Thread.sleep(forTimeInterval: 0.3)
    return .makeClientConfiguration()
}
let noTLS: @Sendable () throws -> TLSConfiguration = { throw UnexpectedTLS() }
