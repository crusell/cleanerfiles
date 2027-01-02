import Diagnostics
import EngineProtocol
import Foundation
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
                return HTTPLink.Connection(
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
        try #require(try HTTPLinks(openS3: backend.open, openWebDAV: backend.open).makeLink(spec, BackendContext()) as? HTTPLink)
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
        try await withHTTPPool(spec, links: HTTPLinks(openS3: backend.open, openWebDAV: backend.open)) { pool in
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
