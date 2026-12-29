import Foundation
import TestSupport
import Testing
import VFS

@testable import HTTPTransport

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

@Suite(.timeLimit(.minutes(1)))
struct Unit_HTTP_Transport {
    // MARK: - Requests and responses

    @Test func aRequestGoesOutAsItIsWritten() async throws {
        let script = "C: PROPFIND /a%2Fb%20c/%C3%A9 HTTP/1.1\nC: X-Any: some value\nC: no Cookie\n" + okReply
        let text = try await play(script) { transport, script in
            let response = try await transport.send(
                HTTPRequest("PROPFIND", script.url("/a%2Fb%20c/%C3%A9"), headers: ["X-Any": "some value"]))
            #expect(response.status == 200)
            #expect(response["content-LENGTH"] == "6")
            return try await response.text()
        }
        #expect(text == "done\r\n")
    }

    @Test func anErrorStatusIsAResponse() async throws {
        let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 503 Slow Down\nS: Content-Length: {length}\nS:\nS: busy\n"
        try await play(script) { transport, script in
            let response = try await transport.send(HTTPRequest("GET", script.url("/")))
            #expect(response.status == 503)
            #expect(try await response.text() == "busy\r\n")
        }
    }

    @Test func aSmallBodyIsSentWhole() async throws {
        let script = "C: POST / HTTP/1.1\nC: Content-Length: 5\nC:\nC: hello\nS: HTTP/1.1 204 No Content\nS:"
        try await play(script) { transport, script in
            let request = HTTPRequest("POST", script.url("/"), body: .data(Data("hello".utf8)))
            let response = try await transport.send(request)
            #expect(response.status == 204)
        }
    }

    @Test func cookiesAreNotKept() async throws {
        let first = "C: GET /1 HTTP/1.1\nC:\nS: HTTP/1.1 204 No Content\nS: Set-Cookie: a=b\nS:\n"
        try await play(first + "C: GET /2 HTTP/1.1\nC: no Cookie\n" + okReply) { transport, script in
            for path in ["/1", "/2"] {
                _ = try await transport.send(HTTPRequest("GET", script.url(path))).data()
            }
        }
    }

    @Test(arguments: ["a\r\nX-Evil: 1", "a\nb", "a\rb", "a\0b"])
    func aLineBreakInAHeaderIsRejected(value: String) async throws {
        let transport = HTTPTransport()
        let url = try #require(URL(string: "http://127.0.0.1:1/"))
        for headers in [["X-Any": value], [value: "x"]] {
            await #expect(throws: VFSError.unsupported(operation: "HTTP header with a line break")) {
                _ = try await transport.send(HTTPRequest("GET", url, headers: headers))
            }
        }
    }

    // MARK: - Uploads

    @Test(arguments: [true, false])
    func aStreamedBodyArrivesWhole(hasLength: Bool) async throws {
        let count = 300_000
        let header =
            hasLength ? "C: Content-Length: \(count)\nC: no Transfer-Encoding" : "C: Transfer-Encoding: chunked"
        let script = "C: PUT / HTTP/1.1\n\(header)\n" + okReply
        let source = CountingSource(length: count)
        let received = try await play(script) { transport, script in
            let body = HTTPRequest.Body.stream(source, length: hasLength ? UInt64(count) : nil)
            _ = try await transport.send(HTTPRequest("PUT", script.url("/"), body: body)).data()
            return script.server.bodyBytesReceived
        }
        #expect(hasLength ? received == count : received > count)
        try await waitUntil { source.closes == 1 }
    }

    @Test func anEmptyStreamIsAnEmptyBody() async throws {
        try await play("C: PUT / HTTP/1.1\nC: Content-Length: 0\n" + okReply) { transport, script in
            let body = HTTPRequest.Body.stream(CountingSource(length: 0), length: 0)
            let response = try await transport.send(HTTPRequest("PUT", script.url("/"), body: body))
            #expect(response.status == 200)
        }
    }

    /// The server must not get a complete body.
    @Test(arguments: [99_999, 100_001])
    func aSourceOfAnotherSizeFails(size: Int) async throws {
        let source = CountingSource(length: size)
        let script = try HTTPScript("C: PUT / HTTP/1.1\nC:\nC: {bytes 1000000}\nC: close")
        defer { script.server.stop() }
        await #expect(throws: VFSError.other(domain: "http", code: 0, message: "The size of the source has changed")) {
            let body = HTTPRequest.Body.stream(source, length: 100_000)
            _ = try await HTTPTransport().send(HTTPRequest("PUT", script.url("/"), body: body))
        }
        #expect(script.server.bodyBytesReceived < 100_000)
        try await waitUntil { source.closes == 1 }
    }

    /// Without a length only the last chunk tells a whole body from one that was given up.
    @Test func aChunkedBodyThatFailsHasNoEnd() async throws {
        struct Failing: ByteSource {
            let source = CountingSource(length: 200_000)
            func read(upTo count: Int) async throws -> Data? {
                guard let data = try await source.read(upTo: count) else { throw VFSError.timedOut }
                return data
            }
            func close() async {}
        }
        for _ in 1...20 {
            let listener = try LoopbackSocket.listen()
            let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/"))
            async let received = onDedicatedThread {
                let end = ContinuousClock.now + .seconds(10)
                let client = try listener.accept(deadline: end)
                var tail: [UInt8] = []
                while let bytes = try? client.read(deadline: end), !bytes.isEmpty { tail = (tail + bytes).suffix(5) }
                return tail
            }
            await #expect(throws: VFSError.timedOut) {
                _ = try await HTTPTransport().send(
                    HTTPRequest("PUT", url, body: .stream(Failing(), length: nil)))
            }
            #expect(try await received != Array("0\r\n\r\n".utf8))
        }
    }

    @Test func anErrorOfTheSourceIsTheErrorOfTheRequest() async throws {
        struct Broken: ByteSource {
            func read(upTo count: Int) async throws -> Data? { throw VFSError.permissionDenied(.root) }
            func close() async {}
        }
        let script = try HTTPScript("C: PUT / HTTP/1.1\nC:\nC: close")
        defer { script.server.stop() }
        await #expect(throws: VFSError.permissionDenied(.root)) {
            _ = try await HTTPTransport().send(
                HTTPRequest("PUT", script.url("/"), body: .stream(Broken(), length: 10)))
        }
    }

    @Test func aServerThatStopsReadingHoldsTheSourceBack() async throws {
        let size = 64 << 20
        let source = CountingSource(length: size)
        let script = "C: PUT / HTTP/1.1\nC:\nC: {bytes 65536}\nS: wait\nC: close"
        try await play(script) { transport, script in
            let sending = Task {
                try await transport.send(
                    HTTPRequest("PUT", script.url("/"), body: .stream(source, length: UInt64(size))))
            }
            let taken = try await settled { source.count }
            let received = script.server.bodyBytesReceived
            #expect(received >= 65536)
            let ahead = taken - received - (try heldByKernel(port: script.server.port))
            #expect(ahead <= 1 << 20)
            sending.cancel()
            await #expect(throws: VFSError.cancelled) { _ = try await sending.value }
            script.server.proceed()
        }
        try await waitUntil { source.closes == 1 }
    }

    // MARK: - Downloads

    @Test func chunksArriveAsTheyAreSent() async throws {
        let script = """
            C: GET / HTTP/1.1
            C:
            S: HTTP/1.1 200 OK
            S: Content-Type: a/b
            S: Content-Length: {length}
            S:
            S: first
            S: wait
            S: second
            """
        try await play(script) { transport, script in
            let body = try await transport.send(HTTPRequest("GET", script.url("/"))).body
            #expect(try await body.read(upTo: 100) == Data("first\r\n".utf8))
            script.server.proceed()
            #expect(try await body.read(upTo: 3) == Data("sec".utf8))
            #expect(try await body.read(upTo: 100) == Data("ond\r\n".utf8))
            #expect(try await body.read(upTo: 100) == nil)
            #expect(try await body.read(upTo: 100) == nil)
        }
    }

    @Test(arguments: [true, false])
    func cancellingClosesTheSocket(isWaitingForHead: Bool) async throws {
        let head =
            isWaitingForHead ? "" : "S: HTTP/1.1 200 OK\nS: Content-Type: a/b\nS: Content-Length: 100\nS:\nS: first\n"
        let closing = try await play("C: GET / HTTP/1.1\nC:\n\(head)C: close") { transport, script in
            let request = Task {
                let body = try await transport.send(HTTPRequest("GET", script.url("/"))).body
                while try await body.read(upTo: 100) != nil {}
            }
            try await Task.sleep(for: .milliseconds(300))
            request.cancel()
            let start = ContinuousClock.now
            await #expect(throws: VFSError.cancelled) { try await request.value }
            try await script.server.finish()
            return start.duration(to: .now)
        }
        #expect(closing < .seconds(1))
    }

    @Test func closingTheBodyEndsTheRequest() async throws {
        let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS:\nS: {bytes 100000}\nC: close"
        try await play(script) { transport, script in
            let body = try await transport.send(HTTPRequest("GET", script.url("/"))).body
            _ = try await body.read(upTo: 1)
            await body.close()
            #expect(try await body.read(upTo: 1) == nil)
        }
    }

    /// It must not look like a shorter body.
    @Test func aCancelledReadOfAReceivedBodyFails() async throws {
        let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: {length}\nS:\nS: {bytes 100000}"
        try await play(script) { transport, script in
            let body = try await transport.send(HTTPRequest("GET", script.url("/"))).body
            _ = try await body.read(upTo: 1)
            try await script.server.finish()
            try await Task.sleep(for: .milliseconds(200))
            let reading = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                _ = try await body.read(upTo: 1)
                return try await body.read(upTo: 1)
            }
            await #expect(throws: VFSError.cancelled) { _ = try await reading.value }
            await body.close()
            #expect(try await body.read(upTo: 1) == nil)
        }
    }

    @Test func aBodyWithoutAReaderEndsTheRequest() async throws {
        let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Type: a/b\nS:\nS: first\nC: close"
        let status = try await play(script) { transport, script in
            try await transport.send(HTTPRequest("GET", script.url("/"))).status
        }
        #expect(status == 200)
    }

    // MARK: - Redirects

    @Test(arguments: [301, 302, 307, 308])
    func aRedirectToAnotherOriginIsNotFollowed(status: Int) async throws {
        for target in ["http://localhost:{port}/", "https://127.0.0.1:{port}/", "http://127.0.0.1:1/"] {
            let transport = HTTPTransport()
            let other = try HTTPScript("C: GET / HTTP/1.1\n" + okReply)
            defer { other.server.stop() }
            let location = target.replacing("{port}", with: "\(other.server.port)")
            let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 \(status) Moved\nS: Location: \(location)\n"
            try await play(script + "S: Content-Length: 0\nS:", with: transport) { transport, script in
                let response = try await transport.send(HTTPRequest("GET", script.url("/")))
                #expect(response.status == status)
                #expect(response["Location"] == location)
            }
            #expect(other.server.connections == 0)
        }
    }

    private static let redirect =
        "HTTP/1.1\nC:\nS: HTTP/1.1 307 Moved\nS: Location: /b\nS: Content-Length: 0\nS:\n"

    @Test func aRedirectWithinTheOriginIsFollowed() async throws {
        try await play("C: GET /a \(Self.redirect)C: GET /b HTTP/1.1\n" + okReply) { transport, script in
            let response = try await transport.send(HTTPRequest("GET", script.url("/a")))
            #expect(response.status == 200)
            #expect(response.url == script.url("/b"))
        }
    }

    @Test func aRequestCanRefuseEveryRedirect() async throws {
        try await play("C: GET /a \(Self.redirect)") { transport, script in
            var request = HTTPRequest("GET", script.url("/a"))
            request.followsRedirects = false
            let response = try await transport.send(request)
            #expect(response.status == 307)
        }
    }

    @Test func aStreamedBodyIsNotSentTwice() async throws {
        try await play("C: PUT /a \(Self.redirect)") { transport, script in
            let body = HTTPRequest.Body.stream(CountingSource(length: 10), length: 10)
            let response = try await transport.send(HTTPRequest("PUT", script.url("/a"), body: body))
            #expect(response.status == 307)
        }
    }

    /// A 303 turns a DELETE into a GET, which would look like success.
    @Test func aRedirectWithAnotherMethodIsNotFollowed() async throws {
        let script = "C: DELETE /a HTTP/1.1\nC:\nS: HTTP/1.1 303 See Other\nS: Location: /b\nS: Content-Length: 0\nS:"
        try await play(script) { transport, script in
            let response = try await transport.send(HTTPRequest("DELETE", script.url("/a")))
            #expect(response.status == 303)
        }
    }

    // MARK: - Time limits

    /// Also after a body: once it has gone out, the longer limit of a stall is over.
    @Test(arguments: ["", "data", "stream", "chunks"])
    func aReplyThatDoesNotComeTimesOut(body: String) async throws {
        let count = 100_000
        try await play("C: PUT / HTTP/1.1\nC:\nC: \(body.isEmpty ? "" : "{bytes \(count)}")\nC: close") {
            transport, script in
            var request = HTTPRequest("PUT", script.url("/"))
            request.body =
                switch body {
                case "data": .data(Data(count: count))
                case "stream": .stream(CountingSource(length: count), length: UInt64(count))
                case "chunks": .stream(CountingSource(length: count), length: nil)
                default: nil
                }
            request.replyTimeout = .milliseconds(300)
            let start = ContinuousClock.now
            await #expect(throws: VFSError.timedOut) { _ = try await transport.send(request) }
            #expect(start.duration(to: .now) < .seconds(10))
        }
    }

    /// A pause in the middle of a body is a stall, which has its own limit.
    @Test func theReplyLimitDoesNotCutAPauseInTheBody() async throws {
        let size = 16 << 20
        let listener = try LoopbackSocket.listen()
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/"))
        async let serving: Void = onDedicatedThread {
            let end = ContinuousClock.now + .seconds(10)
            let client = try listener.accept(deadline: end)
            while try client.readLine(deadline: end) != [13, 10] {}
            Thread.sleep(forTimeInterval: 1.5)
            var rest = size
            while rest > 0 {
                let bytes = try client.read(deadline: end)
                if bytes.isEmpty { return }
                rest -= bytes.count
            }
            try client.write(Array("HTTP/1.1 204 No Content\r\n\r\n".utf8), deadline: end)
        }
        let transport = HTTPTransport()
        var request = HTTPRequest("PUT", url, body: .data(Data(count: size)))
        request.replyTimeout = .milliseconds(500)
        let result: Result<HTTPResponse, any Error>
        do { result = .success(try await transport.send(request)) } catch { result = .failure(error) }
        transport.invalidate()
        _ = try? await serving
        #expect(try result.get().status == 204)
    }

    /// The session would keep a request back for a free connection, while its time runs out.
    @Test func manyTransfersDoNotHoldUpARequest() async throws {
        let held =
            "C: GET /held HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: 5000\nS:\nS: {bytes 1000}\nC: close\n"
        let script = String(repeating: held, count: 36) + "C: GET /small HTTP/1.1\n" + okReply
        try await play(script) { transport, script in
            var bodies: [any ByteSource] = []
            for _ in 1...36 {
                var request = HTTPRequest("GET", script.url("/held"))
                request.replyTimeout = .seconds(5)
                bodies.append(try await transport.send(request).body)
            }
            #expect(try await transport.send(HTTPRequest("GET", script.url("/small"))).text() == "done\r\n")
            for body in bodies { await body.close() }
        }
    }

    @Test func theReplyLimitRunsFromTheEndOfTheBody() async throws {
        let size = 16 << 20
        let listener = try LoopbackSocket.listen()
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/"))
        async let serving: Void = onDedicatedThread {
            let end = ContinuousClock.now + .seconds(10)
            let client = try listener.accept(deadline: end)
            while try client.readLine(deadline: end) != [13, 10] {}
            var rest = size
            var pause = size
            while rest > 0 {
                let bytes = try client.read(deadline: end)
                if bytes.isEmpty { return }
                rest -= bytes.count
                if rest < pause {
                    pause -= 512 << 10
                    Thread.sleep(forTimeInterval: 0.1)
                }
            }
            try client.write(Array("HTTP/1.1 204 No Content\r\n\r\n".utf8), deadline: end)
        }
        let transport = HTTPTransport()
        var request = HTTPRequest("PUT", url, body: .data(Data(count: size)))
        request.replyTimeout = .milliseconds(1500)
        let result: Result<HTTPResponse, any Error>
        do { result = .success(try await transport.send(request)) } catch { result = .failure(error) }
        transport.invalidate()
        _ = try? await serving
        #expect(try result.get().status == 204)
    }

    @Test func aBodyThatStopsTimesOut() async throws {
        let script =
            "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Type: a/b\nS: Content-Length: 100\nS:\nS: first\nC: close"
        try await play(script) { transport, script in
            var request = HTTPRequest("GET", script.url("/"))
            request.dataStall = .milliseconds(300)
            let response = try await transport.send(request)
            await #expect(throws: VFSError.timedOut) { _ = try await response.data() }
        }
    }

    @Test func aSlowReaderIsNoTimeout() async throws {
        let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: {length}\nS:\nS: {bytes 3000000}"
        let data = try await play(script) { transport, script in
            var request = HTTPRequest("GET", script.url("/"))
            request.dataStall = .milliseconds(200)
            let response = try await transport.send(request)
            let first = try await response.body.read(upTo: 1) ?? Data()
            try await Task.sleep(for: .milliseconds(800))
            return first + (try await response.data())
        }
        #expect(data == HTTPTranscriptServer.content(count: 3_000_000))
    }

    // MARK: - Challenges

    private static let challenge = """
        C: GET /1 HTTP/1.1
        C: no Authorization
        C:
        S: HTTP/1.1 401 Unauthorized
        S: WWW-Authenticate: Basic realm="files"
        S: Content-Length: {length}
        S:
        S: who?

        """

    @Test func aBasicChallengeIsAskedOncePerTransport() async throws {
        let asked = Recorder<HTTPChallenge>()
        let hook: HTTPTransport.ChallengeHook = { challenge in
            asked.append(challenge)
            return .credential(user: "demo", password: secret("wörd"))
        }
        let value = "Basic " + Data("demo:wörd".utf8).base64EncodedString()
        let script =
            Self.challenge + "C: GET /1 HTTP/1.1\nC: Authorization: \(value)\n" + okReply
            + "C: GET /2 HTTP/1.1\nC: Authorization: \(value)\n" + okReply
        try await play(script, with: HTTPTransport(answerChallenge: hook)) { transport, script in
            for path in ["/1", "/2"] {
                let text = try await transport.send(HTTPRequest("GET", script.url(path))).text()
                #expect(text == "done\r\n")
            }
        }
        #expect(asked.values == [HTTPChallenge(method: .basic, realm: "files", previousFailures: 0)])

        let second = Self.challenge + "C: GET /1 HTTP/1.1\nC: Authorization: \(value)\n" + okReply
        try await play(second, with: HTTPTransport(answerChallenge: hook)) { transport, script in
            let response = try await transport.send(HTTPRequest("GET", script.url("/1")))
            #expect(response.status == 200)
        }
        #expect(asked.values.count == 2)
    }

    @Test(arguments: [true, false])
    func withoutAnAnswerTheCallerGetsThe401(hasHook: Bool) async throws {
        let hook: HTTPTransport.ChallengeHook = { _ in .none }
        let transport = HTTPTransport(answerChallenge: hasHook ? hook : nil)
        try await play(Self.challenge, with: transport) { transport, script in
            let response = try await transport.send(HTTPRequest("GET", script.url("/1")))
            #expect(response.status == 401)
        }
    }

    @Test func aStreamedBodyThatIsChallengedGivesThe401() async throws {
        let script = Self.challenge.replacing("GET", with: "PUT")
        try await play(script) { transport, script in
            let body = HTTPRequest.Body.stream(CountingSource(length: 10), length: 10)
            let response = try await transport.send(HTTPRequest("PUT", script.url("/1"), body: body))
            #expect(response.status == 401)
        }
    }

    /// The credential would come too late: the source cannot be read again.
    @Test func aStreamedBodyIsNotAskedAbout() async throws {
        let transport = HTTPTransport(answerChallenge: { _ in .credential(user: "demo", password: secret("x")) })
        try await play(Self.challenge.replacing("GET", with: "PUT"), with: transport) { transport, script in
            let body = HTTPRequest.Body.stream(CountingSource(length: 10), length: 10)
            let response = try await transport.send(HTTPRequest("PUT", script.url("/1"), body: body))
            #expect(response.status == 401)
        }
    }

    @Test func aHookThatThrowsFailsTheRequest() async throws {
        let transport = HTTPTransport(answerChallenge: { _ in throw VFSError.authenticationFailed(reason: "no") })
        try await play(Self.challenge, with: transport) { transport, script in
            await #expect(throws: VFSError.authenticationFailed(reason: "no")) {
                _ = try await transport.send(HTTPRequest("GET", script.url("/1")))
            }
        }
    }

    @Test func theTimeOfTheHookDoesNotCount() async throws {
        let transport = HTTPTransport(answerChallenge: { _ in
            try await Task.sleep(for: .milliseconds(900))
            return .none
        })
        try await play(Self.challenge, with: transport) { transport, script in
            var request = HTTPRequest("GET", script.url("/1"))
            request.replyTimeout = .milliseconds(300)
            let response = try await transport.send(request)
            #expect(response.status == 401)
        }
    }

    // MARK: - Questions about a certificate

    /// Requests on one connection share its question, but only one of them is asked.
    @Test func aRefusedCertificateReachesTheOthers() async throws {
        let (exchange, trust, result) = try waitingExchange(replyTimeout: .seconds(20))
        // The second is given up, which refuses nothing.
        for error in [VFSError.certificateRejected(reason: "no"), .cancelled] {
            let asker = HTTPExchange(request: exchange.request, trust: trust)
            let refused = AsyncStream<Void>.makeStream()
            asker.ask(aboutServer: true) {
                throw error
            } orElse: {
                refused.continuation.finish()
            }
            for await _ in refused.stream {}
        }
        exchange.complete(URLError(.cancelled))
        await #expect(throws: VFSError.certificateRejected(reason: "no")) { _ = try await result.value }
    }

    @Test func aCancelThatNobodyAskedForIsALostConnection() async throws {
        let (exchange, _, result) = try waitingExchange(replyTimeout: .seconds(20))
        exchange.complete(URLError(.cancelled))
        await #expect(throws: VFSError.connectionLost) { _ = try await result.value }
    }

    @Test func anOldRefusalIsNotTakenForANewOne() async throws {
        let (earlier, trust, _) = try waitingExchange(replyTimeout: .seconds(20))
        trust.refuse(.certificateRejected(reason: "no"), at: earlier.origin)
        let later = HTTPExchange(request: earlier.request, trust: trust)
        let result = Task { try await later.start(URLSession.shared.dataTask(with: earlier.request.url)) }
        later.complete(URLError(.cancelled))
        await #expect(throws: VFSError.connectionLost) { _ = try await result.value }
        earlier.end(nil)
    }

    /// Also if its hook never returns, or the limits of the others would be off for good.
    @Test func aQuestionEndsWithTheRequestThatAsks() async throws {
        let (exchange, trust, result) = try waitingExchange(replyTimeout: .milliseconds(400))
        let asker = HTTPExchange(request: exchange.request, trust: trust)
        let hook = AsyncStream<Void>.makeStream()
        asker.ask(aboutServer: true) {
            await Task { for await _ in hook.stream {} }.value
        } orElse: {
        }
        #expect(trust.isOpen(at: exchange.origin))
        asker.end(.cancelled)
        #expect(!trust.isOpen(at: exchange.origin))
        await #expect(throws: VFSError.timedOut) { _ = try await result.value }
        hook.continuation.finish()
    }

    @Test func theTimeOfAQuestionDoesNotCountForTheOthers() async throws {
        let (exchange, trust, result) = try waitingExchange(replyTimeout: .milliseconds(400))
        let asker = NSObject()
        trust.open(by: asker, at: exchange.origin)
        try await Task.sleep(for: .milliseconds(1100))
        let answered = ContinuousClock.now
        trust.close(by: asker, at: exchange.origin)
        await #expect(throws: VFSError.timedOut) { _ = try await result.value }
        #expect(answered.duration(to: .now) >= .milliseconds(380))
    }

    /// An exchange that waits for a server that says nothing.
    private func waitingExchange(
        replyTimeout: Duration
    ) throws -> (HTTPExchange, HTTPTrustQuestions, Task<HTTPResponse, any Error>) {
        let listener = try LoopbackSocket.listen()
        let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)/"))
        var request = HTTPRequest("GET", url)
        request.replyTimeout = replyTimeout
        let trust = HTTPTrustQuestions()
        let exchange = HTTPExchange(request: request, trust: trust)
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: url)
        let result = Task {
            defer { listener.close() }
            return try await exchange.start(task)
        }
        return (exchange, trust, result)
    }

    // MARK: - Errors

    @Test func eachURLErrorHasItsVFSError() {
        let expected: [(URLError.Code, VFSError)] = [
            (.timedOut, .timedOut), (.networkConnectionLost, .connectionLost),
            (.notConnectedToInternet, .connectionLost), (.cannotFindHost, .hostNotFound("example.com")),
            (.dnsLookupFailed, .hostNotFound("example.com")), (.cannotConnectToHost, .connectionRefused),
            (.cancelled, .cancelled),
        ]
        for (code, error) in expected {
            #expect(vfsError(URLError(code), host: "example.com") == error)
        }
        let certificate: [URLError.Code] = [
            .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
            .serverCertificateNotYetValid, .secureConnectionFailed, .clientCertificateRejected,
            .clientCertificateRequired,
        ]
        for code in certificate {
            guard case .certificateRejected = vfsError(URLError(code), host: "") else {
                Issue.record("\(code)")
                continue
            }
        }
        let other = vfsError(URLError(.cannotDecodeRawData), host: "")
        #expect(other == .other(domain: "http", code: -1015, message: "The HTTP request failed"))
    }

    @Test func aClosedPortIsConnectionRefused() async throws {
        let port = try LoopbackSocket.listen().port
        let url = try #require(URL(string: "http://127.0.0.1:\(port)/"))
        await #expect(throws: VFSError.connectionRefused) {
            _ = try await HTTPTransport().send(HTTPRequest("GET", url))
        }
    }

    @Test func aBodyOutlivesItsTransportAsALostConnection() async throws {
        let script = try HTTPScript(
            "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Type: a/b\nS:\nS: first\nC: close")
        let body = try await HTTPTransport().send(HTTPRequest("GET", script.url("/"))).body
        await #expect(throws: VFSError.connectionLost) { while try await body.read(upTo: 100) != nil {} }
        try await script.server.finish()
    }

    @Test func invalidatingEndsEveryRequest() async throws {
        try await play("C: GET / HTTP/1.1\nC:\nC: close") { transport, script in
            let request = Task { try await transport.send(HTTPRequest("GET", script.url("/"))) }
            try await Task.sleep(for: .milliseconds(200))
            transport.invalidate()
            await #expect(throws: VFSError.connectionLost) { _ = try await request.value }
            await #expect(throws: VFSError.connectionLost) {
                _ = try await transport.send(HTTPRequest("GET", script.url("/")))
            }
        }
    }
}

@Suite(.timeLimit(.minutes(1)))
struct Transcript_HTTP_Errors {
    /// What has arrived is delivered first.
    @Test(
        arguments: ["close", "abort"], ["HTTP/1.1 200 OK", "HTTP/1.0 200 OK", "HTTP/1.1 200 OK\nS: Connection: close"])
    func aTruncatedBodyIsALostConnection(ending: String, head: String) async throws {
        let script = """
            C: GET / HTTP/1.1
            C:
            S: \(head)
            S: Content-Type: a/b
            S: Content-Length: 1000
            S: Content-Encoding: identity
            S:
            S: only this
            S[delay=200]: \(ending)
            """
        try await play(script) { transport, script in
            let body = try await transport.send(HTTPRequest("GET", script.url("/"))).body
            #expect(try await body.read(upTo: 100) == Data("only this\r\n".utf8))
            await #expect(throws: VFSError.connectionLost) { _ = try await body.read(upTo: 100) }
        }
    }

    #if !canImport(Darwin)
        /// URLSession on macOS reports such a body as complete, and nothing tells the difference.
        @Test func aTruncatedChunkedBodyIsALostConnection() async throws {
            let script = """
                C: GET / HTTP/1.1
                C:
                S: HTTP/1.1 200 OK
                S: Content-Type: a/b
                S: Transfer-Encoding: chunked
                S:
                S: 5
                S: hello
                S[delay=200]: close
                """
            try await play(script) { transport, script in
                let response = try await transport.send(HTTPRequest("GET", script.url("/")))
                await #expect(throws: VFSError.connectionLost) { _ = try await response.data() }
            }
        }
    #endif

    /// Amazon answers so for a bucket in another region.
    @Test(arguments: ["GET", "HEAD", "PUT"]) func aRedirectToNowhereIsTheAnswer(method: String) async throws {
        let script =
            "C: \(method) / HTTP/1.1\nC:\nS: HTTP/1.1 301 Moved Permanently\nS: X-Region: r\nS: Content-Length: 0\nS:"
        try await play(script) { transport, script in
            let response = try await transport.send(HTTPRequest(method, script.url("/")))
            #expect(response.status == 301)
            #expect(response["X-Region"] == "r")
            #expect(try await response.data().isEmpty)
        }
    }

    @Test func aHeadHasNoBody() async throws {
        let script = "C: HEAD / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: 1000\nS:"
        try await play(script) { transport, script in
            let response = try await transport.send(HTTPRequest("HEAD", script.url("/")))
            #expect(response["Content-Length"] == "1000")
            let body = try await response.data()
            #expect(body.isEmpty)
        }
    }

    @Test func aConnectionThatEndsBeforeTheReplyIsLost() async throws {
        try await play("C: PUT / HTTP/1.1\nC:\nS: abort") { transport, script in
            let request = HTTPRequest("PUT", script.url("/"), body: .data(Data("x".utf8)))
            await #expect(throws: VFSError.connectionLost) { _ = try await transport.send(request) }
        }
    }
}
