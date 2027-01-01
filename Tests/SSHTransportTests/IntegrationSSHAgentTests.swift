import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// A login on `sshd-main` with a key that only a private agent holds, never the user's own agent.
@Suite(.tags(.ssh), .requires(.sshMain), .timeLimit(.minutes(1)), .serverEvidence("sshd-main"))
struct Integration_SSH_Agent {
    /// Where the path of the agent comes from.
    enum Source: CaseIterable {
        /// `SSH_AUTH_SOCK`, which the app sends in `hello`.
        case environment
        /// The option of the connection. It wins over `SSH_AUTH_SOCK`.
        case option
        /// `IdentityAgent` of the user's config.
        case userConfig
    }

    @Test(arguments: Source.allCases) func aKeyThatOnlyTheAgentHoldsLogsIn(source: Source) async throws {
        try await withPrivateAgent { socket in
            try await withAgent(socket, from: source) { test, spec in
                let prompts = ScriptedPrompts()
                try await test.transport.connect(spec, prompts: prompts)
                #expect(prompts.questions == [])
                try await expectEcho(on: test)
            }
        }
    }

    /// Nobody asked for this agent by name, so another way to log in still counts.
    @Test(arguments: [Source.environment, .userConfig])
    func anUnreachableAgentIsTheReasonWhenNothingElseLogsIn(source: Source) async throws {
        try await withAgent("/nonexistent/agent", from: source) { test, spec in
            let rejected = answering("wrong")
            await #expect(throws: unreachable) { try await test.transport.connect(spec, prompts: rejected) }
            #expect(rejected.questions == [.password, .password, .password])

            try await test.transport.connect(spec, prompts: answering(#require(TestEndpoints.password)))
            try await expectEcho(on: test)
        }
    }

    @Test func anUnreachableAgentOfTheConnectionFailsBeforeAnyQuestion() async throws {
        try await withAgent("/nonexistent/agent", from: .option) { test, spec in
            let prompts = try answering(#require(TestEndpoints.password))
            await #expect(throws: unreachable) { try await test.transport.connect(spec, prompts: prompts) }
            #expect(prompts.questions == [])
            #expect(prompts.hostKeyRequests.isEmpty)
        }
    }

    /// The agent answers, so this is the server's no and not the agent's.
    @Test func anAgentWithAKeyThatTheServerRefusesIsNoUnreachableAgent() async throws {
        try await withPrivateAgent(key: "id_cert") { socket in
            try await withAgent(socket, from: .option) { test, spec in
                let error = await #expect(throws: VFSError.self) {
                    try await test.transport.connect(spec, prompts: answering("wrong"))
                }
                guard case .authenticationFailed = error else {
                    Issue.record("\(String(describing: error))")
                    return
                }
            }
        }
    }

    // MARK: Helpers

    private let unreachable = VFSError.other(
        domain: "ssh-agent", code: Int(ENOENT), message: "The SSH agent cannot be reached")

    /// The config of the test's home lets `ssh` use an agent, and still no key of the real `~/.ssh`.
    private func withAgent(
        _ socket: String, from source: Source, _ body: (SSHTestConnection, ConnectionSpec) async throws -> Void
    ) async throws {
        try await withSSHTestConnection(authSocket: source == .environment ? socket : "/nonexistent/other") { test in
            let agent = source == .userConfig ? "IdentityAgent \(socket)\n" : ""
            try "\(agent)IdentityFile \(test.root)/none\n"
                .write(toFile: "\(test.home)/.ssh/config", atomically: true, encoding: .utf8)
            var spec = try ConnectionSpec.testServer(TestEndpoints.sshMain, authentication: .agent)
            if source == .option {
                spec = .ssh(host: spec.host, port: spec.port, user: spec.user, agentSocketPath: socket)
            }
            try await body(test, spec)
        }
    }

    /// Runs `Tests/Servers/scripts/private-agent.sh`. The copy of the key is gone before `body` runs.
    private func withPrivateAgent(
        key: String = "id_ed25519", _ body: (_ socket: String) async throws -> Void
    ) async throws {
        let folder = try Folder()
        let copy = "\(folder.path)/key"
        let keys = try #require(TestEndpoints.keyDirectory)
        try FileManager.default.copyItem(atPath: "\(keys)/\(key)", toPath: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy)
        let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Servers/scripts/private-agent.sh").path
        let socket = "\(folder.path)/agent"
        let agent = try ChildProcess(
            ["/bin/sh", script, socket, copy], environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"], input: .pipe)
        do {
            try #require(
                try await agent.read(upTo: 64) == Data("ready\n".utf8),
                "\(String(decoding: agent.errorOutput, as: UTF8.self))")
            try FileManager.default.removeItem(atPath: copy)
            try await body(socket)
        } catch {
            _ = await agent.close()
            throw error
        }
        #expect(await agent.close().status == 0)
        #expect(!FileManager.default.fileExists(atPath: socket))
    }
}
