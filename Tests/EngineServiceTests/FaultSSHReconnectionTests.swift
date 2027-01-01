import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import SFTPBackend

/// What the pool makes of a server that no longer answers: F06 and F10 of `testing.md` section 8.2 with the rules of
/// protocols.md section 2.3. In this target, because the pool is.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SSH_Reconnection {
    enum Fault: CaseIterable {
        case blackhole, halfOpen

        func begin() async throws {
            switch self {
            case .blackhole:
                try await #require(Toxiproxy.current).add(.timeout(.zero, .downstream), to: "sshd-main")
            case .halfOpen: try await ComposeStack().dropPacketsOrSkip()
            }
        }
    }

    @Test(arguments: Fault.allCases, [false, true])
    func aSilentServerEndsInDisconnected(_ fault: Fault, isBusy: Bool) async throws {
        try await withSSHPool(sftpHarness(on: .sshMain, user: try #require(TestEndpoints.user))) { test in
            try await test.connect().value
            let files = try await test.pools.fileSystem(test.spec.id)
            try await fault.begin()
            let start = ContinuousClock.now
            let call =
                isBusy
                ? Task {
                    await #expect(throws: VFSError.self) {
                        _ = try await files.stat(try VFSPath.root.appending("etc"), followSymlinks: true)
                    }
                    return ContinuousClock.now - start
                } : nil

            try await waitUntil { test.states.contains(.reconnecting(attempt: 1)) }
            let time = ContinuousClock.now - start
            #expect(time <= .seconds(5))
            if let call { #expect(await call.value <= .seconds(5)) }
            try await waitUntil { if case .disconnected = test.states.last { true } else { false } }
            print("Fault_SSH_Reconnection: \(fault), busy \(isBusy): noticed after \(time), \(test.states)")
            #expect(
                test.states.dropLast() == [
                    .connecting, .connected, .reconnecting(attempt: 1), .reconnecting(attempt: 2),
                ])
            guard case .disconnected(.failed(let error)) = test.states.last else {
                Issue.record("\(test.states)")
                return
            }
            #expect([.timedOut, .connectionLost].contains(error))

            try await ComposeStack().removeFaults()
            try await Toxiproxy.current?.reset()
            try await test.connect().value
            #expect(test.states.last == .connected)
        }
    }
}

/// F15 of `testing.md` section 8.2, for SSH: what the server accepted at the connect, it refuses at the reconnection.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshSFTPGo), .faultReset,
    .serverEvidence("sftpgo"))
struct Fault_SSH_AuthExpiry {
    enum Change: CaseIterable { case password, disabled }

    @Test(arguments: Change.allCases) func aRefusedLoginStopsTheReconnection(_ change: Change) async throws {
        let api = try SFTPGoAPI()
        let admin = try await api.token("token", user: "admin")
        let model = try #require(TestEndpoints.user)
        let home = try #require(try await api.send("GET", "users/\(model)", admin)["home_dir"] as? String)
        let user = "cfm-\(UUID().uuidString.prefix(8).lowercased())"
        var account: [String: Any] = [
            "username": user, "password": api.password, "status": 1, "home_dir": home, "permissions": ["/": ["list"]],
        ]
        _ = try await api.send("POST", "users", admin, account)
        try await withCleanup {
            try await withSSHPool(sftpHarness(on: .sshSFTPGo, user: user)) { test in
                try await test.connect().value
                #expect(test.passwordQuestions == 1)
                switch change {
                case .password: account["password"] = UUID().uuidString
                case .disabled: account["status"] = 0
                }
                _ = try await api.send("PUT", "users/\(user)", admin, account)
                #expect(test.states == [.connecting, .connected])

                let toxiproxy = try #require(Toxiproxy.current)
                try await toxiproxy.setEnabled(false, proxy: "sftpgo")
                try await toxiproxy.setEnabled(true, proxy: "sftpgo")
                try await waitUntil { if case .disconnected = test.states.last { true } else { false } }
                print("Fault_SSH_AuthExpiry: \(change): \(test.states), \(test.passwordQuestions) questions")
                guard case .disconnected(.failed(.authenticationFailed(let reason))) = test.states.last else {
                    Issue.record("\(test.states)")
                    return
                }
                #expect(!reason.isEmpty)
                // In the one attempt `ssh` asks up to three times for the password and three times in a
                // keyboard-interactive login (protocols.md section 3.2), and no other attempt follows it.
                let (states, questions) = (test.states, test.passwordQuestions)
                #expect((2...7).contains(questions))
                #expect(states.count { if case .reconnecting = $0 { true } else { false } } == 1)
                try await Task.sleep(for: .seconds(1))
                #expect(test.states == states)
                #expect(test.passwordQuestions == questions)
            }
        } cleanup: {
            _ = try await api.send("DELETE", "users/\(user)", admin)
        }
    }
}

/// With SFTP sessions and the short limits of the fault tier.
private func sftpHarness(on server: TestServer, user: String) throws -> SSHPoolHarness {
    let parts = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
    var options = SSHPoolHarness.Options()
    options.keepAliveInterval = FaultTimeouts.keepAliveInterval
    options.loginTimeLimit = FaultTimeouts.connect
    options.reconnectAttempts = 2
    options.delayFactor = FaultTimeouts.backOffStep / .seconds(1)
    options.openSession = { provider in
        let files = try await SFTPFileSystem.open(
            id: .connection(UUID()), on: provider, options: SFTPOptions(), gaps: SFTPGapRecord(),
            timeLimits: SFTPTimeLimits(reply: FaultTimeouts.reply, dataStall: FaultTimeouts.dataStall))
        return BackendSession(fileSystem: files) { await files.disconnect() }
    }
    return try SSHPoolHarness(
        host: String(parts[0]), port: try #require(UInt16(parts[1])), user: user,
        password: try #require(TestEndpoints.password), options: options)
}
