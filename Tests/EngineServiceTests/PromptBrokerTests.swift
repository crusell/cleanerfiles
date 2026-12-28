import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_PromptBroker {
    private static let connection = ConnectionID()
    private static let hostKey = HostKeyRequest(
        connection: connection, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
        state: .unknown)
    private static let certificate = CertificateRequest(
        connection: connection, host: "example.org", port: 443, chain: [], problem: .notValidNow)

    private let clock = ManualClock()
    private let app = AppDouble()
    private let broker: PromptBroker

    init() {
        broker = PromptBroker(transport: app, clock: clock)
    }

    @Test func aDecisionReachesWhoeverAsked() async throws {
        let first = Task { [broker] in try await broker.confirmHostKey(Self.hostKey) }
        let hostKey = await app.nextQuestion()
        let second = Task { [broker] in try await broker.confirmCertificate(Self.certificate) }
        let certificate = await app.nextQuestion()
        #expect(hostKey.request == .confirmHostKey(Self.hostKey))
        #expect(certificate.request == .confirmCertificate(Self.certificate))

        // The later question is answered first.
        try app.answer(certificate.id, CertificateDecision.accept)
        #expect(try await second.value == .accept)
        try app.answer(hostKey.id, HostKeyDecision.connectOnce)
        #expect(try await first.value == .connectOnce)
        #expect(app.cancelled.isEmpty)
        #expect(clock.sleeperCount == 0, "The timers are over")
    }

    @Test func aQuestionWithoutAnAnswerTimesOut() async throws {
        let task = Task { [broker] in try await broker.confirmHostKey(Self.hostKey, timeout: .seconds(5)) }
        let question = await app.nextQuestion()
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(4_999))
        #expect(clock.sleeperCount == 1)
        clock.advance(by: .milliseconds(1))
        await expectAuthenticationFailed { _ = try await task.value }
        #expect(await app.nextCancelled() == question.id)

        try app.answer(question.id, HostKeyDecision.trust)  // too late, and must not trap
        #expect(app.cancelled == [question.id])
    }

    @Test func cancellingTheTaskMakesTheQuestionVoid() async throws {
        let task = Task { [broker] in try await broker.confirmHostKey(Self.hostKey) }
        let question = await app.nextQuestion()
        task.cancel()
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(await app.nextCancelled() == question.id)
        #expect(clock.sleeperCount == 0)
    }

    /// The app must be able to rely on the order.
    @Test func theQuestionOfACancelledTaskIsStillSentFirst() async throws {
        let task = Task { [broker] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await broker.confirmHostKey(Self.hostKey)
        }
        await #expect(throws: VFSError.cancelled) { try await task.value }
        let cancelled = await app.nextCancelled()
        #expect(app.log.values.map(\.isRequest) == [true, false])
        #expect(await app.nextQuestion().id == cancelled)
    }

    @Test func anAppThatHasGoneFailsTheQuestion() async throws {
        let task = Task { [broker] in try await broker.confirmHostKey(Self.hostKey) }
        app.fail(await app.nextQuestion().id)
        do {
            _ = try await task.value
            Issue.record("There was no answer")
        } catch VFSError.protocolViolation {
        }
        #expect(app.cancelled.isEmpty)
    }

    private func expectAuthenticationFailed(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("There was no answer")
        } catch VFSError.authenticationFailed {
        } catch {
            Issue.record("\(error)")
        }
    }
}

/// The reply is the only message with a secret. It goes through the coding that XPC uses for `Message`.
@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_CredentialReply {
    private static let request = CredentialRequest(
        kind: .password, fileSystem: .connection(ConnectionID()), prompt: "Password:")

    private let app = AppDouble()

    @Test(arguments: [Data(), Data("canary-secret".utf8), Data([0, 0xFF, 0x0A])])
    func aSecretArrivesAsASecret(_ bytes: Data) async throws {
        let broker = PromptBroker(transport: app)
        let task = Task { try await broker.needCredential(Self.request) }
        let question = await app.nextQuestion()
        #expect(question.request == .needCredential(Self.request))
        try app.answer(question.id, CredentialReply.secret(Secret(bytes: bytes)))
        let secret: Secret = try await task.value
        #expect(secret.withUnsafeBytes { Data($0) } == bytes)
        #expect(!"\(secret)".contains("canary"))
        #expect(!"\(app.log.values)".contains("canary"), "Nothing that the engine sent has it")
    }

    @Test func aCancelledSheetIsCancelled() async throws {
        let broker = PromptBroker(transport: app)
        let task = Task { try await broker.needCredential(Self.request) }
        try app.answer(await app.nextQuestion().id, CredentialReply.cancelled)
        await #expect(throws: VFSError.cancelled) { try await task.value }
        #expect(app.cancelled.isEmpty, "The question had its answer")
    }

    #if DEBUG
        @Test(arguments: [(DebugConnection.password, true), ("wrong", false)])
        func onlyTheRightPasswordOpensTheDebugConnection(_ password: String, _ isRight: Bool) async throws {
            let backends = BackendRegistry()
            let spec = DebugConnection.spec(.init(prompts: [.credential]))
            let task = Task { [app] in try await backends.connect(spec, prompts: PromptBroker(transport: app)) }
            try app.answer(await app.nextQuestion().id, CredentialReply.secret(Secret(bytes: password.utf8)))
            if isRight {
                try await task.value
                _ = try backends.fileSystem(.connection(spec.id))
            } else {
                await #expect(throws: VFSError.authenticationFailed(reason: "The password is wrong.")) {
                    try await task.value
                }
                #expect(throws: VFSError.connectionLost) { try backends.fileSystem(.connection(spec.id)) }
            }
        }
    #endif
}
