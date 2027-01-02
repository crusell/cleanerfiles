import CryptoKit
import Diagnostics
import EngineProtocol
import Foundation
import HTTPTransport
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import VFS

@testable import EngineService

/// The link of S3 and WebDAV with a login of its own in place of the backend, and the questions of an app double.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_HTTPLink {
    /// Takes the secret key `accepted`, and counts.
    final class Backend: Sendable {
        let accepted: String
        /// What every login gives, so that a test can see what a job wrote.
        let files: InMemoryFileSystem
        let logins = Atomic(0)
        let closes = Atomic(0)
        let tokens = Recorder<String>()

        init(accepted: String = "right", connection: ConnectionID = ConnectionID()) {
            self.accepted = accepted
            files = InMemoryFileSystem(id: .connection(connection))
        }

        var open: HTTPLink.Open {
            { [self] spec, _, needCredential in
                let request = { (kind: CredentialKind) in
                    CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: spec.user ?? "")
                }
                let secret = try await needCredential(request(.s3SecretKey))
                if spec.options.s3?.useSessionToken == true {
                    tokens.append(Self.text(try await needCredential(request(.s3SessionToken))))
                }
                logins.add(1, ordering: .relaxed)
                guard Self.text(secret) == accepted else { throw VFSError.authenticationFailed(reason: "refused") }
                return HTTPConnection(
                    fileSystem: files,
                    close: { [self] in closes.add(1, ordering: .relaxed) })
            }
        }

        static func text(_ secret: Secret) -> String { secret.withUnsafeBytes { String(decoding: $0, as: UTF8.self) } }
    }

    let app = AppDouble()

    private func spec(sessionToken: Bool = false) -> ConnectionSpec {
        var spec = ConnectionSpec(name: "Garage", protocol: .s3, host: "127.0.0.1")
        spec.user = "GKEXAMPLEKEYID"
        var s3 = S3Options()
        (s3.provider, s3.endpoint, s3.useSessionToken) = (.generic, "https://127.0.0.1:9001", sessionToken)
        spec.options = .s3(s3)
        return spec
    }

    private func link(_ spec: ConnectionSpec, _ backend: Backend) throws -> HTTPLink {
        try #require(try HTTPLinks(open: backend.open).makeLink(spec, BackendContext()) as? HTTPLink)
    }

    private func prompts(_ spec: ConnectionSpec, reconnection: Bool = false) -> ConnectionPrompts {
        ConnectionPrompts(
            connection: spec.id, broker: PromptBroker(transport: app), isReconnection: reconnection,
            sendNotice: { _ in })
    }

    private var questions: Int {
        app.log.values.count { if case .request = $0 { true } else { false } }
    }

    /// Answers the questions in order, and records their kinds.
    private func answer(_ answers: [String]) -> Task<[CredentialKind], any Error> {
        Task { [app] in
            var kinds: [CredentialKind] = []
            for text in answers {
                let (id, request) = await Task { await app.nextQuestion() }.value
                guard case .needCredential(let asked) = request else { throw VFSError.cancelled }
                kinds.append(asked.kind)
                try app.answer(id, CredentialReply.secret(Secret(bytes: text.utf8)))
            }
            return kinds
        }
    }

    @Test func bothProtocolsAreRegistered() throws {
        let registry = BackendRegistry()
        var webDAV = ConnectionSpec(protocol: .webdav, host: "h")
        webDAV.options = .webdav(WebDAVOptions())
        #expect(try registry.makeLink(for: spec(), BackendContext()) is HTTPLink)
        #expect(try registry.makeLink(for: webDAV, BackendContext()) is HTTPLink)
        var wrong = spec()
        wrong.options = .ftp(FTPOptions())
        #expect(throws: VFSError.nameInvalid("options")) { try registry.makeLink(for: wrong, BackendContext()) }
    }

    @Test("One question, one login, and every session has the one file system")
    func oneLogin() async throws {
        let (spec, backend) = (spec(), Backend())
        let link = try link(spec, backend)
        let answers = answer(["right"])
        try await link.connect(prompts: prompts(spec))
        #expect(try await answers.value == [.s3SecretKey])
        for _ in 0..<3 { _ = try await link.openSession() }
        #expect(backend.logins.load(ordering: .relaxed) == 1, "Sessions log in no more")
        #expect(link.heldSecrets == [.s3SecretKey])
        await link.close()
        #expect(link.heldSecrets.isEmpty && backend.closes.load(ordering: .relaxed) == 1)
        await #expect(throws: VFSError.connectionLost) { _ = try await link.openSession() }
    }

    @Test("A refused secret is asked for again, at most three times")
    func askedAgain() async throws {
        let (spec, backend) = (spec(), Backend())
        let link = try link(spec, backend)
        let answers = answer(["wrong", "right"])
        try await link.connect(prompts: prompts(spec))
        #expect(try await answers.value == [.s3SecretKey, .s3SecretKey])

        let refused = try self.link(spec, Backend(accepted: "never"))
        let three = answer(["a", "b", "c"])
        await #expect(throws: VFSError.authenticationFailed(reason: "refused")) {
            try await refused.connect(prompts: prompts(spec))
        }
        #expect(try await three.value.count == 3)
        await link.close()
        await refused.close()
    }

    @Test("A reconnection logs in again with what is held, and asks nobody, not even when it is refused")
    func reconnection() async throws {
        let (spec, backend) = (spec(sessionToken: true), Backend())
        let link = try link(spec, backend)
        let answers = answer(["right", "token-1"])
        try await link.connect(prompts: prompts(spec))
        #expect(try await answers.value == [.s3SecretKey, .s3SessionToken])
        try await link.connect(prompts: prompts(spec, reconnection: true))
        #expect(backend.logins.load(ordering: .relaxed) == 2 && backend.closes.load(ordering: .relaxed) == 1)
        #expect(backend.tokens.values == ["token-1", "token-1"], "The token is held for the life of the connection")
        #expect(link.heldSecrets == [.s3SecretKey, .s3SessionToken])
        await link.close()

        let refused = try self.link(spec, Backend(accepted: "never"))
        let first = answer(["a", "t", "b", "t", "c", "t"])
        await #expect(throws: VFSError.self) { try await refused.connect(prompts: prompts(spec)) }
        _ = try await first.value
        let asked = questions
        // With the last answer, which is held.
        await #expect(throws: VFSError.authenticationFailed(reason: "refused")) {
            try await refused.connect(prompts: prompts(spec, reconnection: true))
        }
        #expect(questions == asked)
        await refused.close()
    }

    /// security.md section 5.3: the token lives in the memory of the engine only.
    @Test("A job on a connection with a session token writes the token nowhere")
    func theTokenIsWrittenNowhere() async throws {
        let spec = spec(sessionToken: true)
        let backend = Backend(connection: spec.id)
        let token = "FwoGZXIvYXdzEXAMPLE-session-token"
        let journal = FileManager.default.temporaryDirectory.appending(path: "http-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: journal) }
        try await withHTTPPool(spec, links: HTTPLinks(open: backend.open)) { pool in
            try await pool.local.writeFile(.named("up"), Data("content".utf8))
            try await pool.connect(answers: ["right", token])
            try await pool.withQueue(journal: journal) { queue in
                let job = try await queue.submit(
                    JobSpec(
                        operation: .copy(
                            sources: [SourceRef(location: Location(fileSystem: .local, path: .named("up")))],
                            destinationDirectory: Location(fileSystem: pool.id, path: .root))))
                try await waitUntil { try await queue.jobs().first { $0.id == job }?.state == .completed }
            }
            #expect(try await backend.files.readAll(.named("up")) == Data("content".utf8))
            #expect(pool.credentialQuestions == [.s3SecretKey, .s3SessionToken])
            let sent = try pool.app.log.values.map { try JSONEncoder().encode($0) }
            #expect(!sent.isEmpty && !sent.contains { $0.contains(Data(token.utf8)) }, "Nothing that goes to the app")
        }
        let written = try FileManager.default.subpathsOfDirectory(atPath: journal.path).compactMap {
            FileManager.default.contents(atPath: journal.appending(path: $0).path)
        }
        #expect(!written.isEmpty && !written.contains { $0.contains(Data(token.utf8)) }, "The journal")
        #expect(!(try JSONEncoder().encode(spec)).contains(Data(token.utf8)), "The connection file")
    }

    // MARK: Certificates

    /// Shows the server's certificate for each of `hosts` in turn, on port 443, and asks for nothing else.
    private func checking(_ hosts: [String], leaf: Data) -> HTTPLink.Open {
        { spec, checkServer, _ in
            guard let checkServer else { throw VFSError.cancelled }
            for host in hosts {
                try await checkServer(HTTPServerIdentity(host: host, port: 443, certificates: [leaf]))
            }
            return HTTPConnection(fileSystem: InMemoryFileSystem(id: .connection(spec.id))) {}
        }
    }

    /// Trusts a certificate only for `trusted`, and records the hosts that it was asked about.
    private func evaluating(trusted: String? = nil, _ asked: Recorder<String>) -> CertificateTrust.Evaluate {
        { chain, host in
            asked.append(host)
            return CertificateEvaluation(
                failures: host == trusted ? [] : [.untrustedIssuer],
                chain: chain.map {
                    CertificateSummary(
                        subject: "s", issuer: "i", notBefore: .distantPast, notAfter: .distantFuture,
                        sha256: Data(SHA256.hash(data: $0)))
                })
        }
    }

    private var certificateHosts: [String] {
        app.log.values.compactMap {
            if case .request(_, .confirmCertificate(let request)) = $0 { request.host } else { nil }
        }
    }

    /// S3 sends requests to `<bucket>.<host>`, and after a region correction to another regional endpoint.
    @Test("The certificate of a request is checked for the host that the request goes to")
    func theHostOfTheRequest() async throws {
        var spec = spec()
        var s3 = S3Options()
        s3.region = "us-east-1"
        spec.options = .s3(s3)
        let leaf = try await TestCertificates.made().selfSigned
        let asked = Recorder<String>()
        let link = try #require(
            try HTTPLinks(
                evaluate: evaluating(trusted: "s3.eu-north-1.amazonaws.com", asked),
                open: checking(["s3.eu-north-1.amazonaws.com"], leaf: leaf)
            ).makeLink(spec, BackendContext()) as? HTTPLink)
        try await link.connect(prompts: prompts(spec))
        #expect(asked.values == ["s3.eu-north-1.amazonaws.com"])
        await link.close()
    }

    @Test("The pin holds for the endpoint's own host, and a certificate accepted for one host counts for no other")
    func acceptedByHost() async throws {
        let spec = spec()  // https://127.0.0.1:9001
        let leaf = try await TestCertificates.made().selfSigned
        let pin = Data(SHA256.hash(data: leaf))
        let hosts = ["127.0.0.1", "bucket.127.0.0.1"]
        let link = try #require(
            try HTTPLinks(evaluate: evaluating(Recorder()), open: checking(hosts, leaf: leaf))
                .makeLink(spec, BackendContext(certificatePin: pin)) as? HTTPLink)
        // The pin is for port 9001 of the endpoint, and these requests go to 443: every one asks.
        let answers = Task { [app] in
            for _ in 0..<2 {
                let (id, _) = await Task { await app.nextQuestion() }.value
                try app.answer(id, CertificateDecision.accept)
            }
        }
        try await link.connect(prompts: prompts(spec))
        try await withDeadline(.seconds(10)) { try await answers.value }
        #expect(certificateHosts == hosts)
        // What was accepted counts in a reconnection, which asks nobody.
        try await link.connect(prompts: prompts(spec, reconnection: true))
        #expect(certificateHosts == hosts)
        await link.close()

        var own = spec
        var s3 = S3Options()
        (s3.provider, s3.endpoint) = (.generic, "https://127.0.0.1")
        own.options = .s3(s3)
        let pinned = try #require(
            try HTTPLinks(evaluate: evaluating(Recorder()), open: checking(hosts, leaf: leaf))
                .makeLink(own, BackendContext(certificatePin: pin)) as? HTTPLink)
        let answer = Task { [app] in
            let (id, request) = await Task { await app.nextQuestion() }.value
            try app.answer(id, CertificateDecision.accept)
            return request
        }
        try await pinned.connect(prompts: prompts(own))
        let request: EngineRequest = try await withDeadline(.seconds(10)) { try await answer.value }
        #expect(certificateHosts.last == "bucket.127.0.0.1", "The pin holds for 127.0.0.1:443 only")
        #expect(certificateHosts.count == 3, "\(request)")
        await pinned.close()
    }

    // MARK: After the login

    /// Keeps what the backend is given, for a test to use after `connect`.
    final class Later: Sendable {
        let refusal = LoginRefusal()
        let asks: CredentialKind?
        let needCredential = Mutex<HTTPLink.NeedCredential?>(nil)
        let checkServer = Mutex<HTTPTransport.ServerTrustHook?>(nil)

        init(asks: CredentialKind? = nil) { self.asks = asks }

        var open: HTTPLink.Open {
            { [self] spec, checkServer, needCredential in
                self.needCredential.withLock { $0 = needCredential }
                self.checkServer.withLock { $0 = checkServer }
                if let asks { _ = try await needCredential(request(asks, spec)) }
                return HTTPConnection(fileSystem: InMemoryFileSystem(id: .connection(spec.id)), refusal: refusal) {}
            }
        }

        func ask(_ kind: CredentialKind, _ spec: ConnectionSpec) async throws -> String {
            let needCredential = try #require(self.needCredential.withLock { $0 })
            return Backend.text(try await needCredential(request(kind, spec)))
        }

        private func request(_ kind: CredentialKind, _ spec: ConnectionSpec) -> CredentialRequest {
            CredentialRequest(kind: kind, fileSystem: .connection(spec.id), prompt: spec.user ?? "")
        }
    }

    private var webDAV: ConnectionSpec {
        var spec = ConnectionSpec(name: "DAV", protocol: .webdav, host: "127.0.0.1")
        spec.user = "test"
        var options = WebDAVOptions()
        options.url = "https://127.0.0.1/dav"
        spec.options = .webdav(options)
        return spec
    }

    /// A server that lets everybody read and wants a login only for changes (protocols.md section 8.2).
    @Test("The first password question after the login is asked, once, and the password is not held")
    func laterPassword() async throws {
        let (spec, later) = (webDAV, Later())
        let link = try #require(
            try HTTPLinks(evaluate: evaluating(Recorder()), open: later.open).makeLink(spec, BackendContext())
                as? HTTPLink)
        try await link.connect(prompts: prompts(spec))
        #expect(questions == 0)
        let answers = answer(["secret"])
        #expect(try await later.ask(.password, spec) == "secret")
        #expect(try await withDeadline(.seconds(10)) { try await answers.value } == [.password])
        #expect(link.heldSecrets.isEmpty, "The file system keeps it, and drops it when the server refuses it")
        await #expect(throws: VFSError.authenticationFailed(reason: "no secret")) {
            _ = try await later.ask(.password, spec)
        }
        // A certificate still asks nobody.
        let checkServer = try #require(later.checkServer.withLock { $0 })
        let leaf = try await TestCertificates.made().selfSigned
        await #expect(throws: VFSError.self) {
            try await checkServer(HTTPServerIdentity(host: "127.0.0.1", port: 443, certificates: [leaf]))
        }
        #expect(questions == 1)

        // Nor does anything after a reconnection.
        try await link.connect(prompts: prompts(spec, reconnection: true))
        await #expect(throws: VFSError.authenticationFailed(reason: "no secret")) {
            _ = try await later.ask(.password, spec)
        }
        #expect(questions == 1)
        // A connect may ask again.
        try await link.connect(prompts: prompts(spec))
        let again = answer(["secret"])
        _ = try await later.ask(.password, spec)
        #expect(try await withDeadline(.seconds(10)) { try await again.value } == [.password])
        await link.close()
    }

    /// For example an expired session token (protocols.md section 7.2).
    @Test("When the server refuses the login later, the link is lost with its secrets")
    func refusedLater() async throws {
        let (spec, later) = (spec(sessionToken: false), Later(asks: .s3SecretKey))
        let link = try #require(
            try HTTPLinks(open: later.open).makeLink(spec, BackendContext()) as? HTTPLink)
        let answers = answer(["right"])
        try await link.connect(prompts: prompts(spec))
        _ = try await withDeadline(.seconds(10)) { try await answers.value }
        #expect(link.heldSecrets == [.s3SecretKey])

        let waiting = Task { await link.waitForLoss() }
        try await Task.sleep(for: .milliseconds(50))
        waiting.cancel()
        #expect(await waiting.value == .cancelled, "Nothing is lost before")

        later.refusal.refuse(.authenticationFailed(reason: "ExpiredToken"))
        let lost = try await withDeadline(.seconds(10)) { await link.waitForLoss() }
        #expect(lost == .authenticationFailed(reason: "ExpiredToken"))
        #expect(link.heldSecrets.isEmpty, "The next connect asks again")
        await link.close()
    }

    @Test("Close ends a login that waits for an answer")
    func closeDuringLogin() async throws {
        let (spec, backend) = (spec(), Backend())
        let link = try link(spec, backend)
        let connecting = Task { try await link.connect(prompts: prompts(spec)) }
        _ = await Task { [app] in await app.nextQuestion() }.value
        await link.close()
        await #expect(throws: (any Error).self) { try await connecting.value }
        #expect(backend.logins.load(ordering: .relaxed) == 0 && link.heldSecrets.isEmpty)
    }
}
