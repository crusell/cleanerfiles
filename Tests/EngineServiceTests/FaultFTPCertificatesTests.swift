import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import FTPBackend

/// F13 of `testing.md` section 8.2: what `Integration_FTP_Certificates` does not have. These are certificates of the test
/// authority over TLS 1.2 and 1.3, and the three bad ones through the pool.
@Suite(
    .tags(.fault, .ftp), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.ftpMain), .requires(.ftpTLS13),
    .requires(.ftpSelfSigned), .requires(.ftpWrongHost), .requires(.ftpExpired), .faultReset,
    .serverEvidence("vsftpd-tls12", "vsftpd-tls13", "vsftpd-selfsigned", "vsftpd-wronghost", "vsftpd-expired"))
struct Fault_FTP_Certificates {
    typealias Server = Integration_FTP_Certificates.Server

    /// `problem` is that for a system which does not know the test authority.
    static let trusted = [
        Server(server: .ftpMain, service: "vsftpd-tls12", certificate: "localhost", problem: .untrustedIssuer),
        Server(server: .ftpTLS13, service: "vsftpd-tls13", certificate: "localhost", problem: .untrustedIssuer),
    ]

    /// Without the pool.
    private let direct = Integration_FTP_Certificates()

    // MARK: A certificate of the test authority

    @Test(arguments: trusted) func aTrustedCertificateAsksNothing(_ server: Server) async throws {
        let attempt = try direct.start(server)
        try await direct.answerPassword(attempt, question: 0, try #require(TestEndpoints.password))
        try await direct.listAndTransfer(direct.session(attempt))
        #expect(attempt.requestCount == 1)
    }

    /// The counter-check: the certificate of these servers is judged.
    @Test(arguments: trusted) func withoutTheAuthorityTheUserIsAsked(_ server: Server) async throws {
        let attempt = try direct.start(server, trustsAuthority: false)
        let (id, request) = try await direct.certificateQuestion(attempt)
        #expect(request.problem == server.problem)
        #expect(request.chain.first?.sha256 == (try direct.leafHash(server)))
        try attempt.app.answer(id, CertificateDecision.cancel)
        await direct.expectRejected(attempt)
        #expect(attempt.requestCount == 1)
    }

    @Test(arguments: trusted) func aTrustedCertificateAsksNothingInThePool(_ server: Server) async throws {
        try await withHarness(server) { harness in
            harness.answerPasswords(with: try #require(TestEndpoints.password))
            try await harness.connect().value
            try await listAndTransfer(harness)
            #expect(harness.states == [.connecting, .connected])
            #expect(harness.questions == 1)
            #expect(harness.passwordQuestions == 1)
        }
    }

    // MARK: A bad certificate through the pool

    /// The log of the server names the user and no other one does, so it shows who has logged in.
    @Test(arguments: Integration_FTP_Certificates.servers)
    func aRefusalEndsTheConnectionUntilTheNextConnect(_ server: Server) async throws {
        let user = direct.uniqueUser()
        let earlier = try await direct.securedPIDs(server)
        try await withHarness(server, user: user) { harness in
            harness.answerPasswords(with: "wrong-\(UUID().uuidString)")
            let first = harness.connect()
            let (question, request) = try await harness.nextCertificateQuestion()
            #expect(request.problem == server.problem)
            #expect(request.connection == harness.spec.id)
            #expect(request.chain.first?.sha256 == (try direct.leafHash(server)))
            try harness.app.answer(question, CertificateDecision.cancel)
            let refusal = try #require(await failure(of: first))
            guard case .certificateRejected = refusal else {
                Issue.record("not certificateRejected: \(refusal)")
                return
            }
            let end = [ConnectionState.connecting, .disconnected(.failed(refusal))]
            #expect(harness.states == end)
            #expect(harness.questions == 1)
            // This takes longer than the first delay of a reconnection, which is 100 ms here.
            _ = try await direct.lines(server)
            #expect(harness.states == end)
            #expect(harness.links == 1)

            let second = harness.connect()
            let (again, sameRequest) = try await harness.nextCertificateQuestion()
            #expect(sameRequest.problem == server.problem)
            #expect(harness.links == 2)
            #expect(harness.states == end + [.connecting])
            #expect(harness.passwordQuestions == 0)
            try harness.app.answer(again, CertificateDecision.accept)
            let refusedLogin = try #require(await failure(of: second))
            guard case .authenticationFailed = refusedLogin else {
                Issue.record("not authenticationFailed: \(refusedLogin)")
                return
            }

            // The login of the second connection shows that the log has caught up with the first one.
            let logs = Recorder<[String]>()
            try await waitUntil {
                let log = try await direct.lines(server)
                let pids = Set(
                    log.filter { $0.contains("\"USER \(user)\"") }.compactMap(Integration_FTP_Certificates.pid))
                guard
                    log.contains(where: {
                        $0.contains("\"PASS ") && Integration_FTP_Certificates.pid($0).map(pids.contains) == true
                    })
                else { return false }
                logs.append(log)
                return true
            }
            let log = try #require(logs.values.first)
            let loggedIn = log.filter { $0.contains("\"USER \(user)\"") }.compactMap(Integration_FTP_Certificates.pid)
            // The user is asked for the password again after a wrong one, three times in all.
            #expect(loggedIn.count == 3)
            #expect(harness.passwordQuestions == 3)
            let refused = try await direct.securedPIDs(server).subtracting(earlier).subtracting(loggedIn)
            #expect(!refused.isEmpty)
            for pid in refused { direct.expectNoLogin(log, of: pid) }
        }
    }

    @Test(arguments: Integration_FTP_Certificates.servers)
    func anAcceptedCertificateIsNotAskedAgain(_ server: Server) async throws {
        try await withHarness(server) { harness in
            harness.answerPasswords(with: try #require(TestEndpoints.password))
            let first = harness.connect()
            let (question, request) = try await harness.nextCertificateQuestion()
            #expect(request.problem == server.problem)
            try harness.app.answer(question, CertificateDecision.accept)
            try await first.value
            #expect(harness.questions == 2)

            // A further session, with data connections of its own.
            try await listAndTransfer(harness)
            #expect(harness.sessions.count == 2)
            #expect(harness.questions == 2)

            try await harness.loseConnection(at: server.service)
            try await #require(Toxiproxy.current).setEnabled(true, proxy: server.service)
            try await waitUntil { harness.states.last == .connected }
            #expect(harness.states.prefix(3) == [.connecting, .connected, .reconnecting(attempt: 1)])
            #expect(harness.sessions.count == 3)
            try await listAndTransfer(harness)
            #expect(harness.links == 1)
            #expect(harness.questions == 2)

            await harness.pools.disconnect(harness.spec.id)()
            try await harness.connect(pin: direct.leafHash(server)).value
            try await listAndTransfer(harness)
            #expect(harness.links == 2)
            #expect(harness.passwordQuestions == 2)
            #expect(harness.questions == 3)
        }
    }

    // MARK: Helpers

    private func withHarness(
        _ server: Server, user: String? = nil, _ body: (FTPFaultHarness) async throws -> Void
    ) async throws {
        let harness = try FTPFaultHarness(
            spec: .ftp(server.server, .ftpsExplicit, user: user),
            setup: FTPFaultHarness.Setup())
        try await withCleanup {
            try await body(harness)
        } cleanup: {
            await harness.close()
        }
    }

    private func failure(of connecting: Task<Void, any Error>) async -> VFSError? {
        await #expect(throws: VFSError.self) {
            try await withDeadline(.seconds(60)) { try await connecting.value }
        }
    }

    /// In a transfer session of the pool.
    private func listAndTransfer(_ harness: FTPFaultHarness) async throws {
        let scratch = try scratch(of: #require(harness.sessions.first))
        let file = try scratch.appending("certificates-\(UUID().uuidString)")
        let content = SeededContent(seed: 22).bytes(at: 0, count: 100_000)
        let session = try await harness.pools.openTransferSession(.connection(harness.spec.id))
        let files = session.fileSystem
        try await withCleanup {
            try await files.writeFile(file, content)
            #expect(try await files.entries(scratch).contains { $0.name == file.components.last })
            #expect(try await files.readAll(file) == content)
        } cleanup: {
            try? await files.remove(file)
            await session.close()
        }
    }
}
