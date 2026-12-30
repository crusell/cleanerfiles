import Diagnostics
import Foundation
import NIOSSL
import TestSupport
import Testing
import VFS

@testable import FTPBackend

/// A session that replaces its control connection (protocols.md sections 2.3 and 6.2). The tests take the turn and
/// give it back, as the caller of `reconnect` does.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Unit_FTP_Reconnect {
    @Test(arguments: [ConnectionProtocol.ftpsExplicit, .ftpsImplicit])
    func theWholeLoginIsRepeatedWithTheKeptPassword(protocol: ConnectionProtocol) async throws {
        // What the server says now does not replace what the first login was told.
        let server = FTPSServer { $0 == 1 && $1 == "SYST" ? .reply("215 Another") : nil }
        let asked = Recorder<CredentialRequest>()
        try await server.run(isImplicit: `protocol` == .ftpsImplicit) { tls in
            let session = try await connect(`protocol`, to: tls, asked: asked)
            let first = try #require(await session.tls)
            let old = await session.connection
            try await reconnect(session)
            let second = try #require(await session.tls)
            #expect(second !== first)
            let forData = try await session.dataTLS()
            #expect(forData === second)
            #expect(session.system == "UNIX")
            await #expect(throws: VFSError.connectionLost) { _ = try await old.addresses() }
            await session.disconnect()
            #expect(await !session.holdsPassword)
        }
        #expect(asked.values.count == 1)
        var expected = [
            "USER demo", "PASS secret", "PBSZ 0", "PROT P", "FEAT", "TYPE I", "SYST", "PWD",
        ].map { FTPSServer.Line(text: $0, isEncrypted: true) }
        if `protocol` == .ftpsExplicit { expected.insert(.init(text: "AUTH TLS", isEncrypted: false), at: 0) }
        #expect(server.linesByConnection == [expected, expected])
    }

    @Test func aRefusedLoginClosesTheSession() async throws {
        let server = FTPSServer { $0 == 1 && $1 == "PASS secret" ? .reply("530 No") : nil }
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(.ftpsExplicit, to: tls)
            try await session.takeTurn()
            await #expect(throws: VFSError.authenticationFailed(reason: "No")) { try await session.reconnect() }
            await #expect(throws: VFSError.connectionLost) { _ = try await session.dataTLS() }
            await session.endTurn()
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
        }
    }

    @Test func withoutAKeptPasswordNobodyIsAsked() async throws {
        let server = FTPSServer { $0 == 0 && $1 == "USER demo" ? .reply("230 No password") : nil }
        let asked = Recorder<CredentialRequest>()
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls, asked: asked)
            await #expect(throws: VFSError.authenticationFailed(reason: "no password")) {
                try await reconnect(session)
            }
        }
        #expect(asked.values.isEmpty)
        #expect(server.linesByConnection.last?.map(\.text) == ["USER demo"])
    }

    /// `421` is how a server closes an idle connection.
    @Test func aConnectionThatTheServerHasClosedIsReplaced() async throws {
        let server = FTPSServer { $0 == 0 && $1 == "NOOP" ? .reply("421 Bye") : nil }
        let clock = ManualClock()
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls, clock: clock)
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
            try await reconnect(session)
            // The session is open again, so the keep-alive has started.
            await clock.waitForSleeper()
            clock.advance(by: .seconds(30))
            try await waitUntil { server.linesByConnection.count == 2 && server.lines.last?.text == "NOOP" }
            #expect(try await session.command(CommandLine("PWD")).code == 257)
            await session.disconnect()
        }
    }

    @Test func afterDisconnectNothingIsOpened() async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls)
            await session.disconnect()
            await #expect(throws: VFSError.connectionLost) { try await reconnect(session) }
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
        }
        #expect(server.linesByConnection.count == 1)
    }

    @Test func disconnectEndsAReconnectThatHangs() async throws {
        let server = FTPSServer { $0 == 1 && $1 == "USER demo" ? .silence : nil }
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls)
            try await session.takeTurn()
            let reconnecting = Task { try await session.reconnect() }
            try await waitUntil { server.linesByConnection.count == 2 && server.lines.last?.text == "USER demo" }
            await session.disconnect()
            await #expect(throws: VFSError.connectionLost) { try await reconnecting.value }
            try await waitUntil { server.hasEnded }
            await #expect(throws: VFSError.connectionLost) { try await session.reconnect() }
            await session.endTurn()
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
        }
        #expect(server.linesByConnection.count == 2)
    }

    /// The session must not count as open then.
    @Test func disconnectRightAfterTheLastReplyWins() async throws {
        let mayReply = DispatchSemaphore(value: 0)
        let server = FTPSServer { connection, command in
            if connection == 1, command == "PWD" { _ = mayReply.wait(timeout: .now() + 10) }
            return nil
        }
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls)
            try await session.takeTurn()
            let reconnecting = Task { try await session.reconnect() }
            try await waitUntil { server.linesByConnection.count == 2 && server.lines.last?.text == "PWD" }
            await session.disconnectBeforeAReplyIsSeen { mayReply.signal() }
            await #expect(throws: VFSError.connectionLost) { try await reconnecting.value }
            await #expect(throws: VFSError.connectionLost) { try await session.reconnect() }
            await session.endTurn()
        }
        #expect(server.linesByConnection.count == 2)
    }

    @Test func cancellationEndsTheNewConnectionWithinASecond() async throws {
        let server = FTPSServer { $0 == 1 && $1 == "PBSZ 0" ? .silence : nil }
        try await server.run(isImplicit: true) { tls in
            let session = try await connect(.ftpsImplicit, to: tls)
            try await session.takeTurn()
            let reconnecting = Task { try await session.reconnect() }
            try await waitUntil { server.lines.last?.text == "PBSZ 0" && server.linesByConnection.count == 2 }
            let time = try await ContinuousClock().measure {
                reconnecting.cancel()
                try await waitUntil { server.hasEnded }
            }
            #expect(time < .seconds(1))
            await #expect(throws: VFSError.cancelled) { try await reconnecting.value }
            await session.endTurn()
            await #expect(throws: VFSError.connectionLost) { _ = try await session.command(CommandLine("NOOP")) }
        }
    }

    @Test func aWaitingCommandRunsOnTheNewConnection() async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls)
            try await session.takeTurn()
            let command = Task { try await session.command(CommandLine("NOOP")) }
            try await waitUntil { await session.waitingCommands == 1 }
            try await session.reconnect()
            await session.endTurn()
            #expect(try await command.value.code == 200)
            await session.disconnect()
        }
        #expect(server.linesByConnection.map { $0.filter { $0.text == "NOOP" }.count } == [0, 1])
    }

    /// Or a data connection could go out in clear text.
    @Test func anFTPSSessionBetweenTwoConnectionsGivesNoDataTLS() async throws {
        let server = FTPSServer { $0 == 1 && $1 == "AUTH TLS" ? .silence : nil }
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(.ftpsExplicit, to: tls)
            try await session.takeTurn()
            let reconnecting = Task { try await session.reconnect() }
            try await waitUntil { server.linesByConnection.count == 2 && server.lines.last?.text == "AUTH TLS" }
            #expect(await session.isSecure)
            #expect(await session.tls == nil)
            await #expect(throws: VFSError.connectionLost) { _ = try await session.dataTLS() }
            reconnecting.cancel()
            await #expect(throws: VFSError.cancelled) { try await reconnecting.value }
            await session.endTurn()
        }
    }

    @Test func plainFTPHasNoDataTLS() async throws {
        let server = FTPSServer()
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls)
            for _ in 1...2 {
                let forData = try await session.dataTLS()
                #expect(forData == nil)
                #expect(await !session.isSecure)
                try await reconnect(session)
            }
            await session.disconnect()
        }
    }

    /// `EPSV` is remembered for the session, `EPRT` for one control connection (protocols.md section 6.3).
    @Test(arguments: [FTPDataMode.passive, .active])
    func whatIsRememberedAboutARefusedCommand(mode: FTPDataMode) async throws {
        let server = FTPSServer { _, command in
            switch command.prefix(4) {
            case "EPSV", "EPRT": .reply("500 Unknown")
            case "PASV", "PORT": .reply("550 No")
            default: nil
            }
        }
        try await server.run(isImplicit: false) { tls in
            let session = try await connect(to: tls, mode: mode)
            await #expect(throws: VFSError.self) { _ = try await session.download("LIST") }
            try await reconnect(session)
            await #expect(throws: VFSError.self) { _ = try await session.download("LIST") }
            await session.disconnect()
        }
        let sent = server.linesByConnection.last?.map { String($0.text.prefix(4)) }.suffix(2)
        #expect(sent == (mode == .passive ? ["PWD", "PASV"] : ["EPRT", "PORT"]))
    }

    // MARK: - Helpers

    /// Logs in to `server` as `demo`. `asked` records each request for the password.
    private func connect(
        _ protocol: ConnectionProtocol = .ftp, to server: TLSServer, mode: FTPDataMode = .passive,
        clock: any Clock<Duration> = SuspendingClock(), asked: Recorder<CredentialRequest> = Recorder()
    ) async throws -> FTPSession {
        var spec = spec(`protocol`, port: UInt16(server.port))
        spec.host = "localhost"
        let configuration = server.clientConfiguration()
        return try await FTPSession.connect(
            to: spec, mode: mode, makeTLSConfiguration: { configuration },
            needCredential: { request in
                asked.append(request)
                return Secret(bytes: "secret".utf8)
            }, clock: clock)
    }

    /// With the turn, which is given back also when it fails.
    private func reconnect(_ session: FTPSession) async throws {
        try await session.takeTurn()
        do {
            try await session.reconnect()
        } catch {
            await session.endTurn()
            throw error
        }
        await session.endTurn()
    }
}

extension FTPSession {
    /// Keeps the session busy until the reply that `allowReply` lets the server send has come, and disconnects before
    /// the command behind it can go on.
    fileprivate func disconnectBeforeAReplyIsSeen(allowReply: () -> Void) {
        allowReply()
        Thread.sleep(forTimeInterval: 0.1)
        disconnect()
    }
}
