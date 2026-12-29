import Foundation
import TestSupport
import Testing

@Suite(.timeLimit(.minutes(1)))
struct Transcript_HTTP_Harness {
    private static let put =
        "PUT /folder/hello%20there.txt HTTP/1.1\r\nx-any: 1\r\nContent-Length: 11\r\n\r\nfirst\nagain"

    @Test func exampleReplaysFromStartToEnd() async throws {
        let server = try HTTPTranscriptServer(Transcript(fixture: "http/example.transcript", isHTTP: true))
        try await onDedicatedThread {
            let first = try LoopbackSocket.connect(port: server.port, deadline: limit())
            try first.send(Self.put)
            #expect(try first.text(until: "done\r\n") == "HTTP/1.1 201 Created\r\nContent-Length: 6\r\n\r\ndone\r\n")

            try first.send("GET /large HTTP/1.1\r\n\r\n")
            #expect(try first.text(until: "\r\n\r\n").hasPrefix("HTTP/1.1 200 OK\r\nContent-Length: 100005\r\n\r\n"))
            server.proceed()
            _ = try first.text(until: "end\r\n")

            try first.send("GET /broken HTTP/1.1\r\n\r\n")
            #expect(try first.text(until: nil).hasSuffix("only this\r\n"))

            let second = try LoopbackSocket.connect(port: server.port, deadline: limit())
            try second.send("GET /endless HTTP/1.1\r\n\r\n")
            _ = try second.text(until: "\r\n\r\n")
            second.abort()
        }
        try await server.finish()
        #expect(server.connections == 2)
    }

    @Test func aChunkedBodyIsCompared() async throws {
        let script = "C: PUT / HTTP/1.1\nC:\nC: hello world\nS: HTTP/1.1 200 OK\nS:"
        let request = "PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n6\r\nhello \r\n5\r\nworld\r\n0\r\n\r\n"
        #expect(try await failure(script, request) == nil)
    }

    @Test(arguments: [
        ("C: PUT / HTTP/1.1\nC:\nS: x", 1), ("C: GET /a HTTP/1.1\nC:\nS: x", 1),
        ("C: GET / HTTP/1.1\nC: X-Other: 1\nC:\nS: x", 2), ("C: GET / HTTP/1.1\nC: X-Any: 2\nC:\nS: x", 2),
        ("C: GET / HTTP/1.1\nC: no X-Any\nC:\nS: x", 2), ("C: GET / HTTP/1.1\nC:\nC: other\nS: x", 3),
        ("C: GET / HTTP/1.1\nC:\nC: bod\nS: x", 3), ("C: GET / HTTP/1.1\nC:\nC: {bytes 5}\nS: x", 3),
        ("C: GET / HTTP/1.1\nC:\nS: x\nC: GET /2 HTTP/1.1\nC:\nS: y", 4),
    ])
    func aDifferenceFailsWithThePosition(script: String, line: Int) async throws {
        let request = "GET / HTTP/1.1\r\nX-Any: 1\r\nContent-Length: 4\r\n\r\nbody"
        #expect(try await failure(script, request)?.line == line)
    }

    @Test func aRequestAfterTheLastIsUnexpected() async throws {
        let request = "GET / HTTP/1.1\r\n\r\n"
        let found = try await failure("C: GET / HTTP/1.1\nC:\nS: x", request + request)
        #expect(found?.reason == .unexpectedLine(expected: "no more requests", received: "GET / HTTP/1.1"))
    }

    @Test(arguments: ["S: x", "C: GET / HTTP/1.1\nS: x", "C: GET / HTTP/1.1\nC:\nD: x"])
    func aScriptWithoutOrderIsRejected(script: String) throws {
        #expect(throws: Transcript.ParseError.self) {
            _ = try HTTPTranscriptServer(Transcript(name: "inline", text: script, isHTTP: true))
        }
    }

    /// Sends `request` in one piece and then ends the connection.
    private func failure(_ script: String, _ request: String) async throws -> TranscriptFailure? {
        let server = try HTTPTranscriptServer(
            Transcript(name: "inline", text: script, isHTTP: true), timeout: .milliseconds(500))
        try await onDedicatedThread {
            let client = try LoopbackSocket.connect(port: server.port, deadline: limit())
            try client.send(request)
            // Until the server has had its say.
            _ = try? client.read(deadline: .now + .milliseconds(300))
            waitForServer()
        }
        do { try await server.finish() } catch let failure as TranscriptFailure { return failure }
        return nil
    }
}

private func limit() -> ContinuousClock.Instant { .now + .seconds(10) }
private func waitForServer() { Thread.sleep(forTimeInterval: 0.1) }

extension LoopbackSocket {
    fileprivate func send(_ text: String) throws { try write(Array(text.utf8), deadline: limit()) }

    /// Reads up to and including `end`, or to the end of the connection. The bytes in between can be anything.
    fileprivate func text(until end: String?) throws -> String {
        var bytes: [UInt8] = []
        while end.map({ !bytes.suffix($0.utf8.count).elementsEqual($0.utf8) }) ?? true {
            let more = try read(deadline: limit())
            if more.isEmpty { break }
            bytes += more
            if let end, end == "\r\n\r\n", String(decoding: bytes, as: UTF8.self).contains(end) { break }
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
