import Diagnostics
import EngineProtocol
import FTPBackend
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// The FTP factory through the real pools, against a server in this process.
@Suite(.tags(.ftp), .timeLimit(.minutes(2)))
struct Unit_Engine_FTPLink {
    // MARK: The factory

    @Test(arguments: [ConnectionProtocol.ftp, .ftpsExplicit, .ftpsImplicit])
    func everyKindOfFTPIsRegistered(_ kind: ConnectionProtocol) throws {
        let registry = BackendRegistry()
        var spec = ConnectionSpec(protocol: kind, host: "h")
        #expect(try registry.makeLink(for: spec, BackendContext()) is FTPLink)
        spec.options = .webdav(WebDAVOptions())
        #expect(throws: VFSError.nameInvalid("options")) { try registry.makeLink(for: spec, BackendContext()) }
    }

    // MARK: One question and one login

    @Test func everySessionLogsInWithTheOnePassword() async throws {
        try await withPool { pool in
            try await pool.connect()
            #expect(pool.server.record.connections.count == 1, "The browse session is that of the login")
            let transfers = try await pool.openTransfers(3)
            try await pool.stat()
            for transfer in transfers { _ = try await transfer.fileSystem.stat(.root, followSymlinks: false) }
            #expect(pool.server.record.connections.map(\.passes) == [1, 1, 1, 1])
            #expect(pool.server.record.connections.allSatisfy { $0.isLoggedIn && $0.isOpen })
            #expect(pool.status.transferSlots == 3)
            #expect(pool.questions == 1)
        }
    }

    /// One control connection does one thing at a time, and the pool gives it to both.
    @Test func aStatWaitsForAHeldListing() async throws {
        try await withPool { pool in
            pool.server.set {
                $0.files["/a"] = [1, 2, 3]
                $0.holdsListings = true
            }
            try await pool.connect()
            let files = try await pool.fileSystem()
            let ended = Recorder<String>()
            let listing = Task {
                var names: [String] = []
                for try await batch in files.list(.root) { names += batch.map(\.name.display) }
                ended.append("list")
                return names
            }
            try await pool.server.wait { $0.heldListings == 1 }
            let looking = Task {
                let entry = try await files.stat(.named("a"), followSymlinks: false)
                ended.append("stat")
                return entry.size
            }
            let link = try #require(pool.links.values.first)
            try await waitUntil { await link.waitingCommands == 1 }
            #expect(!pool.server.record.commands.contains("MLST"))
            pool.server.releaseListings()
            #expect(try await looking.value == 3)
            #expect(try await listing.value == ["a"])
            #expect(Set(ended.values) == ["list", "stat"])
            let commands = pool.server.record.commands.filter { ["MLSD", "MLST"].contains($0) }
            #expect(commands == ["MLSD", "MLST"])
            #expect(pool.server.record.connections.count == 1)
        }
    }

    @Test func anAnonymousConnectionNeverAsks() async throws {
        try await withPool(
            password: "anonymous",
            change: {
                var options = FTPOptions()
                options.anonymous = true
                $0.options = .ftp(options)
                $0.user = nil
            },
            { pool in
                try await pool.pools.connect(pool.spec, certificatePin: nil, prompts: pool.broker)()
                _ = try await pool.openTransfers(1)
                #expect(pool.server.record.connections.map(\.user) == ["anonymous", "anonymous"])
                #expect(pool.questions == 0)
            })
    }

    @Test func aRefusedAnonymousLoginIsFinal() async throws {
        try await withPool(
            change: {
                var options = FTPOptions()
                options.anonymous = true
                $0.options = .ftp(options)
            },
            { pool in
                await expectRefusal {
                    try await pool.pools.connect(pool.spec, certificatePin: nil, prompts: pool.broker)()
                }
                #expect(pool.questions == 0)
                #expect(pool.server.record.connections.count == 1)
            })
    }

    // MARK: TLS

    @Test(arguments: [FTPPoolServer.Mode.explicitTLS, .implicitTLS])
    func bothKindsOfFTPSConnect(_ mode: FTPPoolServer.Mode) async throws {
        try await withPool(mode) { pool in
            let connecting = pool.beginConnect()
            let question = await pool.app.nextQuestion()
            guard case .confirmCertificate(let request) = question.request else {
                throw Unexpected(request: question.request)
            }
            #expect(request.connection == pool.spec.id)
            #expect(request.port == UInt16(pool.server.port))
            #expect(!pool.server.record.commands.contains("USER"))
            try pool.app.answer(question.id, CertificateDecision.accept)
            try await pool.answerPassword()
            try await connecting.value

            // The accepted certificate counts for the further sessions and for a reconnection.
            _ = try await pool.openTransfers(1)
            try await pool.lose()
            try await pool.reconnect(1)
            #expect(pool.questions == 2)
        }
    }

    @Test(arguments: [FTPPoolServer.Mode.explicitTLS, .implicitTLS])
    func aServerThatHangsUpDuringTheCertificateQuestionGetsAnotherLogin(_ mode: FTPPoolServer.Mode) async throws {
        try await withPool(mode) { pool in
            let connecting = pool.beginConnect()
            let question = await pool.app.nextQuestion()
            await pool.server.hangUp()
            try await pool.server.wait { $0.connections.allSatisfy { !$0.isOpen } }
            // The client may or may not have noticed.
            try pool.app.answer(question.id, CertificateDecision.accept)
            // The app double would stop the whole run if the time limit came while it waits for a question.
            try await pool.server.wait { $0.connections.count == 2 }
            try await pool.answerPassword()
            try await connecting.value
            #expect(pool.questions == 2)
            #expect(pool.server.record.connections.count == 2)
        }
    }

    @Test func aCertificateRefusedAfterTheServerHungUpEndsTheAttempt() async throws {
        try await withPool(.explicitTLS) { pool in
            let connecting = pool.beginConnect()
            let question = await pool.app.nextQuestion()
            await pool.server.hangUp()
            try await pool.server.wait { $0.connections.allSatisfy { !$0.isOpen } }
            try pool.app.answer(question.id, CertificateDecision.cancel)
            await #expect(throws: VFSError.self) { try await connecting.value }
            #expect(pool.server.record.connections.count == 1)
            #expect(pool.questions == 1)
        }
    }

    @Test func aDisconnectEndsTheCertificateQuestion() async throws {
        try await withPool(.explicitTLS) { pool in
            let connecting = pool.beginConnect()
            _ = await pool.app.nextQuestion()
            await pool.server.hangUp()
            try await pool.server.wait { $0.connections.allSatisfy { !$0.isOpen } }
            await pool.disconnect()
            await #expect(throws: VFSError.cancelled) { try await connecting.value }
            #expect(pool.states.last == .disconnected(.requested))
        }
    }

    /// The pin of the context. The certificate of a data connection must be the same.
    @Test func thePinExcusesTheCertificate() async throws {
        try await withPool(.explicitTLS) { pool in
            pool.server.set { $0.files["/a"] = [1] }
            let connecting = pool.beginConnect(pin: try await TestCertificate.usual().sha256)
            try await pool.answerPassword()
            try await connecting.value
            var names: [String] = []
            for try await batch in try await pool.fileSystem().list(.root) { names += batch.map(\.name.display) }
            #expect(names == ["a"])
            #expect(pool.questions == 1)
        }
    }

    @Test func aNewCertificateStopsAReconnectionWithoutAQuestion() async throws {
        try await withPool(.explicitTLS) { pool in
            let connecting = pool.beginConnect(pin: try await TestCertificate.usual().sha256)
            try await pool.answerPassword()
            try await connecting.value
            let changed = try await TestCertificate.changed()
            try await pool.lose()
            pool.server.set { $0.certificate = changed }
            try await pool.waitForDelay(1)
            pool.clock.advance(by: .seconds(1))
            try await waitUntil {
                if case .disconnected(.failed(.certificateRejected)) = pool.states.last { true } else { false }
            }
            #expect(pool.questions == 1)
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func explicitTLSNeverFallsBackToClearText() async throws {
        try await withPool(.explicitTLS) { pool in
            pool.server.set { $0.refusesAuthTLS = true }
            await #expect(throws: VFSError.unsupported(operation: "AUTH TLS")) {
                try await pool.beginConnect().value
            }
            #expect(pool.server.record.commands == ["AUTH"])
            #expect(pool.questions == 0)
        }
    }

    // MARK: Keep-alive

    @Test func idleSessionsSendNOOPAtTheInterval() async throws {
        try await withPool(keepAlive: .seconds(11)) { pool in
            try await pool.connect()
            for transfer in try await pool.openTransfers(3) { await transfer.close() }
            let link = try #require(pool.links.values.first)
            try await waitUntil { pool.ftpClock.sleeps == Array(repeating: .seconds(11), count: 4) }

            pool.ftpClock.advance(by: .milliseconds(10_999))
            // All four still sleep, so none can have begun to send.
            #expect(pool.ftpClock.sleeps == Array(repeating: .seconds(11), count: 4))
            #expect(pool.server.record.connections.map(\.noops) == [0, 0, 0, 0])
            #expect(await link.answeredKeepAlives == [0, 0, 0, 0])

            pool.ftpClock.advance(by: .milliseconds(1))
            try await waitUntil { await link.answeredKeepAlives == [1, 1, 1, 1] }
            #expect(pool.server.record.connections.map(\.noops) == [1, 1, 1, 1])
        }
    }

    /// From `hello` and `updateSettings` to the server.
    @Test(.engineFixture) func theEngineTakesTheIntervalFromTheSettings() async throws {
        let server = try await FTPPoolServer()
        let fixture = try #require(EngineFixture.current)
        let engine = fixture.makeEngine()
        let clock = ManualClock()
        engine.backends.register(.ftp, FTPLinks(clock: clock).makeLink)
        let client = Client(engine)
        let specs = (0..<3).map { _ in Self.spec(server) }
        @Sendable func connect(_ spec: ConnectionSpec) async throws {
            let connecting = client.post(.connect(spec, certificatePin: nil))
            let question = await client.app.nextQuestion()
            try client.app.answer(question.id, CredentialReply.secret(Secret(bytes: "secret".utf8)))
            try #require(await connecting.reply == .done)
        }
        try await withCleanup {
            var settings = EngineSettings()
            settings.keepAliveSeconds = 7
            client.post(.hello(fixture.hello(settings)))
            try await connect(specs[0])
            try await waitUntil { clock.sleeps == [.seconds(7)] }
            clock.advance(by: .milliseconds(6_999))
            // It still sleeps, so it cannot have begun to send.
            #expect(clock.sleeps == [.seconds(7)])
            #expect(server.record.connections.map(\.noops) == [0])
            clock.advance(by: .milliseconds(1))
            try await server.wait { $0.connections[0].noops == 1 }

            settings.keepAliveSeconds = 13
            #expect(await client.ask(.updateSettings(settings)) == .done)
            try await connect(specs[1])
            try await waitUntil { clock.sleeps == [.seconds(7), .seconds(13)] }
            clock.advance(by: .seconds(7))
            try await server.wait { $0.connections[0].noops == 2 }
            try await waitUntil { clock.sleeps == [.seconds(7), .seconds(13)] }
            #expect(server.record.connections.map(\.noops) == [2, 0])
            clock.advance(by: .seconds(6))
            try await server.wait { $0.connections[1].noops == 1 }
            try await waitUntil { clock.sleeps == [.seconds(7), .seconds(13)] }

            // A value that would send without a pause.
            settings.keepAliveSeconds = 0
            #expect(await client.ask(.updateSettings(settings)) == .done)
            try await connect(specs[2])
            try await waitUntil { clock.sleeps == [.seconds(1), .seconds(7), .seconds(13)] }
        } cleanup: {
            for spec in specs { await engine.pools.disconnect(spec.id)() }
            await server.stop()
        }
    }

    // MARK: Loss

    @Test func aReconnectionAsksNothing() async throws {
        try await withPool { pool in
            try await pool.connect()
            _ = try await pool.openTransfers(2)
            try await pool.lose()
            try await pool.reconnect(1)
            _ = try await pool.openTransfers(2)
            try await pool.stat()
            #expect(pool.questions == 1)
            #expect(pool.links.values.count == 1)
        }
    }

    /// A single session is replaced at once.
    @Test func aLostBrowseSessionIsReplacedWithoutAQuestion() async throws {
        try await withPool { pool in
            try await pool.connect()
            await pool.server.hangUp()
            await #expect(throws: VFSError.connectionLost) { try await pool.stat() }
            try await pool.stat()
            #expect(pool.states == [.connecting, .connected])
            #expect(pool.questions == 1)
        }
    }

    @Test func aServerThatHangsUpDuringTheQuestionGetsTheSameAnswer() async throws {
        try await withPool { pool in
            let connecting = pool.beginConnect()
            let question = await pool.app.nextQuestion()
            await pool.server.hangUp()
            try pool.givePassword(question.id)
            try await connecting.value
            #expect(pool.server.record.connections.map(\.passes) == [0, 1])
            #expect(pool.questions == 1)
        }
    }

    /// As vsftpd and others do before they hang up.
    @Test func aServerThatSaysThatItWaitedTooLongGetsTheSameAnswer() async throws {
        try await withPool { pool in
            pool.server.set { $0.loginReplies = [.atUser("331 Password\r\n421 Timeout")] }
            try await pool.connect()
            #expect(pool.server.record.connections.map(\.passes) == [0, 1])
            #expect(pool.questions == 1)
        }
    }

    // MARK: Refusals

    @Test func aWrongPasswordIsAskedForAgain() async throws {
        try await withPool { pool in
            let connecting = pool.beginConnect()
            try await pool.answerPassword("wrong")
            try await pool.answerPassword()
            try await connecting.value
            #expect(pool.questions == 2)
            #expect(pool.server.record.connections.count == 2)
            _ = try await pool.openTransfers(1)
            #expect(pool.questions == 2)
            #expect(pool.states == [.connecting, .connected])
            try await waitUntil { pool.secrets.erased.values.count == 1 }
        }
    }

    @Test func aRefusalAtUSERIsFinal() async throws {
        try await withPool { pool in
            pool.server.set { $0.loginReplies = [.atUser("530 Not you")] }
            await expectRefusal { try await pool.beginConnect().value }
            #expect(pool.questions == 0)
            #expect(pool.server.record.connections.count == 1)
        }
    }

    @Test func aServerThatIsFullLowersTheLimit() async throws {
        try await withPool { pool in
            pool.server.set { $0.maximumSessions = 2 }
            try await pool.connect()
            _ = try await pool.openTransfers(1)
            await #expect(throws: VFSError.serverBusy()) { try await pool.openTransfers(1) }
            #expect(pool.status.transferSlots == 1)
            #expect(pool.status.isConnected)
            try await pool.stat()
            #expect(pool.states == [.connecting, .connected])
            #expect(pool.questions == 1)
        }
    }

    /// The first session has the same password, so that is not what the server objects to.
    @Test func aRefusedSecondSessionLeavesTheConnection() async throws {
        try await withPool { pool in
            try await pool.connect()
            let transfers = try await pool.openTransfers(1)
            pool.server.set { $0.loginReplies = [.atPass("530 Login not allowed")] }
            for _ in 0..<2 {
                await #expect(throws: VFSError.unsupported(operation: "copy within one connection")) {
                    try await pool.pools.openSecondTransferSession(.connection(pool.spec.id))
                }
            }
            #expect(pool.server.record.connections.count == 3)
            _ = try await transfers[0].fileSystem.stat(.root, followSymlinks: false)
            #expect(pool.states == [.connecting, .connected])
            #expect(pool.questions == 1)
        }
    }

    @Test func aFullServerIsTriedAgainInAReconnection() async throws {
        try await withPool { pool in
            try await pool.connect()
            try await pool.lose()
            pool.server.set { $0.loginReplies = [.atPass("530 Too many connections")] }
            try await pool.waitForDelay(1)
            pool.clock.advance(by: .seconds(1))
            try await pool.reconnect(2)
            #expect(pool.questions == 1)
        }
    }

    // MARK: The password is gone

    @Test func afterADisconnect() async throws {
        try await withPool { pool in
            try await pool.connect()
            let transfers = try await pool.openTransfers(2)
            await transfers[0].close()
            let link = try #require(pool.links.values.first)
            #expect(await link.holdsPassword)
            #expect(pool.secrets.erased.values.isEmpty)
            await pool.disconnect()
            #expect(pool.states.last == .disconnected(.requested))
            #expect(await !link.holdsPassword)
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterAnIdleDisconnect() async throws {
        var settings = EngineSettings()
        settings.idleDisconnectSeconds = 5
        try await withPool(settings: settings) { pool in
            try await pool.connect()
            try await pool.clock.waitForSleep(.seconds(5))
            pool.clock.advance(by: .seconds(5))
            try await waitUntil { pool.states.last == .disconnected(.idle) }
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterADisconnectDuringALogin() async throws {
        try await withPool { pool in
            // The reply never ends.
            pool.server.set { $0.loginReplies = [.atPass("530-Wait")] }
            let connecting = pool.beginConnect()
            try await pool.answerPassword()
            try await pool.server.wait { $0.connections[0].passes == 1 }
            await pool.disconnect()
            await #expect(throws: VFSError.cancelled) { try await connecting.value }
            #expect(pool.states.last == .disconnected(.requested))
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterThreeWrongPasswords() async throws {
        try await withPool { pool in
            let connecting = pool.beginConnect()
            for _ in 0..<3 { try await pool.answerPassword("wrong") }
            await expectRefusal { try await connecting.value }
            #expect(pool.questions == 3)
            #expect(pool.server.record.connections.map(\.passes) == [1, 1, 1])
            try await pool.expectNoPassword(given: 3)
        }
    }

    @Test func afterAConnectThatIsLostTwice() async throws {
        try await withPool { pool in
            pool.server.set { $0.hangsUpAfterUser = 2 }
            let connecting = pool.beginConnect()
            try await pool.answerPassword()
            await #expect(throws: VFSError.connectionLost) { try await connecting.value }
            #expect(pool.questions == 1)
            #expect(pool.server.record.connections.count == 2)
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterACancelledQuestionThatFollowsARefusal() async throws {
        try await withPool { pool in
            let connecting = pool.beginConnect()
            try await pool.answerPassword("wrong")
            try pool.app.answer(await pool.app.nextQuestion().id, CredentialReply.cancelled)
            await #expect(throws: VFSError.cancelled) { try await connecting.value }
            #expect(pool.questions == 2)
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterAReconnectionThatGivesUp() async throws {
        var settings = EngineSettings()
        settings.reconnectAttempts = 2
        try await withPool(settings: settings) { pool in
            try await pool.connect()
            try await pool.lose()
            pool.server.set { $0.hangsUpAfterUser = 2 }
            for number in 1...2 {
                try await pool.waitForDelay(number)
                pool.clock.advance(by: .seconds(number))
            }
            try await waitUntil { pool.states.last == .disconnected(.failed(.connectionLost)) }
            #expect(pool.questions == 1)
            try await pool.expectNoPassword(given: 1)
        }
    }

    @Test func afterAReconnectionThatIsRefused() async throws {
        try await withPool { pool in
            try await pool.connect()
            try await pool.lose()
            pool.server.set { $0.password = Array("another".utf8) }
            try await pool.waitForDelay(1)
            pool.clock.advance(by: .seconds(1))
            try await waitUntil {
                if case .disconnected(.failed(.authenticationFailed)) = pool.states.last { true } else { false }
            }
            #expect(pool.questions == 1)
            try await pool.expectNoPassword(given: 1)
        }
    }

    /// Without the pool, which cancels the attempt too.
    @Test func closeEndsALoginAndKeepsNothing() async throws {
        try await withPool { pool in
            pool.server.set { $0.loginReplies = [.atPass("530-Wait")] }
            let link = try #require(
                try FTPLinks().makeLink(pool.spec, BackendContext()) as? FTPLink)
            let prompts = ConnectionPrompts(
                connection: pool.spec.id, broker: pool.broker, isReconnection: false, sendNotice: { _ in })
            let connecting = Task { try await link.connect(prompts: prompts) }
            try await pool.answerPassword()
            try await pool.server.wait { $0.connections[0].passes == 1 }
            #expect(await link.holdsPassword)
            await link.close()
            await #expect(throws: VFSError.cancelled) { try await connecting.value }
            #expect(await !link.holdsPassword)
            #expect(pool.secrets.erased.values == [true])
            await #expect(throws: VFSError.connectionLost) { try await link.openSession() }
            try await pool.server.wait { !$0.connections[0].isOpen }
        }
    }

    // MARK: Helpers

    private struct Unexpected: Error { let request: EngineRequest }

    private static func spec(_ server: FTPPoolServer) -> ConnectionSpec {
        let kind: ConnectionProtocol =
            switch server.mode {
            case .plain: .ftp
            case .explicitTLS: .ftpsExplicit
            case .implicitTLS: .ftpsImplicit
            }
        var spec = ConnectionSpec(protocol: kind, host: "127.0.0.1")
        spec.port = UInt16(server.port)
        spec.user = "demo"
        return spec
    }

    private func expectRefusal(
        sourceLocation: SourceLocation = #_sourceLocation, _ body: () async throws -> Void
    ) async {
        await #expect(sourceLocation: sourceLocation) {
            try await body()
        } throws: { error in
            if case VFSError.authenticationFailed = error { true } else { false }
        }
    }

    /// The app, whose secrets tell in the engine when they are overwritten.
    private final class WatchedSecrets: EngineTransport {
        let app: AppDouble
        let given = Recorder<Void>()
        /// Whether the bytes were zero.
        let erased = Recorder<Bool>()

        init(_ app: AppDouble) { self.app = app }

        func send(_ message: EngineMessage) { app.send(message) }

        func ask<Answer: Codable & Sendable>(
            _ id: RequestID, _ request: EngineRequest, reply: @escaping @Sendable (Result<Answer, any Error>) -> Void
        ) {
            app.ask(id, request) { [self] (result: Result<Answer, any Error>) in reply(result.map { watched($0) }) }
        }

        private func watched<Answer>(_ answer: Answer) -> Answer {
            guard case .secret(let secret)? = answer as? CredentialReply else { return answer }
            given.append(())
            let watched = secret.withUnsafeBytes { bytes in
                Secret(bytes: bytes, onErase: { [erased] in erased.append($0.allSatisfy { $0 == 0 }) })
            }
            return CredentialReply.secret(watched) as? Answer ?? answer
        }
    }

    /// `ConnectionPools` with one connection to the server.
    private final class Pool: Sendable {
        private final class SessionKey: Sendable {}

        let server: FTPPoolServer
        let spec: ConnectionSpec
        /// Of the pool.
        let clock = ManualClock()
        /// Of the FTP sessions.
        let ftpClock = ManualClock()
        let app = AppDouble()
        let secrets: WatchedSecrets
        let broker: PromptBroker
        let pools: ConnectionPools
        let links = Recorder<FTPLink>()
        private let key = SessionKey()

        init(_ server: FTPPoolServer, _ spec: ConnectionSpec, keepAlive: Duration, _ settings: EngineSettings) {
            self.server = server
            self.spec = spec
            secrets = WatchedSecrets(app)
            broker = PromptBroker(transport: secrets)
            let factory = FTPLinks(
                clock: ftpClock, evaluate: { _, _ in CertificateEvaluation(failures: [.untrustedIssuer], chain: []) })
            pools = ConnectionPools(
                clock: clock.engineClock, delayFactor: { 1 }, localFileSystem: { InMemoryFileSystem() },
                makeLink: { [links] spec, pin in
                    let context = BackendContext(certificatePin: pin, keepAlive: keepAlive)
                    let link = try #require(try factory.makeLink(spec, context) as? FTPLink)
                    links.append(link)
                    return link
                })
            pools.begin(session: ObjectIdentifier(key), transport: app, settings: settings)
        }

        var questions: Int { app.log.values.count(where: \.isRequest) }
        var status: SessionStatus { pools.status(of: .connection(spec.id)) }

        var states: [ConnectionState] {
            app.log.values.compactMap {
                if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
            }
        }

        func beginConnect(pin: Data? = nil) -> Task<Void, any Error> {
            let work = pools.connect(spec, certificatePin: pin, prompts: broker)
            return Task { try await work() }
        }

        func givePassword(_ id: RequestID, _ password: String = "secret") throws {
            try app.answer(id, CredentialReply.secret(Secret(bytes: password.utf8)))
        }

        /// Of the next question.
        func answerPassword(_ password: String = "secret") async throws {
            let question = await app.nextQuestion()
            guard case .needCredential(let request) = question.request else {
                throw Unexpected(request: question.request)
            }
            #expect(request.kind == .password)
            #expect(request.fileSystem == .connection(spec.id))
            try givePassword(question.id, password)
        }

        func connect() async throws {
            let connecting = beginConnect()
            try await answerPassword()
            try await connecting.value
        }

        func disconnect() async { await pools.disconnect(spec.id)() }
        func fileSystem() async throws -> any FileSystem { try await pools.fileSystem(spec.id) }
        func stat() async throws { _ = try await fileSystem().stat(.root, followSymlinks: false) }

        func openTransfers(_ count: Int) async throws -> [TransferSession] {
            var sessions: [TransferSession] = []
            for _ in 0..<count { sessions.append(try await pools.openTransferSession(.connection(spec.id))) }
            return sessions
        }

        /// The server closes everything, and the new browse session that the pool tries then.
        func lose() async throws {
            server.set { $0.hangsUpAfterUser = 1 }
            await server.hangUp()
            await #expect(throws: VFSError.connectionLost) { try await self.stat() }
            try await waitUntil { self.states.last == .reconnecting(attempt: 1) }
        }

        /// The delay before this attempt has begun.
        func waitForDelay(_ attempt: Int) async throws {
            try await waitUntil { self.states.last == .reconnecting(attempt: attempt) }
            try await clock.waitForSleep(.seconds(attempt))
        }

        /// For the first two attempts, whose delays are as long as their numbers.
        func reconnect(_ attempt: Int) async throws {
            try await waitForDelay(attempt)
            clock.advance(by: .seconds(attempt))
            try await waitUntil { self.states.last == .connected }
        }

        /// The state is `disconnected`, and nothing has one of the passwords that the app gave.
        func expectNoPassword(given: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            guard case .disconnected = states.last else {
                Issue.record("still \(String(describing: states.last))", sourceLocation: sourceLocation)
                return
            }
            #expect(secrets.given.values.count == given, sourceLocation: sourceLocation)
            try await waitUntil { self.secrets.erased.values.count >= given }
            #expect(secrets.erased.values == Array(repeating: true, count: given), sourceLocation: sourceLocation)
            #expect(links.values.count == 1, sourceLocation: sourceLocation)
            for link in links.values { #expect(await !link.holdsPassword, sourceLocation: sourceLocation) }
        }
    }

    private func withPool(
        _ mode: FTPPoolServer.Mode = .plain, password: String = "secret", keepAlive: Duration = .seconds(30),
        settings: EngineSettings = EngineSettings(), change: (inout ConnectionSpec) -> Void = { _ in },
        _ body: @escaping @Sendable (Pool) async throws -> Void
    ) async throws {
        let server = try await FTPPoolServer(mode: mode, password: password)
        var spec = Self.spec(server)
        spec.maxTransferSessions = 3
        change(&spec)
        let pool = Pool(server, spec, keepAlive: keepAlive, settings)
        try await withCleanup {
            try await body(pool)
        } cleanup: {
            await pool.disconnect()
            await server.stop()
        }
    }
}
