import NIOCore
import TestSupport
import Testing
import VFS

@testable import FTPBackend

private let retrieve = CommandLine("RETR a")

/// Each transcript also proves that the client sends nothing else.
@Suite(.tags(.ftp), .timeLimit(.minutes(1)))
struct Transcript_FTP_TransferReplies {
    // MARK: - Without NOOP

    @Test func aTransferHasAPreliminaryAndAFinalReply() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            S[delay=50]: 226 Done
            """
        ) { connection in
            let (first, last) = try await connection.start(retrieve)
            #expect(first == reply(150, "Opening"))
            #expect(try await last.get() == reply(226, "Done"))
        }
    }

    @Test func bothRepliesMayArriveInOnePacket() async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        let server = Task {
            try await onDedicatedThread {
                let deadline = ContinuousClock.now + .seconds(10)
                let socket = try listener.accept(deadline: deadline)
                defer { socket.close() }
                try socket.write(Array("220 Ready\r\n".utf8), deadline: deadline)
                _ = try socket.readLine(deadline: deadline)
                try socket.write(Array("150 Opening\r\n226 Done\r\n".utf8), deadline: deadline)
                _ = try? socket.read(deadline: deadline)
            }
        }
        let connection = ControlConnection()
        try await connection.open(host: "127.0.0.1", port: listener.port)
        _ = try await connection.reply()
        let (first, last) = try await connection.start(retrieve)
        #expect(first.code == 150)
        #expect(try await last.get().code == 226)
        connection.end(.connectionLost)
        try await server.value
    }

    @Test(arguments: [(550, "No such file"), (226, "Empty")])
    func withoutAPreliminaryReplyBothAreTheFinalOne(code: Int, text: String) async throws {
        try await play("C: RETR a\nS: \(code) \(text)") { connection in
            let (first, last) = try await connection.start(retrieve)
            #expect(first == reply(code, text))
            #expect(try await last.get() == first)
        }
    }

    @Test func onlyTheFirstPreliminaryReplyCounts() async throws {
        try await play(
            """
            C: RETR a
            S: 150-Opening
            S:  the data connection
            S: 150 now
            S: 125 Again
            S: 226 Done
            C: PWD
            S: 257 "/"
            """
        ) { connection in
            let (first, last) = try await connection.start(retrieve)
            #expect(first == reply(150, "Opening", " the data connection", "now"))
            #expect(try await last.get().code == 226)
            #expect(try await connection.send(CommandLine("PWD")).code == 257)
        }
    }

    // MARK: - NOOP during a transfer

    /// The last reply of each is the transfer's.
    @Test(arguments: [
        ["200 Zzz", "226 Done"],
        ["200 Zzz", "250 Done"],
        ["220 Zzz", "426 Aborted"],
        ["500 Unknown command", "226 Done"],
        ["503 Not now", "451 Disk error"],
        ["200 Zzz", "550 Failed"],
    ])
    func aNOOPIsAnsweredBeforeTheTransferEnds(replies: [String]) async throws {
        let script = "C: RETR a\nS: 150 Opening\nC: NOOP\n" + replies.map { "S: \($0)" }.joined(separator: "\n")
        try await play(script + "\nC: PWD\nS: 257 \"/\"") { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            #expect(try await "\(last.get().code)" == replies[1].prefix(3))
            #expect(try await connection.send(CommandLine("PWD")).code == 257)
        }
    }

    /// The code of the late answer does not matter.
    @Test(arguments: ["226 Done", "426 Aborted"], ["200 Zzz", "500 Unknown command", "226 Zzz"])
    func aNOOPIsAnsweredAfterTheTransfer(end: String, answer: String) async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            S: \(end)
            C: TYPE I
            S: \(answer)
            S: 200 Binary
            """
        ) { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            #expect(try await "\(last.get().code)" == end.prefix(3))
            #expect(try await connection.send(CommandLine("TYPE I")) == reply(200, "Binary"))
        }
    }

    @Test func aLateAnswerDoesNotCountForTheNextTransfer() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            S: 226 Done
            C: RETR a
            S: 200 Zzz
            S: 150 Second
            S: 426 Aborted
            """
        ) { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            #expect(try await last.get().code == 226)
            let second = try await connection.start(retrieve)
            #expect(second.first == reply(150, "Second"))
            #expect(try await second.last.get().code == 426)
        }
    }

    /// The session is lost, but no reply counts for the wrong command.
    @Test func aNOOPThatIsNeverAnsweredMakesTheNextCommandTimeOut() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            S: 226 Done
            C: RETR a
            S: 150 Second
            S: 226 Done
            """
        ) { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            #expect(try await last.get().code == 226)
            await #expect(throws: VFSError.timedOut) {
                try await connection.limited(to: .milliseconds(300), by: ContinuousClock()) {
                    _ = try await connection.start(retrieve)
                }
            }
        }
    }

    /// `503` was the end of the transfer, but it was taken for the answer to `NOOP`.
    @Test func aReplyThatWasCreditedWronglyIsNeverASuccess() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            S: 503 Failed
            S: 200 Zzz
            """
        ) { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            let error = await #expect(throws: VFSError.self) { _ = try await last.get() }
            guard case .protocolViolation = error else {
                Issue.record("\(String(describing: error))")
                return
            }
        }
    }

    @Test func atMostTwoNOOPsAreUnanswered() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            C: NOOP
            S[delay=100]: 200 Zzz
            S: 226 Done
            C: PWD
            S: 200 Zzz
            S: 257 "/"
            """
        ) { connection in
            let (_, last) = try await connection.start(retrieve)
            for _ in 0..<4 { connection.sendKeepAlive() }
            #expect(try await last.get().code == 226)
            #expect(try await connection.send(CommandLine("PWD")).code == 257)
        }
    }

    @Test func withoutATransferNoNOOPIsSent() async throws {
        try await play(
            """
            C: PWD
            S: 257 "/"
            C: RETR a
            S: 550 No such file
            C: RETR a
            S: 150 Opening
            S: 226 Done
            C: PWD
            S: 257 "/"
            """
        ) { connection in
            connection.sendKeepAlive()
            _ = try await connection.send(CommandLine("PWD"))
            connection.sendKeepAlive()
            _ = try await connection.start(retrieve)
            connection.sendKeepAlive()
            _ = try await connection.start(retrieve).last.get()
            connection.sendKeepAlive()
            _ = try await connection.send(CommandLine("PWD"))
        }
    }

    // MARK: - The end of the connection

    @Test func a421DuringATransferLosesTheConnection() async throws {
        try await play(
            """
            C: RETR a
            S: 150 Opening
            C: NOOP
            S: 421 Closing
            """
        ) { connection in
            connection.loggedIn()
            let (_, last) = try await connection.start(retrieve)
            connection.sendKeepAlive()
            await #expect(throws: VFSError.connectionLost) { _ = try await last.get() }
            await #expect(throws: VFSError.connectionLost) { _ = try await connection.start(retrieve) }
            await #expect(throws: VFSError.connectionLost) { _ = try await connection.addresses() }
        }
    }

    @Test func theEndFailsTheWaitForTheFirstReply() async throws {
        try await play("C: RETR a") { connection in
            await #expect(throws: VFSError.timedOut) {
                try await connection.limited(to: .milliseconds(200), by: ContinuousClock()) {
                    _ = try await connection.start(retrieve)
                }
            }
        }
    }

    @Test func theEndFailsTheWaitForTheFinalReply() async throws {
        try await play("C: RETR a\nS: 150 Opening") { connection in
            let (_, last) = try await connection.start(retrieve)
            connection.end(.timedOut)
            await #expect(throws: VFSError.timedOut) { _ = try await last.get() }
        }
    }

    @Test func addressesAreThoseOfTheSocket() async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: "S: 220 Ready"))
        let connection = ControlConnection()
        try await connection.open(host: "127.0.0.1", port: server.port)
        let (local, peer) = try await connection.addresses()
        #expect(local.ipAddress == "127.0.0.1")
        #expect(peer.ipAddress == "127.0.0.1")
        #expect(peer.port == Int(server.port))
        #expect(local.port != peer.port)
        connection.end(.connectionLost)
        try await server.finish()
    }

    // MARK: - Helpers

    /// Runs `body` after the greeting.
    private func play(_ script: String, _ body: (ControlConnection) async throws -> Void) async throws {
        let server = try TranscriptServer(Transcript(name: "inline", text: "S: 220 Ready\n" + script))
        let connection = ControlConnection()
        do {
            try await connection.open(host: "127.0.0.1", port: server.port)
            _ = try await connection.reply()
            try await body(connection)
        } catch {
            Issue.record(error)
        }
        connection.end(.connectionLost)
        try await server.finish()
    }

    private func reply(_ code: Int, _ lines: String...) -> Reply {
        Reply(code: code, lines: lines.map { Array($0.utf8) })
    }
}
