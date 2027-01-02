import CryptoKit
import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import FTPBackend

/// FTPS against servers whose certificate cannot be trusted (security.md section 7.2), with the engine's check and
/// questions. The certificates come from the test authority, which only `SystemTrust` of these tests knows.
@Suite(
    .serialized, .tags(.ftp), .requires(.ftpSelfSigned), .requires(.ftpWrongHost), .requires(.ftpExpired),
    .timeLimit(.minutes(3)), .serverEvidence("vsftpd-selfsigned", "vsftpd-wronghost", "vsftpd-expired"))
struct Integration_FTP_Certificates {
    struct Server: Sendable, CustomTestStringConvertible {
        let server: TestServer
        let service: String
        /// The name of its certificate in the test PKI.
        let certificate: String
        let problem: CertificateProblem

        var testDescription: String { service }
    }

    static let servers = [
        Server(
            server: .ftpSelfSigned, service: "vsftpd-selfsigned", certificate: "selfsigned", problem: .untrustedIssuer),
        Server(
            server: .ftpWrongHost, service: "vsftpd-wronghost", certificate: "wronghost", problem: .hostNameMismatch),
        Server(server: .ftpExpired, service: "vsftpd-expired", certificate: "expired", problem: .notValidNow),
    ]

    @Test(arguments: servers)
    func theQuestionNamesTheProblemAndCancelRefuses(_ server: Server) async throws {
        let attempt = try start(server)
        let (id, request) = try await certificateQuestion(attempt)
        #expect(request.problem == server.problem)
        #expect(request.connection == attempt.spec.id)
        #expect(request.host == attempt.spec.host)
        #expect(request.port == attempt.spec.port)
        #expect(request.chain.first?.sha256 == (try leafHash(server)))
        try attempt.app.answer(id, CertificateDecision.cancel)
        await expectRejected(attempt)
        #expect(attempt.requestCount == 1)
    }

    @Test(arguments: servers)
    func anAcceptedCertificateLogsInAndItsPinAsksNothing(_ server: Server) async throws {
        let password = try #require(TestEndpoints.password)
        let leaf = try leafHash(server)

        let first = try start(server)
        let (certificate, _) = try await certificateQuestion(first)
        try first.app.answer(certificate, CertificateDecision.accept)
        try await answerPassword(first, question: 1, password)
        try await listAndTransfer(session(first))
        // Nothing was asked for the data connections.
        #expect(first.requestCount == 2)

        let pinned = try start(server, pin: leaf)
        try await answerPassword(pinned, question: 0, password)
        try await listAndTransfer(session(pinned))
        #expect(pinned.requestCount == 1)

        let changed = try start(server, pin: Data(repeating: 7, count: leaf.count))
        let (id, request) = try await certificateQuestion(changed)
        #expect(request.problem == .pinChanged)
        #expect(request.chain.first?.sha256 == leaf)
        try changed.app.answer(id, CertificateDecision.cancel)
        await expectRejected(changed)
        #expect(changed.requestCount == 1)
    }

    @Test(arguments: servers)
    func noUserOrPasswordBeforeTheDecision(_ server: Server) async throws {
        let user = uniqueUser()
        let (first, question, pid) = try await attemptWithItsPID(server, user: user)

        // While the question is open.
        expectNoLogin(try await lines(server), of: pid)
        try first.app.answer(question, CertificateDecision.cancel)
        await expectRejected(first)

        // A later line shows that the log has caught up with the first connection.
        let (second, secondQuestion, _) = try await attemptWithItsPID(server, user: user)
        try second.app.answer(secondQuestion, CertificateDecision.cancel)
        await expectRejected(second)
        let log = try await lines(server)
        expectNoLogin(log, of: pid)
        #expect(!log.contains { $0.contains(user) })
    }

    /// The counter-check of `noUserOrPasswordBeforeTheDecision`: the log does show a login, under the same pid.
    @Test(arguments: servers)
    func theLogShowsTheLoginAfterAnAccept(_ server: Server) async throws {
        let user = uniqueUser()
        let (attempt, question, pid) = try await attemptWithItsPID(server, user: user)
        try attempt.app.answer(question, CertificateDecision.accept)
        try await answerPassword(attempt, question: 1, "wrong-\(UUID().uuidString)")
        let error = await #expect(throws: VFSError.self) { _ = try await session(attempt) }
        guard case .authenticationFailed = error else {
            Issue.record("not authenticationFailed: \(String(describing: error))")
            return
        }
        try await waitUntil {
            let own = ((try? await lines(server)) ?? []).filter { Self.pid($0) == pid }
            return own.contains { $0.contains("\"USER \(user)\"") } && own.contains { $0.contains("\"PASS ") }
        }
    }

    // MARK: One attempt

    /// One connection as the engine makes it, and the app that it asks.
    struct Attempt {
        let spec: ConnectionSpec
        let app: AppDouble
        let connecting: Task<FTPSession, any Error>

        var requestCount: Int { app.log.values.count(where: \.isRequest) }
    }

    /// `trustsAuthority` false is a system that does not know the test authority.
    func start(
        _ server: Server, user: String? = nil, pin: Data? = nil, trustsAuthority: Bool = true
    ) throws -> Attempt {
        let endpoint = try #require(TestEndpoints.current.value(for: server.server.key)).split(separator: ":")
        var spec = ConnectionSpec(protocol: .ftpsExplicit, host: String(endpoint[0]))
        let port = try #require(UInt16(endpoint[1]))
        spec.port = port
        let account = try #require(TestEndpoints.user)
        spec.user = user ?? account
        let authorities = trustsAuthority ? [try certificate("ca")] : []
        let app = AppDouble()
        let prompts = ConnectionPrompts(
            connection: spec.id, broker: PromptBroker(transport: app), isReconnection: false
        ) { _ in }
        let trust = CertificateTrust(
            connection: spec.id, host: spec.host, port: port, pin: pin,
            evaluate: { try await SystemTrust(extraAnchors: authorities).evaluate($0, host: $1) })
        let connecting = Task { [spec] in
            try await FTPSession.connect(
                to: spec, verifyCertificate: trust.ftpVerifier(prompts: prompts),
                needCredential: { try await prompts.needCredential($0.kind, prompt: $0.prompt) })
        }
        return Attempt(spec: spec, app: app, connecting: connecting)
    }

    /// The first question of an attempt is about the certificate, the later ones are by their number.
    private func question(_ attempt: Attempt, _ number: Int) async throws -> AppDouble.Question {
        let app = attempt.app
        try await waitUntil { app.log.values.count(where: \.isRequest) > number }
        // From the stream, which has it only when the answer can be given. In a task of its own, because
        // `nextQuestion` does not survive a cancellation.
        return try await withDeadline(.seconds(10)) { await Task { await app.nextQuestion() }.value }
    }

    func certificateQuestion(_ attempt: Attempt) async throws -> (RequestID, CertificateRequest) {
        let (id, request) = try await question(attempt, 0)
        guard case .confirmCertificate(let certificate) = request else {
            return try #require(nil, "the first question is not about the certificate")
        }
        return (id, certificate)
    }

    func answerPassword(_ attempt: Attempt, question number: Int, _ password: String) async throws {
        let (id, request) = try await question(attempt, number)
        guard case .needCredential(let credential) = request else {
            Issue.record("not a question for a password")
            return
        }
        #expect(credential.kind == .password)
        try attempt.app.answer(id, CredentialReply.secret(Secret(bytes: password.utf8)))
    }

    func session(_ attempt: Attempt) async throws -> FTPSession {
        try await withDeadline(.seconds(60)) { try await attempt.connecting.value }
    }

    func expectRejected(_ attempt: Attempt, sourceLocation: SourceLocation = #_sourceLocation) async {
        let error = await #expect(throws: VFSError.self, sourceLocation: sourceLocation) {
            _ = try await session(attempt)
        }
        guard case .certificateRejected = error else {
            Issue.record("not certificateRejected: \(String(describing: error))", sourceLocation: sourceLocation)
            return
        }
    }

    func listAndTransfer(_ session: FTPSession) async throws {
        let files = FTPFileSystem(id: .connection(UUID()), session: session)
        let home = try #require(session.home)
        let scratch = try VFSPath(
            components: (home.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) })
        )
        .appending("scratch")
        let file = try scratch.appending("certificates-\(UUID().uuidString)")
        let content = SeededContent(seed: 21).bytes(at: 0, count: 100_000)
        try await withCleanup {
            try await files.writeFile(file, content)
            #expect(try await files.entries(scratch).contains { $0.name == file.components.last })
            #expect(try await files.readAll(file) == content)
        } cleanup: {
            try? await files.remove(file)
            await files.disconnect()
        }
    }

    // MARK: Certificates

    /// The first certificate of a PEM file of the test PKI, in DER form.
    func certificate(_ name: String) throws -> Data {
        let directory = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR"))
        let path = directory + (name == "ca" ? "/ca.pem" : "/tls/\(name).pem")
        let text = try String(contentsOfFile: path, encoding: .utf8)
        let body = try #require(text.firstMatch(of: /-----BEGIN CERTIFICATE-----([^-]+)-----END/)).1
        return try #require(Data(base64Encoded: String(body), options: .ignoreUnknownCharacters))
    }

    func leafHash(_ server: Server) throws -> Data {
        Data(SHA256.hash(data: try certificate(server.certificate)))
    }

    // MARK: The log of the server

    func uniqueUser() -> String { "cfm-\(UUID().uuidString.prefix(8).lowercased())" }

    func lines(_ server: Server) async throws -> [String] {
        try await ComposeStack().logs(server.service, lines: 5000).split(whereSeparator: \.isNewline).map(String.init)
    }

    static func pid(_ line: String) -> String? {
        line.firstMatch(of: /\[pid (\d+)\]/).map { String($0.1) }
    }

    /// Of the processes that have logged `AUTH TLS`. The health check of the container connects too, but sends none.
    func securedPIDs(_ server: Server) async throws -> Set<String> {
        Set(try await lines(server).filter { $0.contains("\"AUTH TLS\"") }.compactMap(Self.pid))
    }

    /// An attempt with an open question about its certificate, and the process of the server that has it.
    private func attemptWithItsPID(_ server: Server, user: String) async throws -> (Attempt, RequestID, String) {
        for _ in 1...3 {
            let earlier = try await securedPIDs(server)
            let attempt = try start(server, user: user)
            let (question, _) = try await certificateQuestion(attempt)
            var new: Set<String> = []
            let limit = ContinuousClock.now + .seconds(20)
            while new.isEmpty, ContinuousClock.now < limit {
                new = try await securedPIDs(server).subtracting(earlier)
                if new.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            }
            try #require(!new.isEmpty, "no new AUTH TLS line in the last 5000 lines of \(server.service)")
            if new.count == 1, let pid = new.first { return (attempt, question, pid) }
            // Another client is there.
            try attempt.app.answer(question, CertificateDecision.cancel)
            await expectRejected(attempt)
        }
        return try #require(nil, "other clients keep connecting to \(server.service)")
    }

    func expectNoLogin(_ log: [String], of pid: String, sourceLocation: SourceLocation = #_sourceLocation) {
        let own = log.filter { Self.pid($0) == pid }
        #expect(
            own.contains { $0.contains("\"AUTH TLS\"") }, "the AUTH TLS line of this connection is not in the log",
            sourceLocation: sourceLocation)
        #expect(
            !own.contains { $0.contains("\"USER ") || $0.contains("\"PASS ") }, sourceLocation: sourceLocation)
    }
}
