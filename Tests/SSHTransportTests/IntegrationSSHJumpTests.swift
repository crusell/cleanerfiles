import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// `sshd-inner` behind the jump hosts of testing.md section 6. Every server takes the same password, so the texts show
/// which one asks.
@Suite(
    .tags(.ssh), .requires(.sshBastion), .requires(.sshBastionNoForward), .timeLimit(.minutes(1)),
    .serverEvidence("sshd-bastion", "sshd-bastion-noforward", "sshd-inner"))
struct Integration_SSH_Jump {
    /// The jump host's `ssh` asks through a `cfm-askpass` of its own, a grandchild of the master.
    @Test func theJumpHostAsksTheUserAndTheServerTakesTheStoredPassword() async throws {
        let user = try #require(TestEndpoints.user)
        let prompts = try answering(#require(TestEndpoints.password))
        try await withSSHTestConnection { test in
            try await test.transport.connect(.innerServer(through: TestEndpoints.sshBastion), prompts: prompts)
            #expect(prompts.texts == ["\(user)@127.0.0.1's password: ", "\(user)@sshd-inner's password: "])
            #expect(prompts.questions == [.unknown, .password])
            #expect(prompts.questions.map(\.mayAnswerFromKeychain) == [false, true])
            #expect(prompts.hostKeyRequests.count == 2)
            try await expectEcho(on: test)
        }
    }

    @Test func aJumpHostThatForwardsNothingIsNamedAsTheReason() async throws {
        let prompts = try answering(#require(TestEndpoints.password))
        try await withSSHTestConnection { test in
            await #expect(
                throws: VFSError.other(
                    domain: "ssh", code: 255,
                    message: "channel 0: open failed: administratively prohibited: open failed")
            ) {
                try await test.transport.connect(
                    .innerServer(through: TestEndpoints.current.value(for: TestServer.sshBastionNoForward.key)),
                    prompts: prompts)
            }
            // The server behind it was never reached.
            #expect(prompts.questions == [.unknown])
            #expect(prompts.hostKeyRequests.count == 1)
        }
    }
}
