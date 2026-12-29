import Foundation
import TestSupport
import Testing

@Suite(.tags(.vfs), .timeLimit(.minutes(1)))
struct Transcript_FTP_Harness {
    // MARK: - Replay

    @Test func exampleReplaysFromStartToEnd() async throws {
        struct Session: Sendable {
            var replies: [String] = []
            var passivePort: UInt16 = 0
            var listing = ""
            var file = ""
            var ending: Ending?
        }
        let session = try await play(Transcript(fixture: "ftp/example.transcript")) { control in
            var session = Session()
            func reply() throws { session.replies.append(try control.line()) }
            func command(_ text: String) throws {
                try control.send(text)
                try reply()
            }
            try reply()
            try command("USER demo")
            try command("PASS secret")

            try command("PASV")
            let address = session.replies[3].split { "(,)".contains($0) }.compactMap { UInt16($0) }
            guard address.count == 6 else { throw UnexpectedReply(line: session.replies[3]) }
            session.passivePort = address[4] * 256 + address[5]
            let passive = try LoopbackSocket.connect(port: session.passivePort, deadline: limit())
            try command("LIST")
            session.listing = try passive.rest()
            try reply()

            try command("EPSV")
            let listener = try LoopbackSocket.listen()
            try command("PORT 127,0,0,1,\(listener.port / 256),\(listener.port % 256)")
            try command("RETR hello.txt")
            session.file = try listener.accept(deadline: limit()).rest()
            try reply()

            try command("NOOP")
            try control.send("QUIT")
            session.ending = try control.ending()
            return session
        }
        let port = session.passivePort
        #expect(
            session.replies == [
                "220 Example FTP server ready", "331 Password required", "230 User logged in",
                "227 Entering Passive Mode (127,0,0,1,\(port / 256),\(port % 256))",
                "150 Here comes the directory listing", "226 Transfer complete",
                "229 Entering Extended Passive Mode (|||\(port)|)",
                "200 PORT command successful", "150 Opening data connection", "226 Transfer complete", "200 NOOP ok",
            ])
        #expect(
            session.listing == """
                -rw-r--r--    1 demo     demo            7 Dec 28 09:15 hello.txt\r
                drwxr-xr-x    2 demo     demo         4096 Dec 27 16:02 reports\r

                """)
        #expect(session.file == "hello\r\n")
        #expect(session.ending == .reset)
    }

    @Test func eprtMakesTheServerDial() async throws {
        let transcript = try inline("C: EPRT {client}\nS: 200 OK\nD: hello\nD: close\nS: 226 Done")
        let (reply, file, last) = try await play(transcript) { control in
            let listener = try LoopbackSocket.listen()
            try control.send("EPRT |1|127.0.0.1|\(listener.port)|")
            let reply = try control.line()
            let file = try listener.accept(deadline: limit()).rest()
            return (reply, file, try control.line())
        }
        #expect(reply == "200 OK")
        #expect(file == "hello\r\n")
        #expect(last == "226 Done")
    }

    @Test func passiveReplyCancelsARefusedPort() async throws {
        let transcript = try inline("C: PORT {client}\nS: 500 No\nC: EPSV\nS: {dataport}\nD: hello\nD: close")
        let file = try await play(transcript) { control in
            let unused = try LoopbackSocket.listen()
            try control.send("PORT 127,0,0,1,\(unused.port / 256),\(unused.port % 256)")
            _ = try control.line()
            try control.send("EPSV")
            return try control.connectToAnnouncedPort().rest()
        }
        #expect(file == "hello\r\n")
    }

    /// The client connects before it sends LIST, so a refused LIST leaves a connection that nobody accepted.
    @Test func aRefusedTransferDoesNotDisturbTheNext() async throws {
        let transcript = try inline(
            "S: {dataport}\nC: LIST -a\nS: 500 No\nC: EPSV\nS: {dataport}\nC: LIST\nD: hello\nD: close")
        let listing = try await play(transcript) { control in
            let refused = try control.connectToAnnouncedPort()
            try control.send("LIST -a")
            _ = try control.line()
            refused.close()
            try control.send("EPSV")
            let data = try control.connectToAnnouncedPort()
            try control.send("LIST")
            return try data.rest()
        }
        #expect(listing == "hello\r\n")
    }

    @Test func dataCloseWithoutDataIsAnEmptyTransfer() async throws {
        let transcript = try inline("S: {dataport}\nC: LIST\nD: close\nS: 226 Done")
        let (listing, last) = try await play(transcript) { control in
            let data = try control.connectToAnnouncedPort()
            try control.send("LIST")
            return (try data.rest(), try control.line())
        }
        #expect(listing == "")
        #expect(last == "226 Done")
    }

    @Test func secondControlConnectionIsRefused() async throws {
        let server = try TranscriptServer(inline("S: 220 Ready\nC: QUIT"))
        await #expect(throws: LoopbackSocket.Failure.system(ECONNREFUSED)) {
            try await onDedicatedThread {
                let control = try LoopbackSocket.connect(port: server.port, deadline: limit())
                _ = try control.line()
                defer { try? control.send("QUIT") }
                _ = try LoopbackSocket.connect(port: server.port, deadline: limit())
            }
        }
        try await server.finish()
    }

    // MARK: - Unexpected client lines

    @Test func unexpectedLineFailsWithThePosition() async throws {
        let failure = try await failure(of: inline("# a comment\nS: 220 Ready\nC: USER test\nS: 331 More")) { control in
            _ = try control.line()
            try control.send("SYST")
            _ = try control.ending()  // either kind: both are correct after a failure
        }
        #expect(failure?.transcript == "ftp/inline.transcript")
        #expect(failure?.line == 3)
        #expect(failure?.reason == .unexpectedLine(expected: "USER test", received: "SYST"))
        #expect(failure?.description == #"ftp/inline.transcript:3: expected "USER test", received "SYST""#)
    }

    @Test func bareLineFeedIsUnexpected() async throws {
        let failure = try await failure(of: inline("C: USER test\nS: 331 More")) { control in
            try control.write(Array("USER test\n".utf8), deadline: limit())
            _ = try control.ending()
        }
        #expect(failure?.line == 1)
        #expect(failure?.reason == .unexpectedLine(expected: "USER test", received: #"USER test\u{0A}"#))
    }

    @Test func aLineAfterTheLastStepIsUnexpected() async throws {
        let failure = try await failure(of: inline("C: AUTH TLS\nS: 502 No")) { control in
            try control.send("AUTH TLS")
            _ = try control.line()
            try control.send("USER test")
        }
        #expect(failure?.line == 2)
        #expect(
            failure?.reason
                == .unexpectedLine(expected: "the end of the connection", received: #"USER test\u{0D}\u{0A}"#))
    }

    // MARK: - Fragments, delays and closes

    @Test func fragmentsArriveAsSeparateSends() async throws {
        let transcript = try inline("C: PASS *\nS[fragment=1,delay=10]: 230 User test logged in.")
        let expected = Array("230 User test logged in.\r\n".utf8)
        let (chunks, elapsed) = try await play(transcript) { control in
            let start = ContinuousClock.now
            try control.send("PASS secret")
            var chunks: [[UInt8]] = []
            while chunks.joined().count < expected.count {
                let chunk = try control.read(deadline: limit())
                if chunk.isEmpty { break }
                chunks.append(chunk)
            }
            return (chunks, ContinuousClock.now - start)
        }
        #expect(Array(chunks.joined()) == expected)
        // The only scheduling assumption of this suite: the client thread runs at least once during the 260 ms that
        // the server needs for the reply. How many bytes each read returns is up to the system.
        #expect(chunks.count > 1)
        #expect(elapsed >= .milliseconds(10 * expected.count))
    }

    @Test(arguments: [("abort", Ending.reset), ("close", .orderly)])
    func controlConnectionEndsAsScripted(step: String, expected: Ending) async throws {
        let (ending, elapsed) = try await play(inline("C: QUIT\nS[delay=50]: \(step)")) { control in
            let start = ContinuousClock.now
            try control.send("QUIT")
            return (try control.ending(), ContinuousClock.now - start)
        }
        #expect(ending == expected)
        #expect(elapsed >= .milliseconds(50))
    }

    @Test func dataAbortIsAReset() async throws {
        // The client reads the data line before it sends the NOOP that precedes the abort, so the reset cannot
        // overtake the data.
        let transcript = try inline("S: {dataport}\nC: LIST\nD: hello\nC: NOOP\nD: abort\nS: 426 Aborted")
        let (line, ending, last) = try await play(transcript) { control in
            let data = try control.connectToAnnouncedPort()
            try control.send("LIST")
            let line = try data.line()
            try control.send("NOOP")
            return (line, try data.ending(), try control.line())
        }
        #expect(line == "hello")
        #expect(ending == .reset)
        #expect(last == "426 Aborted")
    }

    // MARK: - Clients that stop

    // In the next two tests the only step waits for the client, or the end does, so a time-out while accepting the control connection
    // and one in the step itself give the same failure, however slow this Mac is.

    @Test(arguments: ["C: USER test", "D: hello", "S: 220 Ready"])  // no line, no data connection, no end
    func silentClientTimesOut(step: String) async throws {
        let server = try TranscriptServer(inline("# a comment\n\(step)"), timeout: .milliseconds(100))
        // Refused if the server has already timed out. Otherwise the connection must stay open until the end.
        let client = try? await onDedicatedThread { try LoopbackSocket.connect(port: server.port, deadline: limit()) }
        let failure = await #expect(throws: TranscriptFailure.self) { try await server.finish() }
        withExtendedLifetime(client) {}
        #expect(failure?.line == 2)
        #expect(failure?.reason == .timedOut)
    }

    @Test func absentClientTimesOut() async throws {
        let server = try TranscriptServer(inline("# a comment\nC: USER test"), timeout: .milliseconds(100))
        let failure = await #expect(throws: TranscriptFailure.self) { try await server.finish() }
        #expect(failure?.line == 2)
        #expect(failure?.reason == .timedOut)
    }

    @Test func clientThatClosesIsReported() async throws {
        let failure = try await failure(of: inline("# a comment\nC: USER test")) { $0.close() }
        #expect(failure?.line == 2)
        #expect(failure?.reason == .closedByClient)
    }

    @Test func refusedDialIsReported() async throws {
        let failure = try await failure(of: inline("C: PORT {client}\nD: hello")) { control in
            // The client's own port: nothing listens there, and no other test can get it in the meantime.
            try control.send("PORT 127,0,0,1,\(control.port / 256),\(control.port % 256)")
            _ = try control.ending()
        }
        #expect(failure?.line == 2)
        #expect(failure?.reason == .socket(ECONNREFUSED))
    }
}

/// The steps of the transcript format that data connections need: `{p1,p2}` and `R:` (testing.md section 4.3).
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_DataSteps {
    // MARK: - {p1,p2}

    @Test func portPlaceholderNamesTheDataPortNextToAForeignAddress() async throws {
        let transcript = try inline("S: 227 Entering Passive Mode (10,0,0,1,{p1,p2})\nD: hello\nD: close")
        let (address, file) = try await play(transcript) { control in
            let address = try control.line().split { "(,)".contains($0) }.dropFirst().map(String.init)
            guard address.count == 6, let high = UInt16(address[4]), let low = UInt16(address[5]) else {
                throw UnexpectedReply(line: address.joined(separator: ","))
            }
            let data = try LoopbackSocket.connect(port: high * 256 + low, deadline: limit())
            return (Array(address[..<4]), try data.rest())
        }
        #expect(address == ["10", "0", "0", "1"])
        #expect(file == "hello\r\n")
    }

    // MARK: - Receiving

    @Test func receivedBytesAreReturnedInOrder() async throws {
        let transcript = try inline("S: {dataport}\nR: 3\nR[fragment=2]: 5\nR: end\nS: {dataport}\nR: 2\nR: end")
        let server = try TranscriptServer(transcript)
        try await onDedicatedThread {
            let control = try LoopbackSocket.connect(port: server.port, deadline: limit())
            for upload in ["abcdefgh", "ij"] {
                let data = try control.connectToAnnouncedPort()
                try data.write(Array(upload.utf8), deadline: limit())
                data.close()
            }
        }
        #expect(try await server.finish() == Array("abcdefghij".utf8))
    }

    @Test func delayedReceiveTakesAtLeastItsDelays() async throws {
        let transcript = try inline("S: {dataport}\nR[delay=20,fragment=4]: 16\nR[delay=10]: end\nS: 226 Done")
        let (elapsed, last) = try await play(transcript) { control in
            let data = try control.connectToAnnouncedPort()
            let start = ContinuousClock.now
            try data.write([UInt8](repeating: 7, count: 16), deadline: limit())
            data.close()
            let last = try control.line()
            return (ContinuousClock.now - start, last)
        }
        #expect(last == "226 Done")
        #expect(elapsed >= .milliseconds(4 * 20 + 10))
    }

    @Test func stepsAfterTheEndOfAnUploadStillRun() async throws {
        let transcript = try inline("S: {dataport}\nR: 5\nR: end\nS[delay=20]: 226 Done\nC: NOOP\nS: 200 OK")
        let replies = try await play(transcript) { control in
            let data = try control.connectToAnnouncedPort()
            try data.write(Array("hello".utf8), deadline: limit())
            data.close()
            let first = try control.line()
            try control.send("NOOP")
            return [first, try control.line()]
        }
        #expect(replies == ["226 Done", "200 OK"])
    }

    @Test func receiveWorksWhenTheServerDials() async throws {
        let server = try TranscriptServer(inline("C: PORT {client}\nS: 200 OK\nR: 5\nR: end\nS: 226 Done"))
        let last = try await onDedicatedThread {
            let control = try LoopbackSocket.connect(port: server.port, deadline: limit())
            let listener = try LoopbackSocket.listen()
            try control.send("PORT 127,0,0,1,\(listener.port / 256),\(listener.port % 256)")
            _ = try control.line()
            let data = try listener.accept(deadline: limit())
            try data.write(Array("hello".utf8), deadline: limit())
            data.close()
            return try control.line()
        }
        #expect(last == "226 Done")
        #expect(try await server.finish() == Array("hello".utf8))
    }

    // MARK: - Clients that do otherwise

    @Test func closingBeforeAllBytesIsReported() async throws {
        let failure = try await failure(of: inline("S: {dataport}\n# a comment\nR: 10\nR: end")) { control in
            let data = try control.connectToAnnouncedPort()
            try data.write(Array("abc".utf8), deadline: limit())
            data.close()
            _ = try? control.read(deadline: limit())
        }
        #expect(failure?.line == 3)
        #expect(failure?.reason == .closedByClient)
    }

    /// The reply in the middle shows that the server has accepted the connection before it is reset.
    @Test(arguments: ["R: 10", "R: end"])
    func aResetIsReported(step: String) async throws {
        let failure = try await failure(of: inline("S: {dataport}\nR: 3\nS: 150 Go on\n\(step)")) { control in
            let data = try control.connectToAnnouncedPort()
            try data.write(Array("abc".utf8), deadline: limit())
            _ = try control.line()
            data.abort()
            _ = try? control.read(deadline: limit())
        }
        #expect(failure?.line == 4)
        #expect(failure?.reason == .closedByClient)
    }

    @Test func sendingMoreThanTheScriptReceivesIsReported() async throws {
        let failure = try await failure(of: inline("S: {dataport}\nR: 5\nR: end")) { control in
            let data = try control.connectToAnnouncedPort()
            try data.write(Array("hello\r\n".utf8), deadline: limit())
            _ = try? control.read(deadline: limit())
            data.close()
        }
        #expect(failure?.line == 3)
        guard case .unexpectedLine(let expected, let received) = failure?.reason else {
            Issue.record("\(String(describing: failure))")
            return
        }
        #expect(expected == "the end of the data connection")
        #expect(!received.contains("\r") && !received.contains("\n"))
    }

    // MARK: - Parsing

    @Test func receiveStepsAreParsedAndMayFollowTheEndOfTheControlConnection() throws {
        let transcript = try inline("S: close\nR[delay=5,fragment=16384]: 4194304\nR[delay=5]: end")
        #expect(transcript.steps.map(\.action) == [.close(.control), .receive(4_194_304), .receiveEnd])
        #expect(transcript.steps[1].delay == .milliseconds(5))
        #expect(transcript.steps[1].fragment == 16384)
    }

    @Test(arguments: ["R: close", "R: abort", "R: ", "R: -1", "R: 5 ", "R: End", "R[fragment=2]: end", "R 5"])
    func otherReceiveTextIsAParseError(line: String) {
        let error = #expect(throws: Transcript.ParseError.self) { try inline("# a comment\n\(line)") }
        #expect(error?.line == 2)
    }

    @Test(arguments: ["R: 1", "R: end"])
    func anHTTPTranscriptHasNoReceiveStep(step: String) {
        let error = #expect(throws: Transcript.ParseError.self) {
            _ = try HTTPTranscriptServer(name: "http/inline.transcript", text: "C: GET / HTTP/1.1\nC: \n\(step)")
        }
        #expect(error?.line == 3)
    }
}

// MARK: - The plain socket client

enum Ending: Sendable { case orderly, reset }

/// Thrown instead of a failed `#require`, which would not find its test from the client's thread.
private struct UnexpectedReply: Error {
    let line: String
}

private func limit() -> ContinuousClock.Instant { .now + .seconds(10) }

private func inline(_ text: String) throws -> Transcript {
    try Transcript(name: "ftp/inline.transcript", text: text)
}

/// Runs `client` against a replay of `transcript`, which must succeed.
private func play<T: Sendable>(
    _ transcript: Transcript, client: @escaping @Sendable (LoopbackSocket) throws -> T
) async throws -> T {
    let server = try TranscriptServer(transcript)
    let result = try await onDedicatedThread {
        try client(LoopbackSocket.connect(port: server.port, deadline: limit()))
    }
    try await server.finish()
    return result
}

/// Runs `client` against a replay of `transcript`, which must fail.
private func failure(
    of transcript: Transcript, client: @escaping @Sendable (LoopbackSocket) throws -> Void
) async throws -> TranscriptFailure? {
    let server = try TranscriptServer(transcript)
    try await onDedicatedThread {
        try client(LoopbackSocket.connect(port: server.port, deadline: limit()))
    }
    return await #expect(throws: TranscriptFailure.self) { try await server.finish() }
}

extension LoopbackSocket {
    fileprivate func send(_ line: String) throws {
        try write(Array("\(line)\r\n".utf8), deadline: limit())
    }

    /// The next line without its CRLF.
    fileprivate func line() throws -> String {
        let bytes = try readLine(deadline: limit())
        guard bytes.suffix(2) == [13, 10] else { throw UnexpectedReply(line: String(decoding: bytes, as: UTF8.self)) }
        return String(decoding: bytes.dropLast(2), as: UTF8.self)
    }

    /// Everything up to an orderly end.
    fileprivate func rest() throws -> String {
        var bytes: [UInt8] = []
        while case let chunk = try read(deadline: limit()), !chunk.isEmpty { bytes += chunk }
        return String(decoding: bytes, as: UTF8.self)
    }

    fileprivate func ending() throws -> Ending {
        do {
            _ = try rest()
            return .orderly
        } catch Failure.reset {
            return .reset
        }
    }

    /// Reads the reply `{dataport}` and connects to that port.
    fileprivate func connectToAnnouncedPort() throws -> LoopbackSocket {
        let line = try line()
        guard let port = UInt16(line) else { throw UnexpectedReply(line: line) }
        return try .connect(port: port, deadline: limit())
    }
}
