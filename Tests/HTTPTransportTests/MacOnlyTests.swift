#if canImport(Darwin)
    import Diagnostics
    import Foundation
    import Synchronization
    import TestSupport
    import Testing
    import VFS

    @testable import HTTPTransport

    // What FoundationNetworking on Linux cannot do (testing.md section 20, S8).

    private let refusal = "S: Content-Length: {length}\nS:\nS: who?\n"
    /// Answers every challenge that `accepts` names, and keeps all of them.
    private final class Answers: Sendable {
        private let recorder = Recorder<HTTPChallenge>()
        var challenges: [HTTPChallenge] { recorder.values }

        func hook(for accepts: HTTPChallenge.Method) -> HTTPTransport.ChallengeHook {
            { challenge in
                self.recorder.append(challenge)
                guard challenge.method == accepts else { return .otherMethod }
                guard challenge.previousFailures == 0 else { return .none }
                return .credential(user: "demo", password: secret("password"))
            }
        }
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_DigestChallenge {
        private static let offer =
            "S: HTTP/1.1 401 Unauthorized\n"
            + "S: WWW-Authenticate: Digest realm=\"files\", nonce=\"abc\", qop=\"auth\", algorithm=MD5\n" + refusal

        @Test func aDigestChallengeIsAskedOncePerTransport() async throws {
            let script =
                "C: GET /1 HTTP/1.1\nC: no Authorization\nC:\n" + Self.offer
                + "C: GET /1 HTTP/1.1\nC: Authorization: Digest *\n" + okReply
                + "C: GET /2 HTTP/1.1\nC: Authorization: Digest *\n" + okReply
            let answers = Answers()
            for expected in 1...2 {
                let transport = HTTPTransport(answerChallenge: answers.hook(for: .digest))
                try await play(script, with: transport) { transport, script in
                    for path in ["/1", "/2"] {
                        let response = try await transport.send(HTTPRequest("GET", script.url(path)))
                        #expect(response.status == 200)
                    }
                }
                #expect(answers.challenges.count == expected)
            }
            #expect(answers.challenges[0] == HTTPChallenge(method: .digest, realm: "files", previousFailures: 0))
        }

        /// URLSession knows the credential, but it cannot send the body again.
        @Test func aStreamedBodyWithAnOldNonceIsSentOnce() async throws {
            let script =
                "C: GET /1 HTTP/1.1\nC:\n" + Self.offer
                + "C: GET /1 HTTP/1.1\nC: Authorization: Digest *\n" + okReply
                + "C: PUT /2 HTTP/1.1\nC:\nC: {bytes 10}\n"
                + Self.offer.replacing("nonce=\"abc\"", with: "nonce=\"def\", stale=true") + "C: close"
            let transport = HTTPTransport(answerChallenge: Answers().hook(for: .digest))
            try await play(script, with: transport) { transport, script in
                _ = try await transport.send(HTTPRequest("GET", script.url("/1")))
                let body = HTTPRequest.Body.stream(CountingSource(length: 10), length: 10)
                let response = try await transport.send(HTTPRequest("PUT", script.url("/2"), body: body))
                #expect(response.status == 401)
            }
        }

        @Test func aWrongPasswordIsAskedAboutAgain() async throws {
            let script =
                "C: GET / HTTP/1.1\nC: no Authorization\nC:\n" + Self.offer
                + "C: GET / HTTP/1.1\nC: Authorization: Digest *\nC:\n" + Self.offer
            let answers = Answers()
            let transport = HTTPTransport(answerChallenge: answers.hook(for: .digest))
            try await play(script, with: transport) { transport, script in
                let response = try await transport.send(HTTPRequest("GET", script.url("/")))
                #expect(response.status == 401)
            }
            #expect(answers.challenges.map(\.previousFailures) == [0, 1])
        }
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_NTLMChallenge {
        /// A type 2 message: flags for Unicode and NTLM, a fixed challenge, no target.
        private static let typeTwo: String = {
            var message = Data("NTLMSSP\0".utf8)
            message += [2, 0, 0, 0] + [0, 0, 0, 0, 56, 0, 0, 0] + [0x01, 0x02, 0x08, 0x00]
            message += [1, 2, 3, 4, 5, 6, 7, 8] + [UInt8](repeating: 0, count: 8)
            message += [4, 0, 4, 0, 56, 0, 0, 0] + [10, 0, 0, 0, 0, 0, 0, 15] + [0, 0, 0, 0]
            return message.base64EncodedString()
        }()

        /// Negotiate comes first, and `otherMethod` leads to NTLM.
        @Test func theHandshakeRunsOnOneConnection() async throws {
            let script =
                "C: GET / HTTP/1.1\nC: no Authorization\nC:\nS: HTTP/1.1 401 Unauthorized\n"
                + "S: WWW-Authenticate: Negotiate\nS: WWW-Authenticate: NTLM\n" + refusal
                + "C: GET / HTTP/1.1\nC: Authorization: NTLM *\nC:\nS: HTTP/1.1 401 Unauthorized\n"
                + "S: WWW-Authenticate: NTLM \(Self.typeTwo)\n" + refusal
                + "C: GET / HTTP/1.1\nC: Authorization: NTLM *\n" + okReply
            let answers = Answers()
            let transport = HTTPTransport(answerChallenge: answers.hook(for: .ntlm))
            try await play(script, with: transport) { transport, script in
                let response = try await transport.send(HTTPRequest("GET", script.url("/")))
                #expect(response.status == 200)
            }
            #expect(answers.challenges.map(\.method) == [.negotiate, .ntlm])
        }
    }

    private func download(_ size: Int = 64 << 20) -> String {
        "C: GET /large HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: \(size)\nS:\nS: {bytes \(size)}\n"
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_DownloadBackPressure {
        @Test func aSlowReaderHoldsTheServerBackAndNobodyElse() async throws {
            let script = download() + "C: close\nC: GET /small HTTP/1.1\n" + okReply
            try await play(script) { transport, script in
                let body = try await transport.send(HTTPRequest("GET", script.url("/large"))).body
                let first = try await body.read(upTo: 1000)
                let sent = try await settled { script.server.bytesSent }
                #expect(sent < 16 << 20)

                let small = try await transport.send(HTTPRequest("GET", script.url("/small")))
                #expect(try await small.text() == "done\r\n")

                #expect(first == HTTPTranscriptServer.content(count: 1000))
                await body.close()
            }
        }

        @Test func aPausedDownloadIsWhole() async throws {
            let size = 12 << 20
            let isWhole = try await play(download(size)) { transport, script in
                let body = try await transport.send(HTTPRequest("GET", script.url("/large"))).body
                var received = Data()
                while let part = try await body.read(upTo: 1 << 20) {
                    if received.count < 4 << 20 { try await Task.sleep(for: .milliseconds(2)) }
                    received += part
                }
                return received == HTTPTranscriptServer.content(count: size)
            }
            #expect(isWhole)
        }
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_DownloadCancel {
        /// Also while the callback of the session waits for the reader.
        @Test(arguments: [true, false])
        func cancellingClosesTheSocket(isReading: Bool) async throws {
            let closing = try await play(download() + "C: close") { transport, script in
                let started = AsyncStream.makeStream(of: Void.self)
                let download = Task {
                    let body = try await transport.send(HTTPRequest("GET", script.url("/large"))).body
                    _ = try await body.read(upTo: 1000)
                    started.continuation.finish()
                    if !isReading { try? await Task.sleep(for: .seconds(30)) }
                    while try await body.read(upTo: 1000) != nil {}
                }
                for await _ in started.stream {}
                if !isReading { _ = try await settled { script.server.bytesSent } }
                download.cancel()
                let start = ContinuousClock.now
                await #expect(throws: VFSError.cancelled) { try await download.value }
                try await script.server.finish()
                return start.duration(to: .now)
            }
            #expect(closing < .seconds(1))
        }
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_SlowSourceRelay {
        /// The body is whole when the source has ended, not when enough bytes have come.
        @Test func theLastChunkWaitsForTheEndOfTheSource() async throws {
            struct Pausing: ByteSource {
                let source = CountingSource(length: 1001)
                func read(upTo count: Int) async throws -> Data? {
                    if source.count == 1000 { try await Task.sleep(for: .milliseconds(300)) }
                    return try await source.read(upTo: source.count == 0 ? 1000 : count)
                }
                func close() async {}
            }
            let script = try HTTPScript("C: PUT / HTTP/1.1\nC:\nC: {bytes 1000000}\nC: close")
            defer { script.server.stop() }
            await #expect(
                throws: VFSError.other(domain: "http", code: 0, message: "The size of the source has changed")
            ) {
                _ = try await HTTPTransport().send(
                    HTTPRequest("PUT", script.url("/"), body: .stream(Pausing(), length: 1000)))
            }
            #expect(script.server.bodyBytesReceived == 0)
        }

        /// The body of one transport is the source of an upload on another.
        @Test func aSlowSourceDoesNotStopItsOwnRelay() async throws {
            let source = try HTTPScript(
                """
                C: GET / HTTP/1.1
                C:
                S: HTTP/1.1 200 OK
                S: Content-Length: {length}
                S: Content-Type: a/b
                S:
                S: first
                S[delay=300]: second
                S[delay=300]: third
                """)
            let script = "C: PUT / HTTP/1.1\nC: Content-Length: 22\nC:\nC: {bytes 22}\nS: HTTP/1.1 201 Created\nS:"
            let reader = HTTPTransport()
            try await play(script) { writer, script in
                let body = try await reader.send(HTTPRequest("GET", source.url("/"))).body
                let request = HTTPRequest("PUT", script.url("/"), body: .stream(body, length: 22))
                let response = try await writer.send(request)
                #expect(response.status == 201)
            }
            try await source.server.finish()
        }
    }

    @Suite(.timeLimit(.minutes(1)))
    struct Unit_HTTP_BodyPipe {
        /// The session would take its end for the end of the body.
        @Test func aBodyThatWasGivenUpStaysUntilTheSessionHasClosedIt() async throws {
            var pipe: HTTPBodyPipe? = HTTPBodyPipe()
            weak let left = pipe
            let stream = try #require(pipe?.stream)
            stream.open()
            pipe?.close()
            pipe?.taskHasCompleted()
            pipe = nil
            try await Task.sleep(for: .milliseconds(200))
            #expect(left != nil)
            #expect(stream.streamStatus == .open)
            stream.close()
            try await waitUntil { left == nil }
        }
    }

    @Suite(.timeLimit(.minutes(1)), .tags(.security))
    struct Unit_HTTP_ServerTrust {
        @Test func theSystemRefusesAnUnknownCertificate() async throws {
            try await withTLSServer { url, _ in
                await #expect(throws: VFSError.certificateRejected(reason: "the certificate could not be verified")) {
                    _ = try await HTTPTransport().send(HTTPRequest("GET", url))
                }
            }
        }

        @Test func theHookDecides() async throws {
            try await withTLSServer { url, certificate in
                let seen = Mutex<HTTPServerIdentity?>(nil)
                let transport = HTTPTransport(checkServer: { identity in seen.withLock { $0 = identity } })
                let response = try await transport.send(HTTPRequest("GET", url))
                #expect(response.status == 200)
                let identity = try #require(seen.withLock { $0 })
                #expect(identity.host == "localhost")
                #expect(identity.port == url.port)
                #expect(identity.certificates == [certificate])
            }
        }

        @Test func aRefusalIsTheErrorOfTheRequest() async throws {
            try await withTLSServer { url, _ in
                let transport = HTTPTransport(checkServer: { _ in
                    throw VFSError.certificateRejected(reason: "not this one")
                })
                await #expect(throws: VFSError.certificateRejected(reason: "not this one")) {
                    _ = try await transport.send(HTTPRequest("GET", url))
                }
            }
        }

        /// The hook trusts everybody, so only the version is left to refuse (security.md section 15).
        @Test(arguments: ["-tls1", "-tls1_1", "-tls1_2"]) func theLowestVersionIsTLS12(version: String) async throws {
            try await withTLSServer([version]) { url, _ async throws in
                let transport = HTTPTransport(checkServer: { _ in })
                if version == "-tls1_2" {
                    #expect(try await transport.send(HTTPRequest("GET", url)).status == 200)
                } else {
                    await #expect(throws: VFSError.certificateRejected(reason: "the TLS connection failed")) {
                        _ = try await transport.send(HTTPRequest("GET", url))
                    }
                }
            }
        }

        /// Runs `body` with the address of an `openssl s_server` for `localhost`, and its certificate.
        private func withTLSServer(
            _ options: [String] = [], _ body: (URL, Data) async throws -> Void
        ) async throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: "https-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let certificate = directory.appending(path: "certificate.der").path
            let key = directory.appending(path: "key.pem").path
            let making = openssl([
                "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1", "-subj", "/CN=localhost",
                "-addext", "subjectAltName=DNS:localhost", "-keyout", key, "-out", certificate, "-outform", "DER",
            ])
            // `waitUntilExit` can miss the end on a thread of the tasks, and then waits for ever.
            let ended = AsyncStream<Void>.makeStream()
            making.terminationHandler = { _ in ended.continuation.finish() }
            try making.run()
            for await _ in ended.stream {}
            // The port is free again when the listener goes at the end of the statement.
            let port = try LoopbackSocket.listen().port
            let server = openssl(
                [
                    "s_server", "-accept", "\(port)", "-cert", certificate, "-certform", "DER", "-key", key, "-www",
                ] + options)
            try server.run()
            defer { server.terminate() }
            try await waitUntil {
                (try? LoopbackSocket.connect(port: port, deadline: .now + .seconds(1))) != nil
            }
            try await body(
                #require(URL(string: "https://localhost:\(port)/")), Data(contentsOf: URL(filePath: certificate)))
        }

        private func openssl(_ arguments: [String]) -> Process {
            let process = Process()
            process.executableURL = URL(filePath: "/usr/bin/openssl")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return process
        }
    }
#endif
