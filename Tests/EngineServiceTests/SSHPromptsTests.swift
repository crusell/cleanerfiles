import Diagnostics
import EngineProtocol
import SSHTransport
import TestSupport
import Testing
import VFS

@testable import EngineService

@Suite(.tags(.unit), .timeLimit(.minutes(1)))
struct Unit_Engine_SSHPrompts {
    private static let connection = ConnectionID()
    private static let hostKey = HostKeyRequest(
        connection: connection, host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
        state: .unknown)

    private let app = AppDouble()
    private let notices = Recorder<ConnectionNotice>()

    private func prompts(isReconnection: Bool = false) -> ConnectionPrompts {
        ConnectionPrompts(
            connection: Self.connection, broker: PromptBroker(transport: app, clock: ManualClock()),
            isReconnection: isReconnection
        ) { [notices] in notices.append($0) }
    }

    @Test(arguments: [
        (PromptClass.password, "user@example.org's password: ", CredentialKind.password),
        (.keyPassphrase(path: "/keys/a"), "Enter passphrase for key '/keys/a': ", .keyPassphrase),
        (.securityKeyPIN, "Enter PIN for ED25519-SK key /keys/a: ", .oneTimeCode),
        (.oneTimeCode, "(user@example.org) Code: ", .oneTimeCode),
        (.unknown, "jump@example.net's password: ", .oneTimeCode),
    ])
    func aQuestionReachesTheApp(_ question: PromptClass, text: String, kind: CredentialKind) async throws {
        let handler = SSHPrompts(prompts: prompts())
        let task = Task { await handler.answer(question, text: text) }
        let asked = await app.nextQuestion()
        #expect(
            asked.request
                == .needCredential(
                    CredentialRequest(kind: kind, fileSystem: .connection(Self.connection), prompt: text)))
        try app.answer(asked.id, CredentialReply.secret(Secret(bytes: "pw".utf8)))
        let answer = try #require(await task.value)
        #expect(answer.withUnsafeBytes { $0.elementsEqual("pw".utf8) })
    }

    @Test func aRefusalAndABrokenAppGiveNoAnswer() async throws {
        let handler = SSHPrompts(prompts: prompts())
        let refused = Task { await handler.answer(.password, text: "Password:") }
        try app.answer(await app.nextQuestion().id, CredentialReply.cancelled)
        #expect(await refused.value == nil)

        let broken = Task { await handler.answer(.password, text: "Password:") }
        app.fail(await app.nextQuestion().id)
        #expect(await broken.value == nil)
    }

    @Test func whatIsNoQuestionForASecretIsNotSent() async {
        let handler = SSHPrompts(prompts: prompts())
        #expect(await handler.answer(.refusedHostKey, text: "Please type 'yes'") == nil)
        #expect(await handler.answer(.notice, text: "Touch your security key") == nil)
        #expect(app.log.values.isEmpty)
    }

    @Test func aHostKeyIsDecidedByTheApp() async throws {
        let handler = SSHPrompts(prompts: prompts())
        let task = Task { await handler.confirmHostKey(Self.hostKey) }
        let asked = await app.nextQuestion()
        #expect(asked.request == .confirmHostKey(Self.hostKey))
        try app.answer(asked.id, HostKeyDecision.trust)
        #expect(await task.value == .trust)

        let broken = Task { await handler.confirmHostKey(Self.hostKey) }
        app.fail(await app.nextQuestion().id)
        #expect(await broken.value == .cancel)
    }

    @Test func aReconnectionRefusesAHostKeyWithoutAsking() async {
        let prompts = prompts(isReconnection: true)
        #expect(await SSHPrompts(prompts: prompts).confirmHostKey(Self.hostKey) == .cancel)
        #expect(app.log.values.isEmpty)
        #expect(prompts.trustRefusal == .hostKeyRejected)
    }

    @Test func noticesAndUnsavedKeysAreHandedOn() async {
        let prompts = prompts()
        let handler = SSHPrompts(prompts: prompts)
        await handler.notice("Touch your security key")
        #expect(notices.values == [ConnectionNotice(connection: Self.connection, text: "Touch your security key")])
        await handler.hostKeyNotSaved(host: "example.org", port: 2222)
        #expect(prompts.unsavedHostKeys.map(\.host) == ["example.org"])
        #expect(prompts.unsavedHostKeys.map(\.port) == [2222])
        #expect(notices.values.count == 1)
    }
}
