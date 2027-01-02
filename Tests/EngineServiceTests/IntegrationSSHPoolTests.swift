import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import SSHTransport

/// The pool over the system `ssh`, the built `cfm-askpass` and `sshd-main` of testing.md section 6. Serialised, because
/// it measures times.
@Suite(
    .serialized, .tags(.ssh), .requires(.sshMain), .requiresPasswordLogin, .timeLimit(.minutes(2)),
    .serverEvidence("sshd-main"))
struct Integration_SSH_Pool {
    @Test func fourTransferSessionsShareOneControlMaster() async throws {
        try await withSSHPool(harness()) { test in
            // Everything of this test is logged after this line.
            let marker = try await failToLogIn(beside: test)
            try await test.connect().value
            let sessions = try await test.openFourTransferSessions()

            let master = try #require(await test.masterPID())
            let processes = try await test.processes()
            #expect(processes.filter { $0.arguments.contains(" -M ") }.map(\.pid) == [master])
            // The master, the browse session and the four.
            #expect(processes.count == 6, "\(processes)")
            #expect(test.links.count == 1)
            #expect(test.passwordQuestions == 1)
            #expect(test.hostKeyQuestions == 1)

            // All five are on one connection of the server.
            let connections = test.connectionsOfSessions
            #expect(connections.count == 5)
            let connection = try #require(connections.first)
            #expect(Set(connections) == [connection])

            // And that connection has logged in once.
            let fields = connection.split(separator: " ")
            try #require(fields.count == 4)
            let accepted = "Accepted password for \(test.spec.user ?? "") from \(fields[0]) port \(fields[1]) "
            let stack = try ComposeStack()
            let log = try await withDeadline(.seconds(10)) {
                while true {
                    let log = try await stack.logs("sshd-main", lines: 5000)
                    if let start = log.range(of: "Invalid user \(marker) "),
                        log[start.upperBound...].contains(accepted)
                    {
                        return String(log[start.upperBound...])
                    }
                    try await Task.sleep(for: .milliseconds(100))
                }
            }
            #expect(log.components(separatedBy: accepted).count == 2)

            for session in sessions { await session.close() }
        }
    }

    @Test func aKilledControlMasterIsReplacedByAReconnection() async throws {
        try await withSSHPool(harness()) { test in
            try await test.connect().value
            #expect(test.states == [.connecting, .connected])
            // Only while it runs, and only the one that this test's transport started.
            let master = try #require(await test.masterPID())
            #expect(kill(master, SIGKILL) == 0)

            try await waitUntil { test.states.count > 2 && test.states.last == .connected }
            let after = Array(test.states.dropFirst(2))
            #expect(after.first == .reconnecting(attempt: 1), "\(test.states)")
            let next = try #require(await test.masterPID())
            #expect(next != master)
            #expect(test.links.count == 1)
            #expect(test.hostKeyQuestions == 1)
            let attempts = after.count { if case .reconnecting = $0 { true } else { false } }
            // An attempt can fail before the server asks.
            #expect((2...1 + attempts).contains(test.passwordQuestions))

            let session = try await test.pools.openTransferSession(.connection(test.spec.id))
            #expect(test.connectionsOfSessions.last != test.connectionsOfSessions.first)
            await session.close()
        }
    }

    @Test func disconnectEndsEveryProcessWithinASecond() async throws {
        try await withSSHPool(harness()) { test in
            try await test.connect().value
            let sessions = try await test.openFourTransferSessions()
            #expect(try await test.processes().count == 6)

            let start = ContinuousClock.now
            await test.disconnect()
            let time = try await test.timeUntilNoProcess(since: start)
            print("disconnect with a browse and four transfer sessions: \(time)")
            #expect(time < .seconds(1))
            #expect(test.states.last == .disconnected(.requested))
            for session in sessions { await session.close() }
        }
    }

    // MARK: Helpers

    private func harness() throws -> SSHPoolHarness {
        let parts = try #require(TestEndpoints.sshMain).split(separator: ":")
        return try SSHPoolHarness(
            host: String(parts[0]), port: try #require(UInt16(parts[1])), user: try #require(TestEndpoints.user),
            password: try #require(TestEndpoints.password))
    }

    /// A login as a user that nobody else has, which `sshd` logs as `Invalid user <name>`. Returns the name.
    private func failToLogIn(beside test: SSHPoolHarness) async throws -> String {
        var spec = test.spec.withID(UUID())
        spec.user = "cfm-\(UUID().uuidString.prefix(8).lowercased())"
        // A known_hosts file of its own, so that the pool still has to ask about the key.
        let transport = SSHProcessTransport(
            settings: SSHPoolHarness.settings(test.root, knownHosts: "marker_hosts"), connection: spec.id,
            peerCheck: .none)
        await #expect(throws: VFSError.self) { try await transport.connect(spec, prompts: RefusesPasswords()) }
        await transport.disconnect()
        return try #require(spec.user)
    }
}

/// Trusts the key and gives no password.
private struct RefusesPasswords: SSHPromptHandler {
    func answer(_ question: PromptClass, text: String) async -> Secret? { nil }
    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision { .trust }
    func hostKeyNotSaved(host: String, port: UInt16) async {}
    func notice(_ text: String) async {}
}
