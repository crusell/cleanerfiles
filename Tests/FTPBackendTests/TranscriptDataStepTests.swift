import TestSupport
import Testing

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
        return String(decoding: bytes.dropLast(2), as: UTF8.self)
    }

    /// Everything up to an orderly end.
    fileprivate func rest() throws -> String {
        var bytes: [UInt8] = []
        while case let chunk = try read(deadline: limit()), !chunk.isEmpty { bytes += chunk }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Reads the reply `{dataport}` and connects to that port.
    fileprivate func connectToAnnouncedPort() throws -> LoopbackSocket {
        let line = try line()
        guard let port = UInt16(line) else { throw UnexpectedReply(line: line) }
        return try .connect(port: port, deadline: limit())
    }
}
