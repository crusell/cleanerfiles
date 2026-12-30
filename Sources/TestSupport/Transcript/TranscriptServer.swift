import Diagnostics

/// Why and where a replay stopped.
package struct TranscriptFailure: Error, Equatable, CustomStringConvertible {
    package enum Reason: Sendable, Equatable {
        /// `received` has no CRLF. Other control characters, a bare LF among them, are written as `\u{0A}`.
        case unexpectedLine(expected: String, received: String)
        case timedOut
        case closedByClient
        case socket(Int32)
    }

    package let transcript: String
    package let line: Int
    package let reason: Reason

    package var description: String {
        let text =
            switch reason {
            case .unexpectedLine(let expected, let received): "expected \"\(expected)\", received \"\(received)\""
            case .timedOut: "timed out"
            case .closedByClient: "closed by the client"
            case .socket(let code): "socket error \(code)"
            }
        return "\(transcript):\(line): \(text)"
    }
}

extension TranscriptFailure.Reason {
    init(_ failure: LoopbackSocket.Failure) {
        self =
            switch failure {
            case .timedOut: .timedOut
            case .closed, .reset: .closedByClient
            case .system(let code): .socket(code)
            }
    }
}

extension LoopbackSocket {
    /// Sends `text` and CRLF with the options of `step`. `timeout` limits each piece.
    func send(_ text: String, as step: Transcript.Step, timeout: Duration) throws {
        var rest = Array("\(text)\r\n".utf8)[...]
        while !rest.isEmpty {
            let piece = rest.prefix(step.fragment ?? rest.count)
            rest = rest.dropFirst(piece.count)
            waitOnThisThread(until: .now + step.delay)
            try write(Array(piece), deadline: .now + timeout)
        }
    }
}

/// Replays one transcript to one client on 127.0.0.1.
package final class TranscriptServer: Sendable {
    /// The port of the control connection.
    package let port: UInt16
    private let replay: Task<[UInt8], any Error>

    /// Listens, then starts the replay. `timeout` limits each single wait for the client.
    package init(_ transcript: Transcript, timeout: Duration = .seconds(10)) throws {
        let control = try LoopbackSocket.listen()
        let data = try LoopbackSocket.listen()
        port = control.port
        replay = Task {
            try await onDedicatedThread {
                var replay = Replay(
                    transcript: transcript, timeout: timeout, controlListener: control, dataListener: data)
                try replay.run()
                return replay.received
            }
        }
    }

    /// Suspends until the replay has ended and returns every byte that R steps received, in order.
    /// Throws `TranscriptFailure` if it did not reach the last step.
    @discardableResult package func finish() async throws -> [UInt8] {
        try await replay.value
    }
}

/// The state of one replay. It blocks its thread.
private struct Replay {
    let transcript: Transcript
    let timeout: Duration
    let controlListener: LoopbackSocket
    let dataListener: LoopbackSocket
    var data: LoopbackSocket?
    /// Where the client listens for the next data connection, after PORT or EPRT and until a passive reply.
    var dialPort: UInt16?
    /// What the R steps have received.
    var received: [UInt8] = []

    private var deadline: ContinuousClock.Instant { .now + timeout }

    mutating func run() throws {
        var line = transcript.steps[0].line
        var control: LoopbackSocket?
        defer {
            for socket in [controlListener, dataListener, control, data] { socket?.close() }
        }
        do {
            let connection = try controlListener.accept(deadline: deadline)
            control = connection
            // A second control connection is refused at once.
            controlListener.close()
            for step in transcript.steps {
                line = step.line
                try play(step, control: connection)
            }
            data?.close()
            try expectEnd(of: connection, at: line)
        } catch let failure as LoopbackSocket.Failure {
            throw TranscriptFailure(transcript: transcript.name, line: line, reason: .init(failure))
        }
    }

    private mutating func play(_ step: Transcript.Step, control: LoopbackSocket) throws {
        switch step.action {
        case .expect(let pattern):
            try expect(pattern, at: step.line, from: control)
        case .send(let channel, let text):
            let connection = try connection(channel, control: control)
            let filled = Transcript.fill(text, dataPort: dataListener.port)
            // A passive reply replaces an earlier PORT, EPRT or passive reply, whose transfer the script may have refused.
            if filled != text {
                dialPort = nil
                while let unused = try? dataListener.accept(deadline: .now) { unused.close() }
            }
            try connection.send(filled, as: step, timeout: timeout)
        case .receive(var left):
            let connection = try connection(.data, control: control)
            while left > 0 {
                waitOnThisThread(until: .now + step.delay)
                let bytes = try connection.read(upTo: min(left, step.fragment ?? left), deadline: deadline)
                guard !bytes.isEmpty else { throw LoopbackSocket.Failure.closed }
                received += bytes
                left -= bytes.count
            }
        case .receiveEnd:
            let connection = try connection(.data, control: control)
            waitOnThisThread(until: .now + step.delay)
            // A reset throws. A few bytes are enough for the message.
            let bytes = try connection.read(upTo: 64, deadline: deadline)
            guard bytes.isEmpty else {
                let text = String(decoding: bytes, as: UTF8.self)
                throw unexpected(text, expected: "the end of the data connection", at: step.line)
            }
            connection.close()
            data = nil
        case .close(let channel), .abort(let channel):
            let connection = try connection(channel, control: control)
            waitOnThisThread(until: .now + step.delay)
            if step.action == .close(channel) { connection.close() } else { connection.abort() }
            if channel == .data { data = nil }
        }
    }

    private mutating func expect(_ pattern: String, at line: Int, from control: LoopbackSocket) throws {
        // Compared as bytes: "\r\n" is one `Character`.
        let bytes = try control.readLine(deadline: deadline)
        let isComplete = bytes.suffix(2) == [UInt8(ascii: "\r"), UInt8(ascii: "\n")]
        let text = String(decoding: bytes.dropLast(isComplete ? 2 : 0), as: UTF8.self)
        switch isComplete ? Transcript.match(text, pattern: pattern) : .no {
        case .yes: break
        case .dial(let port): dialPort = port
        case .no:
            throw unexpected(text, expected: pattern, at: line)
        }
    }

    /// After the last step the client must close the connection, unless the script did, and send nothing more.
    private func expectEnd(of control: LoopbackSocket, at line: Int) throws {
        do {
            let bytes = try control.read(deadline: deadline)
            guard !bytes.isEmpty else { return }
            let text = String(decoding: bytes, as: UTF8.self)
            throw unexpected(text, expected: "the end of the connection", at: line)
        } catch LoopbackSocket.Failure.closed, LoopbackSocket.Failure.reset {}
    }

    private func unexpected(_ received: String, expected: String, at line: Int) -> TranscriptFailure {
        TranscriptFailure(
            transcript: transcript.name, line: line,
            reason: .unexpectedLine(expected: expected, received: ServerText.cleaned(received)))
    }

    /// The connection for a step. Opens the data connection if there is none: after PORT or EPRT the server dials.
    private mutating func connection(_ channel: Transcript.Channel, control: LoopbackSocket) throws -> LoopbackSocket {
        guard channel == .data else { return control }
        if let data { return data }
        let connection: LoopbackSocket
        if let port = dialPort {
            dialPort = nil
            connection = try .connect(port: port, deadline: deadline)
        } else {
            connection = try dataListener.accept(deadline: deadline)
        }
        data = connection
        return connection
    }
}
