import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_ConnectionPrompts {
    private static let connection = ConnectionID()
    private static let hostKey = HostKeyRequest(
        connection: connection, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
        state: .unknown)
    private static let certificate = CertificateRequest(
        connection: connection, host: "example.org", port: 443, chain: [], problem: .notValidNow)
    private static let certificateRefusal = VFSError.certificateRejected(
        reason: "A reconnection does not ask about a certificate.")

    private let clock = ManualClock()
    private let app = AppDouble()
    private let notices = Recorder<ConnectionNotice>()

    private func prompts(isReconnection: Bool = false) -> ConnectionPrompts {
        ConnectionPrompts(
            connection: Self.connection, broker: PromptBroker(transport: app, clock: clock),
            isReconnection: isReconnection
        ) { [notices] in notices.append($0) }
    }

    @Test func aReconnectionNeverAsksForATrustDecision() async {
        let prompts = prompts(isReconnection: true)
        #expect(prompts.trustRefusal == nil)
        await #expect(throws: VFSError.hostKeyRejected) { try await prompts.confirmHostKey(Self.hostKey) }
        #expect(prompts.trustRefusal == .hostKeyRejected)
        await #expect(throws: Self.certificateRefusal) { try await prompts.confirmCertificate(Self.certificate) }
        // The first refusal is the one that stopped the attempt.
        #expect(prompts.trustRefusal == .hostKeyRejected)
        #expect(app.log.values.isEmpty)
    }

    @Test func aReconnectionRefusesACertificate() async {
        let prompts = prompts(isReconnection: true)
        await #expect(throws: Self.certificateRefusal) { try await prompts.confirmCertificate(Self.certificate) }
        #expect(prompts.trustRefusal == Self.certificateRefusal)
        #expect(app.log.values.isEmpty)
    }

    @Test func anExplicitConnectAsks() async throws {
        let prompts = prompts()
        let first = Task { try await prompts.confirmHostKey(Self.hostKey) }
        let hostKey = await app.nextQuestion()
        #expect(hostKey.request == .confirmHostKey(Self.hostKey))
        try app.answer(hostKey.id, HostKeyDecision.trust)
        #expect(try await first.value == .trust)

        let second = Task { try await prompts.confirmCertificate(Self.certificate) }
        let certificate = await app.nextQuestion()
        #expect(certificate.request == .confirmCertificate(Self.certificate))
        try app.answer(certificate.id, CertificateDecision.cancel)
        #expect(try await second.value == .cancel)
        #expect(prompts.trustRefusal == nil)
    }

    @Test(arguments: [false, true])
    func aCredentialIsAskedForInEveryAttempt(isReconnection: Bool) async throws {
        let prompts = prompts(isReconnection: isReconnection)
        let task = Task { try await prompts.needCredential(.password, prompt: "Password:") }
        let question = await app.nextQuestion()
        #expect(
            question.request
                == .needCredential(
                    CredentialRequest(
                        kind: .password, fileSystem: .connection(Self.connection), prompt: "Password:")))
        try app.answer(question.id, CredentialReply.secret(Secret(bytes: "pw".utf8)))
        #expect(try await task.value.withUnsafeBytes { $0.elementsEqual("pw".utf8) })
        #expect(prompts.trustRefusal == nil)
    }

    /// It is no question, so a reconnection says it too. Nothing overtakes it.
    @Test(arguments: [false, true])
    func aStalePinIsReported(isReconnection: Bool) async {
        let prompts = prompts(isReconnection: isReconnection)
        prompts.certificatePinIsStale()
        let task = Task { try await prompts.needCredential(.password, prompt: "Password:") }
        _ = await app.nextQuestion()
        #expect(app.log.values.first == .event(.certificatePinIsStale(Self.connection)))
        #expect(app.log.values.count == 2)
        #expect(prompts.trustRefusal == nil)
        task.cancel()
    }

    @Test func noticesAndUnsavedKeys() {
        let prompts = prompts()
        prompts.notice("Touch your security key")
        #expect(notices.values == [ConnectionNotice(connection: Self.connection, text: "Touch your security key")])
        #expect(prompts.unsavedHostKeys.isEmpty)
        prompts.hostKeyNotSaved(host: "example.org", port: 22)
        prompts.hostKeyNotSaved(host: "jump.example.org", port: 2222)
        #expect(prompts.unsavedHostKeys.map(\.host) == ["example.org", "jump.example.org"])
        #expect(prompts.unsavedHostKeys.map(\.port) == [22, 2222])
    }

    #if DEBUG
        @Test func aLimitedQuestionEndsAfterItsTime() async {
            let prompts = prompts().limited(to: .seconds(2))
            let task = Task { try await prompts.needCredential(.password, prompt: "Password:") }
            _ = await app.nextQuestion()
            await clock.waitForSleeper()
            clock.advance(by: .seconds(2))
            await #expect(throws: VFSError.authenticationFailed(reason: "The question was not answered in time.")) {
                try await task.value
            }
        }

        @Test func theLimitedObjectSharesWhatItNotes() async {
            let original = prompts(isReconnection: true)
            let limited = original.limited(to: .seconds(2))
            await #expect(throws: VFSError.hostKeyRejected) { try await limited.confirmHostKey(Self.hostKey) }
            limited.hostKeyNotSaved(host: "example.org", port: 22)
            #expect(original.trustRefusal == .hostKeyRejected)
            #expect(original.unsavedHostKeys.map(\.host) == ["example.org"])
            #expect(app.log.values.isEmpty)
        }
    #endif
}
