import CryptoKit
import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

/// An FTP server, in this process or not, and the account of the tests on it.
struct FTPPoolEndpoint: Sendable {
    let spec: ConnectionSpec
    let password: String
}

extension FTPPoolServer {
    /// `change` gets the spec of the server with `maxTransferSessions` 3.
    func endpoint(_ change: (inout ConnectionSpec) -> Void = { _ in }) -> FTPPoolEndpoint {
        let kind: ConnectionProtocol =
            switch mode {
            case .plain: .ftp
            case .explicitTLS: .ftpsExplicit
            case .implicitTLS: .ftpsImplicit
            }
        var spec = ConnectionSpec(name: "FTP", protocol: kind, host: "127.0.0.1")
        spec.port = UInt16(port)
        spec.user = "demo"
        spec.maxTransferSessions = 3
        change(&spec)
        return FTPPoolEndpoint(spec: spec, password: "secret")
    }
}

/// Stops the server also when `body` throws.
func serving(
    _ mode: FTPPoolServer.Mode = .plain, _ body: (FTPPoolServer) async throws -> Void
) async throws {
    let server = try await FTPPoolServer(mode: mode)
    try await withCleanup {
        try await body(server)
    } cleanup: {
        await server.stop()
    }
}

/// The real `ConnectionPools` with the links of `FTPLinks`, one connection, and the clocks of both.
final class FTPPoolHarness: Sendable {
    private final class SessionKey: Sendable {}

    static let keepAlive = Duration.seconds(11)

    let endpoint: FTPPoolEndpoint
    /// Of the pools and the queue.
    let clock = ManualClock()
    /// Of the FTP sessions.
    let ftpClock = ManualClock()
    /// Hears everything, unless another transport was given.
    let app = AppDouble()
    let broker: PromptBroker
    let pools: ConnectionPools
    let links = Recorder<FTPLink>()
    let local = InMemoryFileSystem(id: .local)
    private let key = SessionKey()

    var id: FileSystemID { .connection(endpoint.spec.id) }

    init(
        _ endpoint: FTPPoolEndpoint, transport: (any EngineTransport)? = nil,
        settings: EngineSettings = EngineSettings()
    ) {
        self.endpoint = endpoint
        let transport = transport ?? app
        broker = PromptBroker(transport: transport)
        // The system trusts no certificate of these tests.
        let factory = FTPLinks(
            clock: ftpClock,
            evaluate: { chain, _ in
                CertificateEvaluation(
                    failures: [.untrustedIssuer],
                    chain: chain.map {
                        CertificateSummary(
                            subject: "s", issuer: "i", notBefore: .distantPast, notAfter: .distantFuture,
                            sha256: Data(SHA256.hash(data: $0)))
                    })
            })
        pools = ConnectionPools(
            clock: clock.engineClock, delayFactor: { 1 }, localFileSystem: { [local] in local },
            makeLink: { [links] spec, pin in
                let context = BackendContext(certificatePin: pin, keepAlive: Self.keepAlive)
                let link = try #require(try factory.makeLink(spec, context) as? FTPLink)
                links.append(link)
                return link
            })
        pools.begin(session: ObjectIdentifier(key), transport: transport, settings: settings)
    }

    // MARK: What the app has seen

    var questions: [EngineRequest] {
        app.log.values.compactMap { if case .request(_, let request) = $0 { request } else { nil } }
    }

    var passwordQuestions: Int {
        questions.count { if case .needCredential = $0 { true } else { false } }
    }

    var certificateQuestions: Int {
        questions.count { if case .confirmCertificate = $0 { true } else { false } }
    }

    var states: [ConnectionState] {
        app.log.values.compactMap {
            if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
        }
    }

    // MARK: The connection

    func beginConnect() -> Task<Void, any Error> {
        let work = pools.connect(endpoint.spec, certificatePin: nil, prompts: broker)
        return Task { try await work() }
    }

    /// Accepts the certificate of an FTPS server, and then gives the password.
    func connect() async throws {
        let connecting = beginConnect()
        if endpoint.spec.protocol != .ftp {
            let (id, request) = try await nextQuestion()
            guard case .confirmCertificate = request else { throw UnexpectedQuestion(request: request) }
            try app.answer(id, CertificateDecision.accept)
        }
        let (id, request) = try await nextQuestion()
        guard case .needCredential = request else { throw UnexpectedQuestion(request: request) }
        try app.answer(id, CredentialReply.secret(Secret(bytes: endpoint.password.utf8)))
        try await withDeadline(.seconds(60)) { try await connecting.value }
    }

    private struct UnexpectedQuestion: Error { let request: EngineRequest }

    /// In a task of its own, because `nextQuestion` of the app does not survive a cancellation.
    private func nextQuestion() async throws -> AppDouble.Question {
        try await withDeadline(.seconds(60)) { [app] in await Task { await app.nextQuestion() }.value }
    }

    func disconnect() async { await pools.disconnect(endpoint.spec.id)() }
    func browse() async throws -> any FileSystem { try await pools.fileSystem(endpoint.spec.id) }
    func stat() async throws { _ = try await browse().stat(.root, followSymlinks: false) }

    func openTransfers(_ count: Int) async throws -> [TransferSession] {
        var sessions: [TransferSession] = []
        for _ in 0..<count { sessions.append(try await pools.openTransferSession(id)) }
        return sessions
    }

    /// The server closes everything, and the new browse session that the pool tries then. Returns in the delay before
    /// the first attempt, which takes a second.
    func lose(_ server: FTPPoolServer) async throws {
        server.set { $0.hangsUpAfterUser = 1 }
        await server.hangUp()
        await #expect(throws: VFSError.connectionLost) { try await self.stat() }
        try await waitUntil { self.states.last == .reconnecting(attempt: 1) }
        try await clock.waitForSleep(.seconds(1))
    }

    // MARK: The transfer queue

    /// A real one on the pools. Ends with `body`.
    func withQueue(_ body: (TransferQueue) async throws -> Void) async throws {
        let journal = FileManager.default.temporaryDirectory.appending(path: "ftp-pool-\(UUID().uuidString)")
        let queue = TransferQueue(
            journal: try Journal(directory: journal, engineBuild: "1"), sessions: pools, settings: EngineSettings(),
            clock: clock.engineClock, performer: DataPath(), retry: RetryPolicy(jitter: { 1 }))
        pools.observe(
            statusChanged: { [weak queue] in Task { await queue?.sessionsChanged() } }, jobFileSystems: { [id] in [id] }
        )
        try await withCleanup {
            try await body(queue)
        } cleanup: {
            _ = await queue.endInOrder()
            await queue.waitUntilStopped()
            try? FileManager.default.removeItem(at: journal)
        }
    }

    /// The copy of one file into a folder.
    static func copy(_ file: VFSPath, of source: FileSystemID, to folder: VFSPath, of destination: FileSystemID)
        -> JobSpec
    {
        JobSpec(
            operation: .copy(
                sources: [SourceRef(location: Location(fileSystem: source, path: file))],
                destinationDirectory: Location(fileSystem: destination, path: folder)))
    }
}

/// Disconnects also when `body` throws.
func withFTPPool(
    _ endpoint: FTPPoolEndpoint, settings: EngineSettings = EngineSettings(),
    _ body: (FTPPoolHarness) async throws -> Void
) async throws {
    let pool = FTPPoolHarness(endpoint, settings: settings)
    try await withCleanup {
        try await body(pool)
    } cleanup: {
        await pool.disconnect()
    }
}

/// The three rules of an FTP pool that roadmap task M5-T13 names, on any server: three transfer sessions log in
/// beside the browse session without a new question, each idle session sends a `NOOP` at the keep-alive interval, and
/// after `disconnected` the engine has no password. Returns how many `NOOP`s the server has answered on each session.
func expectTheRulesOfTheFTPPool(_ endpoint: FTPPoolEndpoint) async throws -> [Int] {
    let answered = Recorder<[Int]>()
    try await withFTPPool(endpoint) { pool in
        try await pool.connect()
        let transfers = try await pool.openTransfers(3)
        // All four work while all are open.
        try await pool.stat()
        for transfer in transfers { _ = try await transfer.fileSystem.stat(.root, followSymlinks: false) }
        let link = try #require(pool.links.values.first)
        #expect(await link.answeredKeepAlives.count == 4)
        #expect(pool.passwordQuestions == 1)

        for transfer in transfers { await transfer.close() }
        let interval = FTPPoolHarness.keepAlive
        let waiting = Array(repeating: interval, count: 4)
        try await waitUntil { pool.ftpClock.sleeps == waiting }
        pool.ftpClock.advance(by: interval - .milliseconds(1))
        // All four still sleep, so none can have begun to send.
        #expect(pool.ftpClock.sleeps == waiting)
        #expect(await link.answeredKeepAlives == [0, 0, 0, 0])
        pool.ftpClock.advance(by: .milliseconds(1))
        try await waitUntil { await link.answeredKeepAlives == [1, 1, 1, 1] }
        answered.append(await link.answeredKeepAlives)

        #expect(await link.holdsPassword)
        await pool.disconnect()
        #expect(pool.states == [.connecting, .connected, .disconnected(.requested)])
        #expect(await !link.holdsPassword)
        #expect(pool.passwordQuestions == 1)
        #expect(pool.links.values.count == 1)
    }
    return try #require(answered.values.first)
}
