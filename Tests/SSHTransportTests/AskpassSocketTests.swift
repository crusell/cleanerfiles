import Diagnostics
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// The engine's end of the askpass channel, asked by the built `cfm-askpass` and by hand-made clients.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Security_AskpassSocket {
    // MARK: The tool and the server together

    @Test func theAnswerIsPrintedWithANewline() async throws {
        try await withServer(answer: "s3cret ü") { server, _ async throws in
            let run = try await askpass("anna@example.org's password: ", server)
            #expect(run == ToolRun(status: 0, output: Data("s3cret ü\n".utf8)))
        }
    }

    @Test(arguments: [nil, "confirm", ""])
    func promptAndHintArriveUnchanged(hint: String?) async throws {
        // Not UTF-8, a newline, and NFD, which must not become NFC. A shell passes the bytes; `Process` cannot.
        let text = Data([0x50, 0xFF, 0xFE, 0x0A, 0x61, 0xCC, 0x88, 0x80, 0x3A, 0x20])
        try await withServer(answer: "x") { server, prompts async throws in
            var environment = environment(server)
            environment["SSH_ASKPASS_PROMPT"] = hint
            let script = #"exec "$0" "$(printf '\120\377\376\012\141\314\210\200\072\040')""#
            let run = try await tool(["-c", script, askpassTool.path], environment, program: URL(filePath: "/bin/sh"))
            #expect(run.status == 0)
            #expect(prompts.values == [AskpassPrompt(text: text, hint: hint.map { Data($0.utf8) })])
        }
    }

    @Test func aRefusalPrintsNothing() async throws {
        try await withServer(answer: nil) { server, prompts async throws in
            #expect(try await askpass("password: ", server) == .refused)
            #expect(prompts.values.count == 1)
        }
    }

    @Test func anEmptyAnswerIsAnAnswer() async throws {
        try await withServer(answer: "") { server, _ async throws in
            #expect(try await askpass("password: ", server) == ToolRun(status: 0, output: Data("\n".utf8)))
        }
    }

    @Test func byHandTheToolPrintsNothingAndFails() async throws {
        #expect(try await tool(["password: "], [:]) == .refused)
        #expect(try await tool([], [:]) == .refused)
        try await withServer(answer: "s3cret") { server, prompts async throws in
            #expect(try await tool([], environment(server)) == .refused)
            for name in ["CFM_ASKPASS_SOCKET", "CFM_ASKPASS_TOKEN"] {
                var environment = environment(server)
                environment[name] = nil
                #expect(try await tool(["password: "], environment) == .refused, "\(name)")
            }
            #expect(prompts.values.isEmpty)
        }
    }

    @Test func severalQuestionsOfOneAttemptAreAnswered() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            for prompt in ["password: ", "code: "] { #expect(try await askpass(prompt, server).status == 0) }
            #expect(prompts.values.map(\.text) == [Data("password: ".utf8), Data("code: ".utf8)])
        }
    }

    // MARK: Refusals

    @Test func aWrongTokenIsRefused() async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            let last = server.token.last == "0" ? "1" : "0"
            for token in ["", "0", String(server.token.dropLast()), server.token.dropLast() + last, server.token + "0"]
            {
                var environment = environment(server)
                environment["CFM_ASKPASS_TOKEN"] = token
                #expect(try await tool(["password: "], environment) == .refused, "\(token.count) characters")
            }
            #expect(prompts.values.isEmpty)
            #expect(try await askpass("password: ", server).status == 0)
        }
    }

    @Test func aTokenWithOneWrongDigitIsRefusedWhereverItIs() async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            for index in server.token.utf8.indices {
                var token = Array(server.token.utf8)
                token[index.utf16Offset(in: server.token)] ^= 1
                let client = try Client(server)
                defer { client.close() }
                client.ask(String(decoding: token, as: UTF8.self))
                #expect(await client.reply() == nil)
            }
            #expect(prompts.values.isEmpty)
        }
    }

    @Test func aTokenIsForOneAttemptOnly() async throws {
        try await withServer(answer: "x") { first, _ async throws in
            try await withServer(answer: "s3cret") { second, prompts async throws in
                #expect(first.token != second.token)
                #expect(first.socketPath != second.socketPath)
                var environment = environment(second)
                environment["CFM_ASKPASS_TOKEN"] = first.token
                #expect(try await tool(["password: "], environment) == .refused)

                second.close()
                #expect(try await askpass("password: ", second) == .refused)
                #expect(prompts.values.isEmpty)
            }
        }
    }

    @Test func aProgramThatFailsThePeerCheckIsRefused() async throws {
        #if os(macOS)
            // The built tool has no signature of a team, so a check that works refuses it, whatever team is asked for.
            for check in [
                AskpassPeerCheck(team: nil), AskpassPeerCheck(team: "W6GD3S4634"), AskpassPeerCheck(team: "\""),
            ] {
                try await withServer(answer: "s3cret", peerCheck: check) { server, prompts async throws in
                    #expect(try await askpass("password: ", server) == .refused)
                    #expect(prompts.values.isEmpty)
                }
            }
        #endif
    }

    @Test(
        arguments: [
            [0, 0, 0, 0], [0, 0, 0, 1, 0x61], [0xFF, 0xFF, 0xFF, 0xFF], [0, 0, 0, 9, 0x61],
        ] as [[UInt8]])
    func aMalformedRequestIsRefused(bytes: [UInt8]) async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            let client = try Client(server)
            defer { client.close() }
            client.write(Data(bytes))
            shutdown(client.socket.descriptor, Int32(SHUT_WR))
            #expect(await client.reply() == nil)
            #expect(prompts.values.isEmpty)
        }
    }

    /// The first is right, to show that the others are refused for their form.
    @Test(arguments: [("\0a\0b", true), ("", false), ("\0a\0b\0c", false)])
    func theTokenAloneIsNotEnough(rest: String, isAnswered: Bool) async throws {
        try await withServer(answer: "x") { server, _ async throws in
            let client = try Client(server)
            defer { client.close() }
            _ = Data((server.token + rest).utf8).withUnsafeBytes(client.socket.send)
            #expect(await client.reply() == (isAnswered ? Data("x".utf8) : nil))
        }
    }

    // MARK: Limits

    @Test func aRequestOfTheLongestSizeIsAnsweredAndALongerOneIsNot() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            let longest = AskpassWire.longestRequest - server.token.utf8.count - 1
            #expect(try await askpass(String(repeating: "a", count: longest), server).status == 0)
            #expect(try await askpass(String(repeating: "a", count: longest + 1), server) == .refused)
            #expect(prompts.values.map(\.text.count) == [longest])
        }
    }

    @Test(arguments: [(4_096, true), (4_097, false)])
    func anAnswerIsAtMost4KiB(length: Int, isPrinted: Bool) async throws {
        let answer = String(repeating: "a", count: length)
        try await withServer(answer: answer) { server, _ async throws in
            let run = try await askpass("password: ", server)
            #expect(run == (isPrinted ? ToolRun(status: 0, output: Data((answer + "\n").utf8)) : .refused))
        }
    }

    // MARK: Socket

    @Test func theSocketIsPrivateAndItsPathIsShort() async throws {
        try await withServer(answer: nil) { server, _ async throws in
            var status = stat()
            #expect(lstat(server.socketPath, &status) == 0)
            #expect(status.st_mode == S_IFSOCK | 0o600)
            #expect(URL(filePath: server.socketPath).lastPathComponent.utf8.count == 16)
            #expect(server.token.wholeMatch(of: /[0-9a-f]{64}/) != nil)
        }
    }

    @Test func aPathThatIsTooLongIsRefused() throws {
        let folder = try Folder()
        // 17 more bytes for the name, and one for the NUL at the end.
        let room = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 18 - folder.path.utf8.count
        for (length, works) in [(room, true), (room + 1, false)] {
            let directory = folder.path + "/" + String(repeating: "d", count: length - 1)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            let server = Result { try AskpassServer(runtimeDirectory: directory, peerCheck: .none) { _ in nil } }
            if works {
                let path = try server.get().socketPath
                #expect(path.utf8.count < 104 || MemoryLayout.size(ofValue: sockaddr_un().sun_path) > 104)
            } else {
                #expect(throws: VFSError.self) { try server.get() }
            }
        }
    }

    @Test func aMissingRuntimeDirectoryIsAnError() {
        #expect(throws: VFSError.other(domain: "POSIX", code: Int(ENOENT), message: "No such file or directory")) {
            try AskpassServer(runtimeDirectory: "/nonexistent", peerCheck: .none) { _ in nil }
        }
    }

    // MARK: Ends

    @Test func theSecretIsErasedWhenTheAnswerIsSent() async throws {
        let erased = Recorder<[UInt8]>()
        let folder = try Folder()
        let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: .none) { _ in
            Secret(bytes: Array("s3cret".utf8)) { erased.append(Array($0)) }
        }
        defer { server.close() }
        let client = try Client(server)
        defer { client.close() }
        client.ask(server.token)
        #expect(await client.reply() == Data("s3cret".utf8))
        // The server ends the connection only after it has released the secret.
        #expect(await client.isAtEnd())
        #expect(erased.values == [Array(repeating: 0, count: 6)])
    }

    @Test(arguments: [false, true])
    func theQuestionIsCancelledWhenNobodyWaits(byClosing: Bool) async throws {
        let (events, continuation) = AsyncStream.makeStream(of: String.self)
        let folder = try Folder()
        let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: .none) { _ in
            continuation.yield("asked")
            try? await Task.sleep(for: .seconds(600))
            continuation.yield(Task.isCancelled ? "cancelled" : "slept")
            return Secret(bytes: Array("s3cret".utf8))
        }
        defer { server.close() }
        let client = try Client(server)
        client.ask(server.token)
        var iterator = events.makeAsyncIterator()
        #expect(await iterator.next() == "asked")
        if byClosing {
            server.close()
            #expect(!FileManager.default.fileExists(atPath: server.socketPath))
            #expect(await client.reply() == nil)
        }
        client.close()
        #expect(await iterator.next() == "cancelled")
    }

    // MARK: Helpers

    private func withServer(
        answer: String?, peerCheck: AskpassPeerCheck = .none,
        _ body: (AskpassServer, Recorder<AskpassPrompt>) async throws -> Void
    ) async throws {
        let folder = try Folder()
        let prompts = Recorder<AskpassPrompt>()
        let server = try AskpassServer(runtimeDirectory: folder.path, peerCheck: peerCheck) { prompt in
            prompts.append(prompt)
            return answer.map { Secret(bytes: Array($0.utf8)) }
        }
        defer { server.close() }
        try await body(server, prompts)
    }

    private func environment(_ server: AskpassServer) -> [String: String] {
        ["CFM_ASKPASS_SOCKET": server.socketPath, "CFM_ASKPASS_TOKEN": server.token]
    }

    private func askpass(_ prompt: String, _ server: AskpassServer) async throws -> ToolRun {
        try await tool([prompt], environment(server))
    }
}

/// A client that can break the rules.
private struct Client {
    let socket: AskpassSocket

    init(_ server: AskpassServer) throws {
        let socket = try #require(AskpassSocket.make())
        self.socket = socket
        #expect(AskpassSocket.withAddress(server.socketPath) { connect(socket.descriptor, $0, $1) } == 0)
    }

    func write(_ data: Data) {
        _ = data.withUnsafeBytes { Foundation.write(socket.descriptor, $0.baseAddress, $0.count) }
    }

    func ask(_ token: String) {
        let request = AskpassWire.request(
            token: Data(token.utf8), prompt: AskpassPrompt(text: Data("password: ".utf8), hint: nil))
        _ = request.withUnsafeBytes(socket.send)
    }

    func reply() async -> Data? {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { [socket] in
                continuation.resume(returning: socket.receive(atMost: AskpassWire.longestReply))
            }
        }
    }

    func isAtEnd() async -> Bool {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { [socket] in
                var byte: UInt8 = 0
                continuation.resume(returning: recv(socket.descriptor, &byte, 1, 0) == 0)
            }
        }
    }

    func close() { Foundation.close(socket.descriptor) }
}
