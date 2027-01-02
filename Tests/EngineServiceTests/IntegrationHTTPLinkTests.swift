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

/// The links of `HTTPLinks` in the real pools, against the S3 and WebDAV servers of the compose stack.
@Suite(.serialized, .timeLimit(.minutes(2)))
struct Integration_Engine_HTTPLink {
    /// One question for the secret key, the bucket in the root, and transfer sessions without a question.
    @Test(.requires(.s3Main)) func s3() async throws {
        let spec = try Self.s3Spec()
        try await withHTTPPool(spec) { pool in
            try await pool.connect(answers: [try #require(TestEndpoints.s3SecretKey)])
            let names = try await pool.browse().entries(.root).map(\.name.display)
            #expect(names.contains("cfmtest"))
            for transfer in try await pool.openTransfers(2) {
                _ = try await transfer.fileSystem.stat(.named("cfmtest"), followSymlinks: false)
            }
            #expect(pool.credentialQuestions == [.s3SecretKey])
        }
    }

    /// A wrong key is asked for again, and the right one then opens the connection.
    @Test(.requires(.s3Main)) func aWrongSecretKeyIsAskedForAgain() async throws {
        try await withHTTPPool(try Self.s3Spec()) { pool in
            try await pool.connect(answers: ["wrong", try #require(TestEndpoints.s3SecretKey)])
            #expect(pool.credentialQuestions == [.s3SecretKey, .s3SecretKey])
        }
    }

    @Test(.requires(.davApache)) func webDAV() async throws {
        try await withHTTPPool(try Self.webDAVSpec(.davApache, scheme: "http")) { pool in
            try await pool.connect(answers: [try #require(TestEndpoints.password)])
            _ = try await pool.browse().entries(.root)
            _ = try await pool.openTransfers(2)
            #expect(pool.credentialQuestions == [.password])
        }
    }

    /// The certificate is asked about once, before the password, and the transfer sessions do not ask again.
    @Test(.requires(.davApacheTLS)) func webDAVOverTLS() async throws {
        try await withHTTPPool(try Self.webDAVSpec(.davApacheTLS, scheme: "https")) { pool in
            try await pool.connect(acceptingCertificate: true, answers: [try #require(TestEndpoints.password)])
            for transfer in try await pool.openTransfers(2) { _ = try await transfer.fileSystem.entries(.root) }
            #expect(pool.certificateQuestions == 1)
        }
    }

    static func s3Spec() throws -> ConnectionSpec {
        let address = try #require(TestEndpoints.current.value(for: TestServer.s3Main.key))
        let port = try #require(address.split(separator: ":").last)
        var spec = ConnectionSpec(name: "S3", protocol: .s3, host: "127.0.0.1")
        let user = try #require(TestEndpoints.s3AccessKey)
        spec.user = user
        var s3 = S3Options()
        (s3.provider, s3.endpoint, s3.pathStyle) = (.generic, "http://127.0.0.1:\(port)", true)
        spec.options = .s3(s3)
        return spec
    }

    static func webDAVSpec(_ server: TestServer, scheme: String) throws -> ConnectionSpec {
        let address = try #require(TestEndpoints.current.value(for: server.key))
        var spec = ConnectionSpec(name: "DAV", protocol: .webdav, host: "127.0.0.1")
        let user = try #require(TestEndpoints.user)
        spec.user = user
        var webDAV = WebDAVOptions()
        webDAV.url = "\(scheme)://\(address)/"
        spec.options = .webdav(webDAV)
        return spec
    }
}

/// The real pools with the links of `HTTPLinks`, whose system trusts no certificate.
final class HTTPPoolHarness: Sendable {
    private final class SessionKey: Sendable {}

    let spec: ConnectionSpec
    let clock = ManualClock()
    let app = AppDouble()
    let local = InMemoryFileSystem(id: .local)
    let broker: PromptBroker
    let pools: ConnectionPools
    private let key = SessionKey()

    init(_ spec: ConnectionSpec, links: HTTPLinks? = nil) {
        self.spec = spec
        broker = PromptBroker(transport: app)
        let links =
            links
            ?? HTTPLinks(evaluate: { chain, _ in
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
            makeLink: { spec, pin in try links.makeLink(spec, BackendContext(certificatePin: pin)) })
        pools.begin(session: ObjectIdentifier(key), transport: app, settings: EngineSettings())
    }

    var id: FileSystemID { .connection(spec.id) }

    var questions: [EngineRequest] {
        app.log.values.compactMap { if case .request(_, let request) = $0 { request } else { nil } }
    }

    var credentialQuestions: [CredentialKind] {
        questions.compactMap { if case .needCredential(let request) = $0 { request.kind } else { nil } }
    }

    var certificateQuestions: Int {
        questions.count { if case .confirmCertificate = $0 { true } else { false } }
    }

    /// Answers the questions in order until the connection is open.
    func connect(acceptingCertificate: Bool = false, answers: [String]) async throws {
        let work = pools.connect(spec, certificatePin: nil, prompts: broker)
        let connecting = Task { try await work() }
        if acceptingCertificate {
            let (id, request) = await nextQuestion()
            guard case .confirmCertificate = request else { throw VFSError.cancelled }
            try app.answer(id, CertificateDecision.accept)
        }
        for answer in answers {
            let (id, request) = await nextQuestion()
            guard case .needCredential = request else { throw VFSError.cancelled }
            try app.answer(id, CredentialReply.secret(Secret(bytes: answer.utf8)))
        }
        try await withDeadline(.seconds(60)) { try await connecting.value }
    }

    private func nextQuestion() async -> AppDouble.Question {
        await Task { [app] in await app.nextQuestion() }.value
    }

    func browse() async throws -> any FileSystem { try await pools.fileSystem(spec.id) }
    func disconnect() async { await pools.disconnect(spec.id)() }

    /// A real one on the pools, with its journal in `journal`. Ends with `body`.
    func withQueue(journal: URL, _ body: (TransferQueue) async throws -> Void) async throws {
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
        }
    }

    func openTransfers(_ count: Int) async throws -> [TransferSession] {
        var sessions: [TransferSession] = []
        for _ in 0..<count { sessions.append(try await pools.openTransferSession(id)) }
        return sessions
    }
}

func withHTTPPool(
    _ spec: ConnectionSpec, links: HTTPLinks? = nil, _ body: (HTTPPoolHarness) async throws -> Void
) async throws {
    let pool = HTTPPoolHarness(spec, links: links)
    try await withCleanup {
        try await body(pool)
    } cleanup: {
        await pool.disconnect()
    }
}
