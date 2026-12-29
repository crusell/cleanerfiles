import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// F14 of testing.md section 8.2: the host key changes between two connections. The proxy `ssh-swap` leads to
/// `sshd-main`, which has an ED25519 key, and is switched to `sshd-altkey`, which has an RSA key.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .requires(.sshSwap),
    .faultReset, .serverEvidence("sshd-main", "sshd-altkey"))
struct Fault_SSH_HostKey {
    @Test func theSecondConnectionRaisesAChangedKey() async throws {
        // With a space and a non-ASCII character, which `ssh` writes differently in its message.
        try await withSSHTestConnection(knownHostsFolder: "Application Süpport") { test in
            try await trustTheFirstServer(test)
            let old = try #require(try await test.knownHosts.list().first)

            try await onTheOtherServer {
                let prompts = try refusing()
                await #expect(throws: VFSError.hostKeyRejected) {
                    try await test.transport.connect(try server(), prompts: prompts)
                }
                let request = try #require(prompts.hostKeyRequests.first)
                #expect(prompts.hostKeyRequests.count == 1)
                #expect("\(request.host):\(request.port)" == TestEndpoints.sshSwap)
                #expect(request.keyType == "RSA")
                #expect(try await request.fingerprint == offeredFingerprint())
                #expect(
                    request.state
                        == .changed(
                            TrustedHostKey(
                                fingerprint: old.fingerprint, trustedAt: old.trustedAt, file: test.knownHosts.path,
                                line: 1, isReplaceable: true)))
                #expect(old.trustedAt != nil)
            }
        }
    }

    @Test func aRefusalChangesNothingAndNeverAuthenticates() async throws {
        let user = randomUser()
        try await withSSHTestConnection { test in
            try await trustTheFirstServer(test, as: user)
            let file = try content(test.knownHosts.path)

            try await onTheOtherServer {
                try await expectNoAuthenticationAttempt(by: user, at: TestEndpoints.sshSwap, log: "sshd-altkey") {
                    let prompts = try refusing()
                    await #expect(throws: VFSError.hostKeyRejected) {
                        try await test.transport.connect(try server(user), prompts: prompts)
                    }
                    #expect(prompts.hostKeyRequests.map(\.state.isChanged) == [true])
                    #expect(prompts.questions == [])
                }
                let after = try content(test.knownHosts.path)
                #expect(after == file)
            }
        }
    }

    @Test func replaceLeavesOnlyTheNewKey() async throws {
        let password = try #require(TestEndpoints.password)
        try await withSSHTestConnection { test in
            try await trustTheFirstServer(test)

            try await onTheOtherServer {
                let prompts = ScriptedPrompts(reply: { _ in password }, decide: { _ in .replace })
                try await test.transport.connect(try server(), prompts: prompts)
                #expect(prompts.hostKeyRequests.map(\.state.isChanged) == [true])
                #expect(prompts.notSaved == [])
                let entries = try await test.knownHosts.list()
                #expect(try await entries.map(\.fingerprint) == [offeredFingerprint()])
                #expect(entries.first?.trustedAt != nil)

                await test.transport.disconnect()
                let again = answering(password)
                try await test.transport.connect(try server(), prompts: again)
                #expect(again.hostKeyRequests == [])
            }
        }
    }

    @Test func aKeyOfTheUsersFileIsNotReplaced() async throws {
        let password = try #require(TestEndpoints.password)
        try await withSSHTestConnection { test in
            try await trustTheFirstServer(test)
            let old = try #require(try await test.knownHosts.list().first)
            let userFile = "\(test.home)/.ssh/known_hosts"
            try FileManager.default.moveItem(atPath: test.knownHosts.path, toPath: userFile)
            let line = try content(userFile)

            try await onTheOtherServer {
                let prompts = ScriptedPrompts(reply: { _ in password }, decide: { _ in .replace })
                await #expect(throws: VFSError.hostKeyRejected) {
                    try await test.transport.connect(try server(), prompts: prompts)
                }
                #expect(
                    prompts.hostKeyRequests.map(\.state) == [
                        .changed(
                            TrustedHostKey(
                                fingerprint: old.fingerprint, trustedAt: nil, file: userFile, line: 1,
                                isReplaceable: false))
                    ])
                #expect(prompts.questions == [])
                let user = try content(userFile)
                #expect(user == line)
                let app = try content(test.knownHosts.path)
                #expect(app == "")
            }
        }
    }

    // MARK: Helpers

    private func server(_ user: String? = TestEndpoints.user) throws -> ConnectionSpec {
        try .testServer(TestEndpoints.sshSwap, user: user)
    }

    private func refusing() throws -> ScriptedPrompts {
        let password = try #require(TestEndpoints.password)
        return ScriptedPrompts(reply: { _ in password }, decide: { _ in .cancel })
    }

    /// Trusts the key of `sshd-main` through the proxy. A `user` that the server does not know fails to log in, after
    /// `ssh` has stored the key.
    private func trustTheFirstServer(_ test: SSHTestConnection, as user: String? = TestEndpoints.user) async throws {
        // A run that crashed may have left the other upstream.
        try await #require(Toxiproxy.current).setUpstream("sshd-main:22", proxy: "ssh-swap")
        let prompts = answering(try #require(TestEndpoints.password))
        if user == TestEndpoints.user {
            try await test.transport.connect(try server(user), prompts: prompts)
        } else {
            await #expect(throws: VFSError.self) {
                try await test.transport.connect(try server(user), prompts: prompts)
            }
        }
        await test.transport.disconnect()
        #expect(prompts.hostKeyRequests.map(\.state) == [.unknown])
        #expect(try await test.knownHosts.list().map(\.keyType) == ["ssh-ed25519"])
    }

    private func onTheOtherServer(_ body: () async throws -> Void) async throws {
        try await #require(Toxiproxy.current).withUpstream(
            "sshd-altkey:22", restoring: "sshd-main:22", of: "ssh-swap", body)
    }

    /// Of the key of `sshd-altkey`, from the file that the server got it from.
    private func offeredFingerprint() async throws -> String {
        let keys = try #require(TestEndpoints.keyDirectory)
        return try #require(try await keyFingerprints(of: "\(keys)/../pki/hostkeys/altkey.pub").first).fingerprint
    }

    private func content(_ path: String) throws -> String { try String(contentsOfFile: path, encoding: .utf8) }
}

extension HostKeyState {
    fileprivate var isChanged: Bool { if case .changed = self { true } else { false } }
}
