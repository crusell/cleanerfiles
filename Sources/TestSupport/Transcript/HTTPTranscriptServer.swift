import Diagnostics
import Dispatch
import Synchronization

/// Replays a transcript of HTTP requests and responses on 127.0.0.1. Fixtures/transcripts/http/example.transcript
/// documents the format. The client may open several connections: each request takes the next exchange of the script,
/// whichever connection it comes on.
package final class HTTPTranscriptServer: Sendable {
    /// One request and what the server does then.
    fileprivate struct Exchange {
        let line: Int
        let request: String
        var headers: [Transcript.Step] = []
        var steps: [Transcript.Step] = []  // after the head of the request
    }

    fileprivate struct State {
        var waiting: ArraySlice<Exchange>
        var playing = 0
        var failure: TranscriptFailure?
        var end: ContinuousClock.Instant?  // set by finish
        var bodyBytesReceived = 0
        var bytesSent = 0
        var connections = 0
    }

    package let port: UInt16
    private let name: String
    private let timeout: Duration
    fileprivate let state: Mutex<State>
    private let gate = DispatchSemaphore(value: 0)
    private let replay = Mutex<Task<Void, any Error>?>(nil)

    /// Listens, then serves until `finish`. `timeout` limits each single wait for the client.
    package init(_ transcript: Transcript, timeout: Duration = .seconds(10)) throws {
        let listener = try LoopbackSocket.listen()
        port = listener.port
        name = transcript.name
        self.timeout = timeout
        state = Mutex(State(waiting: try Self.exchanges(transcript)[...]))
        replay.withLock { $0 = Task { try await serve(listener) } }
    }

    /// Bytes of request bodies that were read from the sockets, the lines of a chunked body included.
    package var bodyBytesReceived: Int { state.withLock { $0.bodyBytesReceived } }
    /// Bytes of `{bytes N}` that the sockets have taken.
    package var bytesSent: Int { state.withLock { $0.bytesSent } }
    package var connections: Int { state.withLock { $0.connections } }

    /// Lets one `S: wait` step go on, now or later.
    package func proceed() { gate.signal() }

    /// Suspends until every exchange has been played. Throws `TranscriptFailure` if one was not, or if the client has
    /// sent something else.
    package func finish() async throws {
        state.withLock { $0.end = .now + timeout }
        try await replay.withLock { $0 }?.value
        if let failure = state.withLock({ $0.failure }) { throw failure }
    }

    private func serve(_ listener: LoopbackSocket) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            defer { listener.close() }
            while !isOver {
                let connection = try await onDedicatedThread {
                    try Self.unlessLate { try listener.accept(deadline: .now + .milliseconds(20)) }
                }
                guard let connection else { continue }
                state.withLock { $0.connections += 1 }
                group.addTask { try await onDedicatedThread { self.serve(connection: connection) } }
            }
        }
    }

    private var isOver: Bool {
        state.withLock { state in
            if state.failure != nil { return true }
            guard let end = state.end, state.playing == 0 else { return false }
            guard let next = state.waiting.first else { return true }
            guard ContinuousClock.now >= end else { return false }
            state.failure = TranscriptFailure(transcript: name, line: next.line, reason: .timedOut)
            return true
        }
    }

    private static func unlessLate<T>(_ body: () throws -> T) throws -> T? {
        do { return try body() } catch LoopbackSocket.Failure.timedOut { return nil }
    }

    // MARK: - One connection

    private func serve(connection: LoopbackSocket) {
        defer { connection.close() }
        while !isOver {
            // An idle connection is no failure, and the client may close it.
            let line: [UInt8]?
            do {
                line = try Self.unlessLate { try connection.readLine(deadline: .now + .milliseconds(20)) }
            } catch { return }
            guard let line else { continue }
            let request = Self.text(line)
            let exchange = state.withLock { state -> Exchange? in
                if state.waiting.isEmpty { return nil }
                state.playing += 1
                return state.waiting.removeFirst()
            }
            guard let exchange else {
                return fail(0, .unexpectedLine(expected: "no more requests", received: request))
            }
            var replay = HTTPReplay(
                server: self, connection: connection, timeout: timeout, gate: gate, line: exchange.line)
            let goesOn: Bool
            do {
                goesOn = try replay.play(exchange, request: request)
            } catch let reason as TranscriptFailure.Reason {
                return fail(replay.line, reason)
            } catch LoopbackSocket.Failure.timedOut {
                return fail(replay.line, .timedOut)
            } catch LoopbackSocket.Failure.system(let code) {
                return fail(replay.line, .socket(code))
            } catch {
                return fail(replay.line, .closedByClient)
            }
            state.withLock { $0.playing -= 1 }
            if !goesOn { return }
        }
    }

    private func fail(_ line: Int, _ reason: TranscriptFailure.Reason) {
        state.withLock { state in
            if state.failure == nil {
                state.failure = TranscriptFailure(transcript: name, line: line, reason: reason)
            }
        }
    }

    fileprivate static func text(_ line: [UInt8]) -> String {
        String(decoding: line.suffix(2) == [13, 10] ? line.dropLast(2) : line[...], as: UTF8.self)
    }

    // MARK: - Script

    /// A request begins with its first `C:` line after an answer, and its head ends with an empty `C:` line.
    private static func exchanges(_ transcript: Transcript) throws -> [Exchange] {
        func invalid(_ step: Transcript.Step, _ reason: String) -> Transcript.ParseError {
            Transcript.ParseError(transcript: transcript.name, line: step.line, reason: reason)
        }
        var exchanges: [Exchange] = []
        var isInHead = false
        var hasAnswer = true
        for step in transcript.steps {
            switch step.action {
            case .expect(let text) where hasAnswer && text != "close":
                exchanges.append(Exchange(line: step.line, request: text))
                isInHead = true
                hasAnswer = false
            case .expect(""): isInHead = false
            case .expect where isInHead: exchanges[exchanges.count - 1].headers.append(step)
            case .send(.data, _), .close(.data), .abort(.data): throw invalid(step, "D in an HTTP transcript")
            default:
                guard !isInHead, !exchanges.isEmpty else { throw invalid(step, "no empty C line after the request") }
                exchanges[exchanges.count - 1].steps.append(step)
                if case .expect = step.action { break }
                hasAnswer = true
            }
        }
        return exchanges
    }
}

extension TranscriptFailure.Reason: Error {}

/// The state of one exchange. It blocks its thread.
private struct HTTPReplay {
    let server: HTTPTranscriptServer
    let connection: LoopbackSocket
    let timeout: Duration
    let gate: DispatchSemaphore
    var line: Int

    private var length: Int?  // of the request body
    private var isChunked = false
    private var unread: [UInt8] = []  // received, but not yet part of a step
    private var hasReadBody = false

    init(
        server: HTTPTranscriptServer, connection: LoopbackSocket, timeout: Duration, gate: DispatchSemaphore, line: Int
    ) {
        self.server = server
        self.connection = connection
        self.timeout = timeout
        self.gate = gate
        self.line = line
    }

    private var deadline: ContinuousClock.Instant { .now + timeout }

    /// Returns whether the connection can take another request.
    mutating func play(_ exchange: HTTPTranscriptServer.Exchange, request: String) throws -> Bool {
        guard Transcript.match(request, pattern: exchange.request) == .yes else {
            throw unexpected(request, expected: exchange.request)
        }
        try checkHead(exchange.headers)
        let steps = exchange.steps
        let expected = steps.prefix { if case .expect(let text) = $0.action { text != "close" } else { false } }
        if case .expect(let text)? = expected.first?.action, let count = Self.byteCount(text) {
            line = expected[0].line
            try readPart(count)
        } else {
            let body = String(decoding: try readBody(), as: UTF8.self)
            let lines = expected.compactMap { if case .expect(let text) = $0.action { text } else { nil } }
            if let first = expected.first {
                line = first.line
                let text = lines.joined(separator: "\n")
                guard body.utf8.elementsEqual(text.utf8) else { throw unexpected(body, expected: text) }
            }
        }
        for (index, step) in steps.enumerated().dropFirst(expected.count) {
            line = step.line
            switch step.action {
            case .expect: return try expectClose()
            case .send(_, "wait"):
                guard gate.wait(timeout: .now() + .milliseconds(Int(timeout.components.seconds * 1000))) == .success
                else { throw TranscriptFailure.Reason.timedOut }
            case .send(_, let text):
                if let count = Self.byteCount(text) {
                    guard try sendBytes(count) else {
                        // The client has gone in the middle, which is right if the script says so.
                        guard steps.dropFirst(index + 1).first?.action == .expect("close") else {
                            throw TranscriptFailure.Reason.closedByClient
                        }
                        return false
                    }
                } else {
                    try send(text.replacing("{length}", with: "\(Self.length(of: steps[index...]))"), step)
                }
            case .close, .abort:
                waitOnThisThread(until: .now + step.delay)
                if case .abort = step.action { connection.abort() }
                return false
            }
        }
        return hasReadBody
    }

    // MARK: - Request

    private mutating func checkHead(_ expected: [Transcript.Step]) throws {
        var headers: [(name: String, value: String)] = []
        while true {
            let text = HTTPTranscriptServer.text(try connection.readLine(deadline: deadline))
            if text.isEmpty { break }
            headers.append(Self.header(text))
        }
        length = headers.first { $0.name == "content-length" }.flatMap { Int($0.value) }
        isChunked = headers.contains { $0.name == "transfer-encoding" && $0.value.lowercased() == "chunked" }
        for step in expected {
            guard case .expect(let text) = step.action else { continue }
            line = step.line
            if text.hasPrefix("no ") {
                if let found = headers.first(where: { $0.name == text.dropFirst(3).lowercased() }) {
                    throw unexpected("\(found.name): \(found.value)", expected: text)
                }
                continue
            }
            let (name, pattern) = Self.header(text)
            let values = headers.filter { $0.name == name }.map(\.value)
            guard values.count == 1, Transcript.match(values[0], pattern: pattern) == .yes else {
                throw unexpected(values.joined(separator: ", "), expected: text)
            }
        }
    }

    private static func header(_ line: String) -> (name: String, value: String) {
        let parts = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let value = parts.count == 2 ? parts[1].drop { $0 == " " } : ""
        return (parts[0].lowercased(), String(value))
    }

    /// Reads the whole body, without the lines of the chunks.
    private mutating func readBody() throws -> [UInt8] {
        hasReadBody = true
        guard isChunked else {
            var body: [UInt8] = []
            while let length, body.count < length { body += try receive(upTo: length - body.count) }
            return body
        }
        var body: [UInt8] = []
        while true {
            let size = try chunkLine()
            guard let count = Int(size, radix: 16) else { throw unexpected(size, expected: "the size of a chunk") }
            var rest = count
            while rest > 0 {
                let part = try receive(upTo: rest)
                body += part
                rest -= part.count
            }
            // After the data of a chunk, or in place of the trailer.
            _ = try chunkLine()
            if count == 0 { return body }
        }
    }

    private mutating func chunkLine() throws -> String {
        while true {
            if let end = unread.firstIndex(of: 10) {
                defer { unread.removeSubrange(...end) }
                return HTTPTranscriptServer.text(Array(unread[...end]))
            }
            unread += try read()
        }
    }

    /// Reads `count` bytes of the body as they come, and nothing after them.
    private mutating func readPart(_ count: Int) throws {
        var rest = count
        while rest > 0 { rest -= try receive(upTo: rest).count }
    }

    private mutating func receive(upTo count: Int) throws -> [UInt8] {
        if unread.isEmpty { unread = try read() }
        defer { unread.removeFirst(min(count, unread.count)) }
        return Array(unread.prefix(count))
    }

    private func read() throws -> [UInt8] {
        let bytes = try connection.read(deadline: deadline)
        guard !bytes.isEmpty else { throw LoopbackSocket.Failure.closed }
        server.state.withLock { $0.bodyBytesReceived += bytes.count }
        return bytes
    }

    /// Skips what the client still sends. Returns false: the connection is over.
    private func expectClose() throws -> Bool {
        let end = deadline
        do {
            while try !connection.read(deadline: end).isEmpty {
                if ContinuousClock.now >= end { throw TranscriptFailure.Reason.timedOut }
            }
        } catch LoopbackSocket.Failure.reset {}
        return false
    }

    // MARK: - Response

    /// The bytes after the empty line that ends this head: each line with its CRLF.
    private static func length(of steps: ArraySlice<Transcript.Step>) -> Int {
        let body = steps.drop { $0.action != .send(.control, "") }.dropFirst()
        return body.reduce(0) { sum, step in
            guard case .send(_, let text) = step.action, text != "wait" else { return sum }
            return sum + (byteCount(text) ?? text.utf8.count + 2)
        }
    }

    private func send(_ text: String, _ step: Transcript.Step) throws {
        var rest = Array("\(text)\r\n".utf8)[...]
        while !rest.isEmpty {
            let piece = rest.prefix(step.fragment ?? rest.count)
            rest = rest.dropFirst(piece.count)
            waitOnThisThread(until: .now + step.delay)
            try connection.write(Array(piece), deadline: deadline)
        }
    }

    /// Returns false if the client closed the connection first.
    private func sendBytes(_ count: Int) throws -> Bool {
        var sent = 0
        while sent < count {
            let piece = HTTPTranscriptServer.pattern(from: sent, count: min(count - sent, 16 << 10))
            do {
                try connection.write(piece, deadline: deadline)
            } catch LoopbackSocket.Failure.reset {
                return false
            }
            sent += piece.count
            server.state.withLock { $0.bytesSent += piece.count }
        }
        return true
    }

    /// N in `{bytes N}`.
    private static func byteCount(_ text: String) -> Int? {
        guard text.hasPrefix("{bytes "), text.hasSuffix("}") else { return nil }
        return Int(text.dropFirst(7).dropLast())
    }

    private func unexpected(_ received: String, expected: String) -> TranscriptFailure.Reason {
        .unexpectedLine(expected: expected, received: ServerText.cleaned(received))
    }
}

extension HTTPTranscriptServer {
    /// What `{bytes N}` sends, from `offset` on. No stretch of it repeats soon, so bytes in the wrong place are seen.
    package static func pattern(from offset: Int, count: Int) -> [UInt8] {
        (offset..<offset + count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 8 &+ $0 >> 16) }
    }
}
