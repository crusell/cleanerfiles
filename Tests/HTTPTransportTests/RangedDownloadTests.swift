#if !canImport(Darwin)
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import HTTPTransport

    /// Downloads on Linux, in ranges of 8 MiB.
    @Suite(.timeLimit(.minutes(1)))
    struct Transcript_HTTP_RangedDownload {
        private static let first = 8 << 20
        private static let total = first + 15

        private func part(_ start: Int, _ end: Int, total: Int = total, tag: String = "a") -> String {
            "C: GET / HTTP/1.1\nC: Range: bytes=\(start)-\(end - 1)\nC:\nS: HTTP/1.1 206 Partial Content\n"
                + "S: Content-Range: bytes \(start)-\(end - 1)/\(total)\nS: ETag: \(tag)\n"
                + "S: Content-Length: \(end - start)\nS:\nS: {bytes \(end - start)}\n"
        }

        private func download(_ script: HTTPScript, from start: Int? = nil) -> HTTPRequest {
            var request = HTTPRequest(
                "GET", script.url("/"), headers: start.map { ["Range": "bytes=\($0)-"] } ?? [:])
            request.isDownload = true
            return request
        }

        @Test func theRangesLookLikeOneResponse() async throws {
            let script = part(0, Self.first) + part(Self.first, Self.total)
            try await play(script) { transport, script in
                let response = try await transport.send(download(script))
                #expect(response.status == 200)
                #expect(response["Content-Length"] == "\(Self.total)")
                #expect(response["Content-Range"] == nil)
                let data = try await response.data()
                #expect(data.count == Self.total)
                #expect(data.suffix(15) == HTTPTranscriptServer.content(count: 15))
            }
        }

        @Test func aDownloadCanStartLater() async throws {
            try await play(part(5, 5 + Self.first) + part(5 + Self.first, Self.total)) { transport, script in
                let response = try await transport.send(download(script, from: 5))
                #expect(response.status == 206)
                #expect(response["Content-Range"] == "bytes 5-\(Self.total - 1)/\(Self.total)")
                #expect(try await response.data().count == Self.total - 5)
            }
        }

        @Test func aSlowReaderIsNotAheadByMoreThanOneRange() async throws {
            let script = part(0, Self.first, total: 100 << 20)
            try await play(script) { transport, script in
                let body = try await transport.send(download(script)).body
                _ = try await body.read(upTo: 1)
                try await waitUntil { script.server.bytesSent == Self.first }
                // Time for a second request, which the script does not know.
                try await Task.sleep(for: .milliseconds(300))
                await body.close()
                #expect(try await body.read(upTo: 1) == nil)
            }
        }

        @Test func aFileThatChangesFails() async throws {
            let script = part(0, Self.first) + part(Self.first, Self.total, tag: "b")
            try await play(script) { transport, script in
                let response = try await transport.send(download(script))
                await #expect(throws: VFSError.connectionLost) { _ = try await response.data() }
            }
        }

        @Test func anEmptyFileIsEmpty() async throws {
            let range = "C: GET / HTTP/1.1\nC: Range: bytes=0-8388607\nC:\n"
            let script =
                range + "S: HTTP/1.1 416 No Range\nS: Content-Length: 0\nS:\n"
                + "C: GET / HTTP/1.1\nC: no Range\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: 0\nS:"
            try await play(script) { transport, script in
                let response = try await transport.send(download(script))
                #expect(response.status == 200)
                let data = try await response.data()
                #expect(data.isEmpty)
            }
        }

        @Test func aRangeOfUnknownLengthIsNotTheWhole() async throws {
            let script =
                "C: GET / HTTP/1.1\nC: Range: *\nC:\nS: HTTP/1.1 206 Partial Content\n"
                + "S: Content-Range: bytes 0-3/*\nS: Content-Length: {length}\nS:\nS: ab\n"
                + "C: GET / HTTP/1.1\nC: no Range\n" + okReply
            try await play(script) { transport, script in
                let text = try await transport.send(download(script)).text()
                #expect(text == "done\r\n")
            }
        }

        @Test func aServerWithoutRangesSendsAll() async throws {
            let script = "C: GET / HTTP/1.1\nC:\nS: HTTP/1.1 200 OK\nS: Content-Length: 6\nS:\nS: done"
            try await play(script) { transport, script in
                let text = try await transport.send(download(script)).text()
                #expect(text == "done\r\n")
            }
        }
    }
#endif
