import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// The certificates of `sshd-main`, signed by the two test authorities.
@Suite(.tags(.ssh), .requires(.sshMain), .requiresPasswordLogin, .timeLimit(.minutes(1)), .serverEvidence("sshd-main"))
struct Integration_SSH_Certificates {
    /// The server does not know the key itself, so without the certificate it asks for a password.
    @Test(arguments: [true, false])
    func onlyTheCertificateOfAUserKeyLogsIn(hasCertificate: Bool) async throws {
        let prompts = ScriptedPrompts()
        try await withSSHTestConnection { test in
            let key = try test.key("id_cert")
            // `ssh` looks for it next to the key.
            if hasCertificate { _ = try test.key("id_cert-cert.pub") }
            let spec = try ConnectionSpec.testServer(TestEndpoints.sshMain, authentication: .key, keyPath: key)
            if hasCertificate {
                try await test.transport.connect(spec, prompts: prompts)
                #expect(prompts.questions == [])
                try await expectEcho(on: test)
            } else {
                await #expect(throws: VFSError.cancelled) {
                    try await test.transport.connect(spec, prompts: prompts)
                }
                #expect(prompts.questions == [.password])
            }
        }
    }

    /// In the app's file and in the user's own.
    @Test(arguments: ["known_hosts", "home/.ssh/known_hosts"], ["ssh_host_ca", "ssh_user_ca"])
    func onlyTheAuthorityOfTheHostReplacesTheQuestion(file: String, authority: String) async throws {
        let prompts = try answering(#require(TestEndpoints.password))
        let folder = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR"))
        let key = try String(contentsOfFile: "\(folder)/\(authority).pub", encoding: .utf8)
        try await withSSHTestConnection { test in
            try Data("@cert-authority \(try knownHostsName(TestEndpoints.sshMain)) \(key)".utf8)
                .write(to: URL(filePath: "\(test.root)/\(file)"))
            try await test.transport.connect(.testServer(TestEndpoints.sshMain), prompts: prompts)
            #expect(prompts.hostKeyRequests.map(\.state) == (authority == "ssh_host_ca" ? [] : [.unknown]))
            try await expectEcho(on: test)
        }
    }
}
