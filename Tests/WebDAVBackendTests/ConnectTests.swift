import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import HTTPTransport
@testable import WebDAVBackend

/// Connecting and passwords (protocols.md section 8.2), against scripted answers.
@Suite(.timeLimit(.minutes(1)))
struct Transcript_WebDAV_Connect {
    private static let offer = "WWW-Authenticate: Basic realm=\"dav\""
    private static let login = "Authorization: Basic " + Data("demo:password".utf8).base64EncodedString()
    private static let options = "OPTIONS /dav/"
    private static let root = look(
        "/dav/",
        multistatus(folder("/dav/", "<D:quota-available-bytes>12</D:quota-available-bytes>")))

    private final class Prompts: Sendable {
        let requests = Recorder<CredentialRequest>()

        func answer(_ request: CredentialRequest) -> Secret {
            requests.append(request)
            return secret("password")
        }
    }

    private func connect(
        _ port: UInt16, _ prompts: Prompts = Prompts(),
        _ authentication: WebDAVConfiguration.Authentication = .automatic
    ) async throws -> WebDAVFileSystem {
        var configuration = configuration(port: port)
        configuration.authentication = authentication
        return try await WebDAVFileSystem.connect(configuration, id: .local) { prompts.answer($0) }
    }

    @Test func thePasswordIsAskedForOnce() async throws {
        let prompts = Prompts()
        try await withServer([
            Exchange(Self.options, ["no Authorization"], status(401, Self.offer)),
            Exchange(Self.options, [Self.login], status(200, "DAV: 1")),
            Exchange("PROPFIND /dav/", ["Depth: 0", Self.login], multistatus(folder("/dav/"))),
            Exchange("PROPFIND /dav/f", [Self.login], status(404)),
            Exchange("PUT /dav/f", [Self.login], body: "hello", status(201)),
        ]) { port in
            let files = try await connect(port, prompts)
            #expect(files.capabilities(at: .root).freeSpace == false)
            try await files.writeFile(path("f"), Data("hello".utf8))
            #expect(files.client.answers.holdsPassword)
            files.disconnect()
            #expect(!files.client.answers.holdsPassword)
        }
        #expect(prompts.requests.values == [CredentialRequest(kind: .password, fileSystem: .local, prompt: "demo")])
    }

    /// Four requests can be challenged at the same time, and a later one again.
    @Test func laterChallengesGetThePasswordThatIsHeld() async throws {
        let prompts = Prompts()
        let answers = PasswordAnswers(user: "demo", authentication: .automatic) {
            prompts.answer(CredentialRequest(kind: .password, fileSystem: .local, prompt: ""))
        }
        let challenge = HTTPChallenge(method: .digest, realm: nil, previousFailures: 0)
        try await withThrowingTaskGroup { group in
            for _ in 0..<4 { group.addTask { _ = try await answers.answer(challenge) } }
            try await group.waitForAll()
        }
        guard case .credential = try await answers.answer(challenge) else {
            Issue.record("no password")
            return
        }
        #expect(prompts.requests.values.count == 1)
    }

    /// So that a wrong password is not kept for good: the link decides whether anybody may be asked.
    @Test func aRefusedPasswordIsAskedForAgainAtTheNextChallenge() async throws {
        let prompts = Prompts()
        let answers = PasswordAnswers(user: "demo", authentication: .automatic) {
            prompts.answer(CredentialRequest(kind: .password, fileSystem: .local, prompt: ""))
        }
        let first = HTTPChallenge(method: .basic, realm: nil, previousFailures: 0)
        _ = try await answers.answer(first)
        guard case .none = try await answers.answer(HTTPChallenge(method: .basic, realm: nil, previousFailures: 1))
        else {
            Issue.record("tried again")
            return
        }
        #expect(!answers.holdsPassword)
        _ = try await answers.answer(first)
        #expect(prompts.requests.values.count == 2)
    }

    @Test func aServerWithoutAPasswordIsNotAsked() async throws {
        let prompts = Prompts()
        try await withServer([Exchange(Self.options, status(200, "DAV: 1")), Self.root]) { port in
            let files = try await connect(port, prompts)
            #expect(files.capabilities(at: .root).freeSpace)
            files.disconnect()
        }
        #expect(prompts.requests.values.isEmpty)
    }

    /// It would take a backslash for a slash.
    @Test func sftpgoIsKnownByItsHeader() async throws {
        for (server, isRefused) in [("SFTPGo/2.8.0", true), ("nginx", false)] {
            let answer = multistatus(folder("/dav/")).replacingOccurrences(
                of: "S: Content-Type", with: "S: Server: \(server)\nS: Content-Type")
            let root = Exchange("PROPFIND /dav/", ["Depth: 0"], answer)
            try await withServer([Exchange(Self.options, status(200, "DAV: 1")), root]) { port in
                let files = try await connect(port, Prompts())
                #expect(((try? files.makeName("a\\b")) == nil) == isRefused, "\(server)")
                files.disconnect()
            }
        }
    }

    @Test func aWrongPasswordIsTriedOnce() async throws {
        let prompts = Prompts()
        try await withServer([
            Exchange(Self.options, ["no Authorization"], status(401, Self.offer)),
            Exchange(Self.options, [Self.login], status(401, Self.offer)),
        ]) { port in
            await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
                _ = try await connect(port, prompts)
            }
        }
        #expect(prompts.requests.values.count == 1)
    }

    /// The password goes in the clear only if that is allowed.
    @Test func anotherMethodThanTheChosenOneIsNotAnswered() async throws {
        let prompts = Prompts()
        let refused = Exchange(Self.options, ["no Authorization"], status(401, Self.offer))
        #if canImport(Darwin)
            // `URLSession` tries once more without a password.
            let exchanges = [refused, refused]
        #else
            let exchanges = [refused]
        #endif
        try await withServer(exchanges) { port in
            await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
                _ = try await connect(port, prompts, .digest)
            }
        }
        #expect(prompts.requests.values.isEmpty)
    }

    @Test(arguments: [
        [Exchange(options, status(405))], [Exchange(options, status(501))],
        [Exchange(options, status(200, "Allow: GET,HEAD, PUT, DELETE"))],
        [Exchange(options, status(200)), look("/dav/", status(405))],
        [Exchange(options, status(200)), look("/dav/", status(200))],
    ])
    func aServerWithoutPropfindIsNoWebDAV(exchanges: [Exchange]) async throws {
        try await withServer(exchanges) { port in
            await #expect(throws: VFSError.unsupported(operation: "PROPFIND")) { _ = try await connect(port) }
        }
    }

    @Test func theAddressHasToBeAFolder() async throws {
        try await withServer([
            Exchange(Self.options, status(200, "DAV: 1")), look("/dav/", multistatus(file("/dav/"))),
        ]) { port in
            await #expect(throws: VFSError.notADirectory(.root)) { _ = try await connect(port) }
        }
        let address = try WebDAVAddress(URL(string: "HTTP://[::1]:81/a%20b/")!)
        #expect(address.text(path("é%"), isFolder: false) == "http://[::1]:81/a%20b/%C3%A9%25")
        // As in the `Host` header: some servers compare the two as text.
        for text in ["https://DAV.example:443", "https://dav.example/"] {
            #expect(try WebDAVAddress(URL(string: text)!).text(.root, isFolder: true) == "https://dav.example/")
        }
        for text in ["ftp://a/", "http://a/?b", "http://u@a/", "http://a/%2E%2E/", "http://a/b%2Fc", "a"] {
            #expect(throws: VFSError.unsupported(operation: "this WebDAV address"), "\(text)") {
                _ = try WebDAVAddress(URL(string: text)!)
            }
        }
    }

    /// Nothing goes to the other server, above all no password.
    @Test func aRedirectToAnotherOriginIsAnError() async throws {
        let other = try HTTPTranscriptServer(name: "other", text: "C: GET / HTTP/1.1\nC:\nS: close")
        defer { other.stop() }
        let elsewhere = status(302, "Location: http://127.0.0.1:\(other.port)/dav/")
        let error = VFSError.other(domain: "webdav", code: 302, message: "The server redirects to another address")
        try await withServer([
            Exchange(Self.options, ["no Authorization"], status(401, Self.offer)),
            Exchange(Self.options, [Self.login], elsewhere),
        ]) { port in
            await #expect(throws: error) { _ = try await connect(port) }
        }
        try await play([look("/dav/f", multistatus(file("/dav/f"))), Exchange("GET /dav/f", elsewhere)]) {
            files async throws in
            await #expect(throws: error) { try await files.readAll(path("f")) }
        }
        #expect(other.connections == 0)
    }

    /// A server that lets everybody read asks for the password only at the first upload, which cannot be repeated.
    @Test func anUploadThatIsChallengedCanBeRepeated() async throws {
        let prompts = Prompts()
        let refused = Exchange("PUT /dav/f", ["no Authorization"], status(401, Self.offer))
        let free = look("/dav/f", status(404))
        try await withServer([
            Exchange(Self.options, status(200, "DAV: 1")), Self.root, free, refused,
            Exchange("MKCOL /dav/", ["no Authorization"], status(401, Self.offer)),
            Exchange("MKCOL /dav/", [Self.login], status(405)),
            free,
            Exchange("PUT /dav/f", [Self.login], status(201)),
        ]) { port in
            let files = try await connect(port, prompts)
            await #expect(throws: VFSError.serverBusy()) { try await files.writeFile(path("f"), Data()) }
            try await files.writeFile(path("f"), Data())
            files.disconnect()
        }
        #expect(prompts.requests.values.count == 1)
        // The server is busy when it gets the password.
        try await withServer([
            Exchange(Self.options, status(200, "DAV: 1")), Self.root, free, refused,
            Exchange("MKCOL /dav/", ["no Authorization"], status(401, Self.offer)),
            Exchange("MKCOL /dav/", [Self.login], status(503, "Retry-After: 120")),
        ]) { port in
            let files = try await connect(port, Prompts())
            await #expect(throws: VFSError.serverBusy(retryAfter: 120)) {
                try await files.writeFile(path("f"), Data())
            }
            files.disconnect()
        }
        // The password is wrong.
        try await withServer([
            Exchange(Self.options, status(200, "DAV: 1")), Self.root, free, refused,
            Exchange("MKCOL /dav/", ["no Authorization"], status(401, Self.offer)),
            Exchange("MKCOL /dav/", [Self.login], status(401, Self.offer)),
        ]) { port in
            let files = try await connect(port, Prompts())
            await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
                try await files.writeFile(path("f"), Data())
            }
            files.disconnect()
        }
        // Without a question there is nothing that a repeat could do better.
        try await play([free, refused, Exchange("MKCOL /dav/", status(405))]) { files async throws in
            await #expect(throws: VFSError.authenticationFailed(reason: "HTTP 401")) {
                try await files.writeFile(path("f"), Data())
            }
        }
    }
}
