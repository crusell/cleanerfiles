import Foundation
import TestSupport
import Testing
import VFS

@testable import SSHTransport

/// One-time codes: after a key on `sshd-totp`, after the password on `sftpgo`.
@Suite(
    .tags(.ssh), .requires(.sshTOTP), .requires(.sshSFTPGo), .timeLimit(.minutes(1)),
    .serverEvidence("sshd-totp", "sftpgo"))
struct Integration_SSH_TOTP {
    enum Server: CaseIterable { case sshd, sftpgo }

    /// A wrong code brings a new question to the user each time, and the last of the three may still be right.
    @Test(arguments: Server.allCases, [0, 2])
    func aCodeIsAskedForAgainAfterEachWrongOne(server: Server, wrongCodes: Int) async throws {
        try await withLogin(server, wrongCodes: wrongCodes) { test, spec, prompts in
            try await test.transport.connect(spec, prompts: prompts)
            #expect(prompts.questions == questions(server, attempts: wrongCodes + 1))
            expectNoStoredAnswer(prompts)
            try await test.transport.openSubsystem("sftp").startSFTP()
        }
    }

    /// Also when the user's own configuration asks for another number of attempts.
    @Test(arguments: Server.allCases)
    func wrongCodesFailTheAuthentication(server: Server) async throws {
        try await withLogin(server, wrongCodes: .max) { test, spec, prompts in
            let config = "\(test.home)/.ssh/config"
            let text = try String(contentsOfFile: config, encoding: .utf8)
            try "NumberOfPasswordPrompts 1\n\(text)".write(toFile: config, atomically: true, encoding: .utf8)
            let error = await #expect(throws: VFSError.self) {
                try await test.transport.connect(spec, prompts: prompts)
            }
            guard case .authenticationFailed = error else {
                Issue.record("\(String(describing: error))")
                return
            }
            #expect(Array(prompts.questions.prefix(6)) == Array(questions(server, attempts: 3).prefix(6)))
            #expect(prompts.questions.count { $0 == .oneTimeCode } == 3)
            expectNoStoredAnswer(prompts)
        }
    }

    // MARK: Helpers

    /// Nothing but a password may come from the Keychain.
    private func expectNoStoredAnswer(_ prompts: ScriptedPrompts) {
        for (question, text) in zip(prompts.questions, prompts.texts) where question != .password {
            #expect(!question.mayAnswerFromKeychain, "\(text)")
        }
    }

    private func questions(_ server: Server, attempts: Int) -> [PromptClass] {
        switch server {
        case .sshd: Array(repeating: .oneTimeCode, count: attempts)
        // It starts again with the password.
        case .sftpgo: (0..<attempts).flatMap { [$0 == 0 ? .password : .unknown, .oneTimeCode] }
        }
    }

    /// The user mistypes the first codes.
    private func withLogin(
        _ server: Server, wrongCodes: Int,
        _ body: (SSHTestConnection, ConnectionSpec, ScriptedPrompts) async throws -> Void
    ) async throws {
        switch server {
        case .sshd:
            let secret = try #require(TestEndpoints.current.value(for: "CFM_TEST_TOTP_SECRET"))
            try await withSSHTestConnection { test in
                let spec = try ConnectionSpec.testServer(
                    TestEndpoints.current.value(for: TestServer.sshTOTP.key), authentication: .key,
                    keyPath: test.key("id_ed25519"))
                try await body(test, spec, prompts(secret, wrongCodes: wrongCodes))
            }
        case .sftpgo:
            try await withSFTPGoAccount { user, secret in
                try await withSSHTestConnection { test in
                    let spec = try ConnectionSpec.testServer(
                        TestEndpoints.current.value(for: TestServer.sshSFTPGo.key), user: user)
                    try await body(test, spec, prompts(secret, wrongCodes: wrongCodes))
                }
            }
        }
    }

    private func prompts(_ secret: String, wrongCodes: Int) throws -> ScriptedPrompts {
        let password = try #require(TestEndpoints.password)
        let key = try base32(secret)
        let given = Recorder<Void>()
        return ScriptedPrompts { question in
            guard question == .oneTimeCode else { return password }
            given.append(())
            let code = oneTimeCode(key, at: Date())
            return digits(given.values.count > wrongCodes ? code : (code + 1) % 1_000_000)
        }
    }
}

/// RFC 6238 with SHA-1, 30 s and six digits.
private func oneTimeCode(_ secret: Data, at time: Date) -> UInt32 {
    let key = secret + Data(count: 64 - secret.count)
    let counter = withUnsafeBytes(of: UInt64(time.timeIntervalSince1970 / 30).bigEndian) { Data($0) }
    let inner = Digest.of(Data(key.map { $0 ^ 0x36 }) + counter, .sha1)
    let code = [UInt8](Digest.of(Data(key.map { $0 ^ 0x5C }) + inner, .sha1))
    let start = Int(code[19] & 0xF)
    return code[start..<start + 4].reduce(0) { $0 << 8 | UInt32($1) } & 0x7FFF_FFFF % 1_000_000
}

private func digits(_ code: UInt32) -> String { String(String(code + 1_000_000).dropFirst()) }

let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

/// RFC 4648, without padding.
private func base32(_ text: String) throws -> Data {
    var (bits, count, bytes) = (UInt32(0), 0, Data())
    for character in text {
        bits = bits << 5 | UInt32(try #require(base32Alphabet.firstIndex(of: character)))
        count += 5
        if count >= 8 {
            count -= 8
            bytes.append(UInt8(truncatingIfNeeded: bits >> count))
        }
    }
    return bytes
}
