import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// Login, channels, failures and the end of a connection, with the system `ssh`, the built `cfm-askpass` and
/// `sshd-main` of testing.md section 6. Serialised, because it measures times.
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .requiresPasswordLogin, .timeLimit(.minutes(2)),
    .serverEvidence("sshd-main", "sshd-bastion", "sshd-inner"))
struct Integration_SSH_Auth {
    // MARK: Login

    @Test(arguments: [ConnectionProtocol.sftp, .scp])
    func aPasswordLogsInAndTheSFTPSubsystemAnswers(proto: ConnectionProtocol) async throws {
        let prompts = try password()
        try await withSSHTestConnection { test in
            try await test.transport.connect(.testServer(TestEndpoints.sshMain, proto), prompts: prompts)
            #expect(prompts.questions == [.password])
            #expect(prompts.hostKeyRequests.count == 1)
            #expect(test.askpassSockets == [])

            let channel = try await test.transport.openSubsystem("sftp")
            try await channel.startSFTP()
            #expect(await channel.close() == 0)
        }
    }

    /// The remote shell gets the bytes of a command that is not UTF-8 as they are (M7-T10).
    @Test func aCommandThatIsNotUTF8ReachesTheServerUnchanged() async throws {
        let prompts = try password()
        try await withSSHTestConnection { test in
            try await test.transport.connect(try .testServer(TestEndpoints.sshMain), prompts: prompts)
            let name: [UInt8] = [0x61, 0xFF, 0xFE, 0x80, 0xC3, 0x28, 0x7E]
            let command = Array("printf %s '".utf8) + name + Array("' | od -An -v -tx1".utf8)
            let channel = try await test.transport.openExec(command)
            let output = String(decoding: try await channel.readToEnd(), as: UTF8.self)
            #expect(await channel.close() == 0)
            let hex = output.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            #expect(hex == name.map { String(format: "%02x", $0) }.joined(separator: " "))
        }
    }

    @Test(arguments: ["id_ed25519", "id_ecdsa", "id_rsa"])
    func aKeyLogsInWithoutAQuestion(name: String) async throws {
        let prompts = ScriptedPrompts()
        try await withSSHTestConnection { test in
            let spec = try ConnectionSpec.testServer(
                TestEndpoints.sshMain, authentication: .key, keyPath: try test.key(name))
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.questions == [])
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    @Test(arguments: ["id_ed25519_enc", "id_ecdsa_enc", "id_rsa_enc"])
    func aKeyWithAPassphraseAsksForItOnce(name: String) async throws {
        let directory = try #require(TestEndpoints.keyDirectory)
        let passphrase = try String(contentsOfFile: "\(directory)/passphrase", encoding: .utf8)
            .trimmingCharacters(in: .newlines)
        let prompts = answering(passphrase)
        try await withSSHTestConnection { test in
            let path = try test.key(name)
            let spec = try ConnectionSpec.testServer(TestEndpoints.sshMain, authentication: .key, keyPath: path)
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.questions == [.keyPassphrase(path: path)])
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    // MARK: A login that fails

    @Test func aWrongPasswordFailsTheAuthentication() async throws {
        let prompts = answering("wrong")
        try await withSSHTestConnection { test in
            let error = try await failure(of: test, .testServer(TestEndpoints.sshMain), prompts)
            guard case .authenticationFailed = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(prompts.questions == [.password, .password, .password])
        }
    }

    @Test func aClosedPortRefusesTheConnection() async throws {
        let listener = try LoopbackSocket.listen()
        let port = listener.port
        listener.close()
        try await withSSHTestConnection { test in
            let error = try await failure(
                of: test, .ssh(host: "127.0.0.1", port: port), ScriptedPrompts(), isQuick: true)
            #expect(error == .connectionRefused)
        }
    }

    /// `ssh` creates the control socket under a longer name, which stays when it is killed at that moment.
    @Test func aHalfMadeControlSocketIsRemoved() async throws {
        let listener = try LoopbackSocket.listen()
        let port = listener.port
        listener.close()
        let id = UUID()
        let test = try SSHTestConnection(connection: id)
        defer { try? FileManager.default.removeItem(atPath: test.root) }
        let paths = try SSHRuntimePaths(runtimeDirectory: test.runtimeDirectory, connection: id)
        let other = try SSHRuntimePaths(runtimeDirectory: test.runtimeDirectory, connection: UUID())
        for path in [paths.controlPath, other.controlPath] {
            try #require(FileManager.default.createFile(atPath: "\(path).IQWKANCBnGQtyCrV", contents: nil))
        }
        await #expect(throws: VFSError.connectionRefused) {
            try await test.transport.connect(.ssh(host: "127.0.0.1", port: port), prompts: ScriptedPrompts())
        }
        #expect(test.runtimeFiles.map { "\(test.runtimeDirectory)/\($0)" } == ["\(other.controlPath).IQWKANCBnGQtyCrV"])
    }

    @Test func anUnknownNameIsNotFound() async throws {
        try await withSSHTestConnection { test in
            let error = try await failure(
                of: test, .ssh(host: "cleanerfiles.invalid"), ScriptedPrompts(), isQuick: true)
            #expect(error == .hostNotFound("cleanerfiles.invalid"))
        }
    }

    @Test func anInvalidHostStartsNothing() async throws {
        try await withSSHTestConnection { test in
            let error = try await failure(of: test, .ssh(host: "-oProxyCommand=x"), ScriptedPrompts(), isQuick: true)
            #expect(error == .nameInvalid("host"))
        }
    }

    @Test func aRefusedHostKeyEndsTheLoginAfterOneQuestion() async throws {
        let prompts = ScriptedPrompts(decide: { _ in .cancel })
        try await withSSHTestConnection { test in
            let error = try await failure(of: test, .testServer(TestEndpoints.sshMain), prompts)
            #expect(error == .hostKeyRejected)
            #expect(prompts.hostKeyRequests.count == 1)
            #expect(prompts.questions == [])
        }
    }

    @Test func aRefusedPasswordCancelsAfterOneQuestion() async throws {
        let prompts = ScriptedPrompts()
        try await withSSHTestConnection { test in
            let error = try await failure(of: test, .testServer(TestEndpoints.sshMain), prompts)
            #expect(error == .cancelled)
            #expect(prompts.questions == [.password])
        }
    }

    @Test func aServerThatSaysNothingTimesOut() async throws {
        let listener = try LoopbackSocket.listen()
        defer { listener.close() }
        try await withSSHTestConnection(loginTimeLimit: .seconds(1)) { test in
            let start = ContinuousClock.now
            let error = try await failure(of: test, .ssh(host: "127.0.0.1", port: listener.port), ScriptedPrompts())
            #expect(error == .timedOut)
            #expect(ContinuousClock.now - start < .seconds(5))
        }
    }

    @Test func theTimeLimitDoesNotRunWhileAQuestionIsOpen() async throws {
        let password = try #require(TestEndpoints.password)
        let prompts = ScriptedPrompts { _ in
            try? await Task.sleep(for: .seconds(4))
            return password
        }
        try await withSSHTestConnection(loginTimeLimit: .seconds(3)) { test in
            try await test.transport.connect(.testServer(TestEndpoints.sshMain), prompts: prompts)
            #expect(prompts.questions == [.password])
        }
    }

    // MARK: Channels

    @Test func theStatusOfTheRemoteCommandArrives() async throws {
        try await withLogin { test in
            #expect(try await run("echo out; echo error >&2; exit 7", on: test) == .init(output: "out\n", status: 7))
            // The status of a lost connection too, but the master is there and `ssh` said nothing.
            #expect(try await run("echo out; exit 255", on: test) == .init(output: "out\n", status: 255))

            let channel = try await test.transport.openExec("echo error >&2")
            #expect(try await channel.readToEnd() == Data())
            #expect(await channel.close() == 0)
            #expect(await channel.readError() == Data("error\n".utf8))
        }
    }

    @Test(.timeLimit(.minutes(10))) func oneGibibyteComesBackUnchanged() async throws {
        let size: UInt64 = 1 << 30
        let chunk = 256 << 10
        try await withLogin { test in
            let channel = try await test.transport.openExec("cat")
            let content = SeededContent(seed: 6)
            let sending = Task {
                for offset in stride(from: 0, to: size, by: chunk) {
                    try await channel.write(content.bytes(at: offset, count: chunk))
                }
            }
            defer { sending.cancel() }
            var received: UInt64 = 0
            while received < size {
                let data = try #require(try await channel.read(upTo: chunk))
                // Not by a digest: without CryptoKit it takes minutes in a debug build.
                try #require(data == content.bytes(at: received, count: data.count))
                received += UInt64(data.count)
            }
            #expect(received == size)
            try await sending.value
            #expect(await channel.close() == 0)
        }
    }

    @Test func aSessionThatTheServerRefusesIsServerBusy() async throws {
        try await withLogin { test in
            // `MaxSessions` is 10, and the master has one.
            var open: [any SSHChannel] = []
            for _ in 1...9 {
                let channel = try await test.transport.openExec("echo in; cat")
                #expect(try await channel.read(exactly: 3) == Data("in\n".utf8))
                open.append(channel)
            }
            let refused = try await test.transport.openExec("echo in; cat")
            await #expect(throws: VFSError.serverBusy()) { try await refused.read(upTo: 1) }
            for channel in open { #expect(await channel.close() == 0) }
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    // MARK: The end of a connection

    @Test func aLostMasterFailsItsChannelsAndANewLoginWorks() async throws {
        try await withLogin { test in
            let reader = try await test.transport.openExec("echo in; sleep 60")
            #expect(try await reader.read(exactly: 3) == Data("in\n".utf8))
            let reading = Task { try await reader.read(upTo: 1) }
            // Nobody reads its output, so this write waits.
            let writer = try await test.transport.openExec("cat")
            let writing = Task { try await writer.write(Data(count: 16 << 20)) }
            try await Task.sleep(for: .milliseconds(200))

            let master = try #require(await test.transport.masterPID)
            #expect(kill(master, SIGKILL) == 0)
            let start = ContinuousClock.now
            await #expect(throws: VFSError.connectionLost) { try await reading.value }
            await #expect(throws: VFSError.connectionLost) { try await writing.value }
            #expect(ContinuousClock.now - start < .seconds(2))
            await #expect(throws: VFSError.connectionLost) { try await test.transport.openExec("true") }
            await #expect(throws: VFSError.connectionLost) { try await test.transport.openSubsystem("sftp") }
            await #expect(throws: VFSError.connectionLost) { try await test.transport.terminalInvocation() }
            #expect(await test.transport.masterPID == nil)
            #expect(await reader.close() == 255)

            try await test.transport.connect(.testServer(TestEndpoints.sshMain), prompts: try password())
            #expect(try await run("echo in", on: test) == .init(output: "in\n", status: 0))
        }
    }

    /// Like a server's banner, the line of the proxy is on the master's standard error from the login on.
    @Test func whatSSHPrintedDuringTheLoginIsNoReasonForALoss() async throws {
        let endpoint = try #require(TestEndpoints.sshMain)
        try await withSSHTestConnection { test in
            let config = try FileHandle(forWritingTo: URL(filePath: "\(test.home)/.ssh/config"))
            try config.seekToEnd()
            let address = endpoint.replacing(":", with: " ")
            try config.write(contentsOf: Data("  ProxyCommand sh -c 'echo Welcome >&2; exec nc \(address)'\n".utf8))
            try config.close()
            try await test.transport.connect(.testServer(endpoint), prompts: try password())

            let master = try #require(await test.transport.masterPID)
            #expect(kill(master, SIGKILL) == 0)
            #expect(await isGroupGone(master))
            await #expect(throws: VFSError.connectionLost) { try await test.transport.openExec("true") }
        }
    }

    @Test func aSecondConnectIsAnError() async throws {
        try await withLogin { test in
            let master = await test.transport.masterPID
            await #expect(throws: VFSError.unsupported(operation: "connect")) {
                try await test.transport.connect(.testServer(TestEndpoints.sshMain), prompts: ScriptedPrompts())
            }
            #expect(await test.transport.masterPID == master)
        }
    }

    @Test func theTerminalHasAnInvocationOnlyWhileConnected() async throws {
        let id = UUID()
        let test = try SSHTestConnection(connection: id)
        defer { try? FileManager.default.removeItem(atPath: test.root) }
        await #expect(throws: VFSError.connectionLost) { try await test.transport.terminalInvocation() }

        let spec = try ConnectionSpec.testServer(TestEndpoints.sshMain)
        try await test.transport.connect(spec, prompts: try password())
        let paths = try SSHRuntimePaths(runtimeDirectory: test.runtimeDirectory, connection: id)
        let expected = try SSHInvocation(spec: spec, paths: paths, homeDirectory: test.home).terminal()
        #expect(try await test.transport.terminalInvocation() == expected)

        await test.transport.disconnect()
        await #expect(throws: VFSError.connectionLost) { try await test.transport.terminalInvocation() }
    }

    // MARK: Helpers

    struct Run: Equatable {
        var output: String
        var status: Int32
    }

    func run(_ command: String, on test: SSHTestConnection) async throws -> Run {
        let channel = try await test.transport.openExec(command)
        let output = try await channel.readToEnd()
        return Run(output: String(decoding: output, as: UTF8.self), status: await channel.close())
    }

    func password() throws -> ScriptedPrompts { answering(try #require(TestEndpoints.password)) }

    func withLogin(
        _ route: Route = .direct, _ body: (SSHTestConnection) async throws -> Void
    ) async throws {
        try await withSSHTestConnection { test in
            try await test.transport.connect(route.spec(), prompts: try password())
            try await body(test)
        }
    }

    /// The error of `connect`. Checks that nothing of the attempt is left, except the processes when `isQuick`: then
    /// `ssh` may never run, or end before its id is seen.
    private func failure(
        of test: SSHTestConnection, _ spec: ConnectionSpec, _ prompts: ScriptedPrompts, isQuick: Bool = false
    ) async throws -> VFSError? {
        let master = Task { try await test.startedMaster() }
        defer { master.cancel() }
        let error = await #expect(throws: VFSError.self) {
            try await test.transport.connect(spec, prompts: prompts)
        }
        #expect(test.runtimeFiles == [])
        #expect(await test.transport.masterPID == nil)
        if !isQuick {
            let master = try await master.value
            // Reaped before `connect` threw. What it had started can take a moment longer.
            #expect(hasEnded(master))
            #expect(await isGroupGone(master))
        }
        return error
    }
}
