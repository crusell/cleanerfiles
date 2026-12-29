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
            var environment = askpassEnvironment(server)
            environment["SSH_ASKPASS_PROMPT"] = hint
            let script = #"exec "$0" "$(printf '\120\377\376\012\141\314\210\200\072\040')""#
            let run = try await tool(
                ["-c", script, askpassTool.path], environment, askedOf: server, program: shell)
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
            #expect(try await tool([], askpassEnvironment(server), askedOf: server) == .refused)
            for name in ["CFM_ASKPASS_SOCKET", "CFM_ASKPASS_TOKEN"] {
                var environment = askpassEnvironment(server)
                environment[name] = nil
                #expect(try await tool(["password: "], environment, askedOf: server) == .refused, "\(name)")
            }
            #expect(try await askpass("password: ", server).status == 0)
            #expect(prompts.values.count == 1)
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
                var environment = askpassEnvironment(server)
                environment["CFM_ASKPASS_TOKEN"] = token
                let run = try await tool(["password: "], environment, askedOf: server)
                #expect(run == .refused, "\(token.count) characters")
            }
            #expect(try await askpass("password: ", server).status == 0)
            #expect(prompts.values.count == 1)
        }
    }

    @Test func aTokenWithOneWrongDigitIsRefusedWhereverItIs() async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            let right = Array(server.token.utf8)
            for index in right.indices {
                var token = right
                token[index] ^= 1
                let client = try Client(server)
                defer { client.close() }
                client.ask(String(decoding: token, as: UTF8.self))
                #expect(try await client.reply() == nil)
            }
            let client = try Client(server)
            defer { client.close() }
            client.ask(server.token)
            #expect(try await client.reply() == Data("s3cret".utf8))
            #expect(prompts.values.count == 1)
        }
    }

    @Test func aTokenIsForOneAttemptOnly() async throws {
        try await withServer(answer: "x") { first, _ async throws in
            try await withServer(answer: "s3cret") { second, prompts async throws in
                #expect(first.token != second.token)
                #expect(first.socketPath != second.socketPath)
                var environment = askpassEnvironment(second)
                environment["CFM_ASKPASS_TOKEN"] = first.token
                #expect(try await tool(["password: "], environment, askedOf: second) == .refused)
                #expect(try await askpass("password: ", second).status == 0)
                #expect(prompts.values.count == 1)

                second.close()
                #expect(try await askpass("password: ", second) == .refused)
                #expect(prompts.values.count == 1)
            }
        }
    }

    #if os(macOS)
        @Test func aProgramThatFailsThePeerCheckIsRefused() async throws {
            // The built tool has no signature of a team, so a check that works refuses it, whatever team is asked for.
            for check in [
                AskpassPeerCheck(team: nil), AskpassPeerCheck(team: "W6GD3S4634"), AskpassPeerCheck(team: "\""),
            ] {
                try await withServer(answer: "s3cret", peerCheck: check) { server, prompts async throws in
                    #expect(try await askpass("password: ", server) == .refused)
                    #expect(prompts.values.isEmpty)
                }
            }
            try await withServer(answer: "s3cret", peerCheck: .none) { server, prompts async throws in
                #expect(try await askpass("password: ", server).status == 0)
                #expect(prompts.values.count == 1)
            }
        }
    #endif

    @Test(
        arguments: [
            [0, 0, 0, 0], [0, 0, 0, 1, 0x61], [0xFF, 0xFF, 0xFF, 0xFF], [0, 0, 0, 9, 0x61],
        ] as [[UInt8]])
    func aMalformedRequestIsRefused(bytes: [UInt8]) async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            let content = Data((server.token + "\0password: ").utf8)
            let right = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0) } + content
            for (request, reply) in [(Data(bytes), nil), (right, Data("s3cret".utf8))] {
                let client = try Client(server)
                defer { client.close() }
                client.write(request)
                shutdown(client.socket.descriptor, Int32(SHUT_WR))
                #expect(try await client.reply() == reply)
            }
            #expect(prompts.values.count == 1)
        }
    }

    /// The last is right, to show that the others are refused for their form.
    @Test func theTokenAloneIsNotEnough() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            for (rest, reply) in [("", nil), ("\0a\0b\0c", nil), ("\0a\0b", Data("x".utf8))] {
                let client = try Client(server)
                defer { client.close() }
                _ = Data((server.token + rest).utf8).withUnsafeBytes(client.socket.send)
                #expect(try await client.reply() == reply)
            }
            #expect(prompts.values == [AskpassPrompt(text: Data("a".utf8), hint: Data("b".utf8))])
        }
    }

    // MARK: The process group of `ssh`

    /// As a stranger who has read the token in the environment of a waiting `cfm-askpass`.
    @Test func aToolOutsideTheGroupIsRefused() async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            let ssh = try ChildProcess(["/bin/sleep", "60"], environment: [:], input: .null, output: .null)
            defer { ssh.terminate() }
            try server.admitGroup(\.self) { ssh.pid }
            #expect(try await tool(["password: "], askpassEnvironment(server)) == .refused)
            #expect(prompts.values.isEmpty)

            #expect(try await tool(["password: "], askpassEnvironment(server), askedOf: server).status == 0)
            #expect(prompts.values.count == 1)
        }
    }

    /// As the askpass of the `ssh` that `ssh` starts for a jump host.
    @Test func aGrandchildInTheGroupIsAnswered() async throws {
        try await withServer(answer: "s3cret") { server, prompts async throws in
            // The `exit` keeps each shell from replacing itself with the program it runs.
            let script = #"/bin/sh -c '"$0" "password: "; exit $?' "$0"; exit $?"#
            let run = try await tool(
                ["-c", script, askpassTool.path], askpassEnvironment(server), askedOf: server, program: shell)
            #expect(run == ToolRun(status: 0, output: Data("s3cret\n".utf8)))
            #expect(prompts.values.count == 1)
        }
    }

    @Test func nobodyIsAnsweredBeforeAGroupIsAdmitted() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            #expect(try await reply(to: Client(server, isAdmitted: false), of: server) == nil)
            #expect(prompts.values.isEmpty)
            #expect(try await reply(to: Client(server), of: server) == Data("x".utf8))
            #expect(prompts.values.count == 1)
        }
    }

    /// `ssh` can ask before `posix_spawn` has returned its process id.
    @Test func aQuestionThatComesDuringTheLaunchIsAnsweredAfterIt() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            let client = try await onDedicatedThread {
                var early: Client?
                try server.admitGroup(\.self) {
                    early = try? Client(server, isAdmitted: false)
                    early?.ask(server.token)
                    // A refusal would end the connection, and so wake this.
                    var ended = pollfd(fd: early?.socket.descriptor ?? -1, events: Int16(POLLIN), revents: 0)
                    #expect(poll(&ended, 1, 300) == 0)
                    #expect(prompts.values.isEmpty)
                    return getpgrp()
                }
                return try #require(early)
            }
            defer { client.close() }
            #expect(try await client.reply() == Data("x".utf8))
            #expect(prompts.values.count == 1)
        }
    }

    @Test func aFailedLaunchAdmitsNobody() async throws {
        try await withServer(answer: "x") { server, prompts async throws in
            #expect(try await reply(to: Client(server), of: server) == Data("x".utf8))
            #expect(throws: VFSError.connectionLost) {
                try server.admitGroup(\.self) { () throws(VFSError) in throw .connectionLost }
            }
            #expect(try await reply(to: Client(server, isAdmitted: false), of: server) == nil)
            #expect(prompts.values.count == 1)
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
        try await withServer(answer: answer) { server, prompts async throws in
            let run = try await askpass("password: ", server)
            #expect(run == (isPrinted ? ToolRun(status: 0, output: Data((answer + "\n").utf8)) : .refused))
            #expect(prompts.values.count == 1)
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
        func server(length: Int) throws -> AskpassServer {
            let directory = folder.path + "/" + String(repeating: "d", count: length - 1)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: false)
            return try AskpassServer(runtimeDirectory: directory, peerCheck: .none) { _ in nil }
        }
        _ = try server(length: room)
        #expect(throws: VFSError.self) { try server(length: room + 1) }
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
        #expect(try await client.reply() == Data("s3cret".utf8))
        // The server ends the connection only after it has released the secret.
        #expect(try await client.isAtEnd())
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
            #expect(try await client.reply() == nil)
        }
        client.close()
        #expect(await iterator.next() == "cancelled")
    }

    // MARK: Helpers

    private let shell = URL(filePath: "/bin/sh")

    /// What a client with the right token gets.
    private func reply(to client: Client, of server: AskpassServer) async throws -> Data? {
        defer { client.close() }
        client.ask(server.token)
        return try await client.reply()
    }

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
}

/// A client that can break the rules.
private struct Client {
    let socket: AskpassSocket

    /// `isAdmitted` makes this process a member of the group that the server answers.
    init(_ server: AskpassServer, isAdmitted: Bool = true) throws {
        if isAdmitted { try server.admitGroup(\.self) { getpgrp() } }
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

    func reply() async throws -> Data? {
        try await onDedicatedThread { [socket] in socket.receive(atMost: AskpassWire.longestReply) }
    }

    func isAtEnd() async throws -> Bool {
        try await onDedicatedThread { [socket] in
            var byte: UInt8 = 0
            return recv(socket.descriptor, &byte, 1, 0) == 0
        }
    }

    func close() { Foundation.close(socket.descriptor) }
}
