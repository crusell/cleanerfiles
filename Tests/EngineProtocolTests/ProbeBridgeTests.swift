// Only debug builds have the probe bridge, and the Perf tier builds all tests in release (testing.md section 18).
#if DEBUG
    import EngineProtocol
    import Foundation
    import Testing
    import VFS

    /// The questions of the engine and the answers of a test, as they cross the pipes of `EngineProbe serve`.
    struct Unit_Engine_ProbeBridge {
        static let questions: [EngineRequest] = [
            .needCredential(
                CredentialRequest(kind: .keyPassphrase, fileSystem: .connection(ConnectionID()), prompt: "a\nb")),
            .confirmHostKey(
                HostKeyRequest(
                    connection: ConnectionID(), host: "127.0.0.1", port: 2222, keyType: "ssh-ed25519",
                    fingerprint: "SHA256:abc", state: .unknown)),
            .confirmCertificate(
                CertificateRequest(
                    connection: ConnectionID(), host: "example.invalid", port: 443,
                    chain: [
                        CertificateSummary(
                            subject: "subject", issuer: "issuer", notBefore: Date(timeIntervalSince1970: 0),
                            notAfter: Date(timeIntervalSince1970: 1), sha256: Data([1, 2]))
                    ], problem: .untrustedIssuer)),
        ]

        @Test(arguments: questions)
        func aQuestionSurvivesOneLineOfJSON(question: EngineRequest) throws {
            let answer = ProbeAnswer(id: RequestID(), content: .question(question))
            #expect(try Self.throughOneLine(answer) == answer)
        }

        @Test(arguments: [
            ProbeUserAnswer.secret(Data([0, 10, 255])), .noSecret, .hostKey(.trust), .hostKey(.cancel),
            .certificate(.accept), .certificate(.cancel),
        ])
        func anAnswerSurvivesOneLineOfJSON(answer: ProbeUserAnswer) throws {
            let command = ProbeCommand(id: RequestID(), call: .answer(RequestID(), answer))
            #expect(try Self.throughOneLine(command) == command)
        }

        @Test func aDisconnectSurvivesOneLineOfJSON() throws {
            let command = ProbeCommand(id: RequestID(), call: .disconnect(ConnectionID()))
            #expect(try Self.throughOneLine(command) == command)
        }

        private static func throughOneLine<Value: Codable>(_ value: Value) throws -> Value {
            let line = try JSONEncoder().encode(value)
            #expect(!line.contains(UInt8(ascii: "\n")))
            return try JSONDecoder().decode(Value.self, from: line)
        }
    }
#endif
