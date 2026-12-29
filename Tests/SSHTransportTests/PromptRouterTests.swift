import Diagnostics
import Foundation
import Synchronization
import Testing
import VFS

@testable import SSHTransport

/// Answers every question with `reply`, or waits for `release`. For a host key the text names the decision. `opened` has
/// an element for every call.
private final class ScriptedHandler: SSHPromptHandler {
    enum Reply: Sendable {
        case text(String)
        case refuse
        case wait
    }

    private struct Calls {
        var questions: [(question: PromptClass, text: String)] = []
        var notices: [String] = []
        var hostKeys: [HostKeyRequest] = []
    }

    private let reply: Reply
    private let calls = Mutex(Calls())
    private let releases = AsyncStream.makeStream(of: String.self)
    let opened = AsyncStream.makeStream(of: Void.self)

    init(_ reply: Reply) { self.reply = reply }

    var questions: [(question: PromptClass, text: String)] { calls.withLock { $0.questions } }
    var notices: [String] { calls.withLock { $0.notices } }
    var hostKeys: [HostKeyRequest] { calls.withLock { $0.hostKeys } }

    func release(_ answer: String) { releases.continuation.yield(answer) }

    func waitForACall() async {
        var iterator = opened.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func answer(_ question: PromptClass, text: String) async -> Secret? {
        calls.withLock { $0.questions.append((question, text)) }
        return await answer().map { Secret(bytes: Array($0.utf8)) }
    }

    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
        calls.withLock { $0.hostKeys.append(request) }
        return await answer().flatMap(HostKeyDecision.init) ?? .cancel
    }

    func hostKeyNotSaved(host: String, port: UInt16) async {}

    private func answer() async -> String? {
        opened.continuation.yield()
        switch reply {
        case .text(let text): return text
        case .refuse: return nil
        case .wait:
            // A cancelled task ends the iteration.
            var iterator = releases.stream.makeAsyncIterator()
            return await iterator.next()
        }
    }

    func notice(_ text: String) async {
        calls.withLock { $0.notices.append(text) }
        opened.continuation.yield()
    }
}

private let password = "alice@host.example's password: "
private let code = "(alice@host.example) Verification code: "
private let fingerprint = "SHA256:yN9o18sPSRwrzL7zZwAk7fnrOt84Oc6y7TEhXSr9pVw"

private func hostKey(_ host: String = "host.example (192.0.2.1)") -> String {
    """
    The authenticity of host '\(host)' can't be established.
    ED25519 key fingerprint is: \(fingerprint)
    This key is not known by any other names.
    Are you sure you want to continue connecting (yes/no/[fingerprint])?\u{20}
    """
}

private func router(_ handler: ScriptedHandler) throws -> SSHPromptRouter {
    let target = try #require(SSHResolvedHost(output: "user alice\nhostname host.example", homeDirectory: "/h"))
    return SSHPromptRouter(
        classifier: PromptClassifier(target: target, authentication: .password), handler: handler,
        hostKeys: HostKeyFlow(
            connection: UUID(), store: KnownHostsStore(path: "/nonexistent/known_hosts"),
            scratchPath: "/nonexistent/scratch", homeDirectory: "/nonexistent", handler: handler))
}

private func prompt(_ text: String, hint: String? = nil) -> AskpassPrompt {
    AskpassPrompt(text: Data(text.utf8), hint: hint.map { Data($0.utf8) })
}

private func text(_ secret: Secret?) -> String? {
    secret?.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
}

@Suite(.tags(.unit, .ssh), .timeLimit(.minutes(1))) struct Unit_SSH_PromptRouting {
    @Test func aQuestionReachesTheHandlerWithItsClass() async throws {
        let handler = ScriptedHandler(.text("secret"))
        let router = try router(handler)
        #expect(text(await router.answer(prompt(password))) == "secret")
        #expect(handler.questions.map(\.question) == [.password])
        #expect(handler.questions.map(\.text) == [password])
        #expect(router.refusal == nil)
    }

    @Test func theTextIsCleaned() async throws {
        let handler = ScriptedHandler(.text("1"))
        _ = await (try router(handler)).answer(prompt("(alice@host.example) one\ntwo \u{202E}: "))
        #expect(handler.questions.map(\.text) == ["(alice@host.example) one\\u{0A}two \\u{202E}: "])
    }

    @Test func aNoticeWaitsUntilItIsCancelled() async throws {
        let handler = ScriptedHandler(.refuse)
        let router = try router(handler)
        let returned = Mutex(false)
        let notice = Task {
            let answer = await router.answer(prompt("Touch your key\n", hint: "none"))
            returned.withLock { $0 = true }
            return text(answer)
        }
        await handler.waitForACall()
        #expect(handler.notices == ["Touch your key\\u{0A}"])
        #expect(!router.isWaitingForAnswer)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!returned.withLock { $0 })
        notice.cancel()
        #expect(await notice.value == nil)
        #expect(router.refusal == nil)
        #expect(handler.questions.isEmpty)
    }

    @Test func anOpenNoticeBlocksNoOtherPrompt() async throws {
        let handler = ScriptedHandler(.text("123456"))
        let router = try router(handler)
        let notice = Task { _ = await router.answer(prompt("Touch your key", hint: "none")) }
        await handler.waitForACall()
        #expect(text(await router.answer(prompt(code))) == "123456")
        notice.cancel()
        await notice.value
    }

    @Test func theQuestionAfterAWrongFingerprintIsAnsweredWithNo() async throws {
        let handler = ScriptedHandler(.text("yes"))
        let router = try router(handler)
        let answer = await router.answer(prompt("Please type 'yes', 'no' or the fingerprint: "))
        #expect(text(answer) == "no")
        #expect(handler.questions.isEmpty)
        #expect(handler.hostKeys.isEmpty)
        #expect(router.refusal == .hostKeyRejected)
        #expect(!router.hasApprovedEveryHostKey)
    }

    /// Never `yes`.
    @Test(arguments: [("trust", fingerprint), ("connectOnce", "no"), ("replace", "no"), ("cancel", "no")])
    func aHostKeyIsAnsweredWithItsFingerprintOrNo(decision: String, expected: String) async throws {
        let handler = ScriptedHandler(.text(decision))
        let router = try router(handler)
        #expect(router.hasApprovedEveryHostKey)
        #expect(text(await router.answer(prompt(hostKey()))) == expected)
        #expect(handler.hostKeys.map(\.host) == ["host.example"])
        #expect(handler.hostKeys.map(\.port) == [22])
        #expect(handler.hostKeys.map(\.fingerprint) == [fingerprint])
        #expect(handler.questions.isEmpty)
        #expect(router.refusal == (expected == "no" ? .hostKeyRejected : nil))
        #expect(router.hasApprovedEveryHostKey == (expected != "no"))
    }

    @Test func aHostKeyOfAnUnreadableNameIsRefused() async throws {
        let handler = ScriptedHandler(.text("trust"))
        let router = try router(handler)
        #expect(text(await router.answer(prompt(hostKey("a,b (192.0.2.1)")))) == "no")
        #expect(handler.hostKeys.isEmpty)
        #expect(router.refusal == .hostKeyRejected)
    }

    @Test func nothingIsAskedAfterARefusedHostKey() async throws {
        let handler = ScriptedHandler(.text("cancel"))
        let router = try router(handler)
        for _ in 1...2 { #expect(text(await router.answer(prompt(hostKey()))) == "no") }
        #expect(text(await router.answer(prompt(password))) == nil)
        #expect(handler.hostKeys.count == 1)
        #expect(handler.questions.isEmpty)
        #expect(router.refusal == .hostKeyRejected)
    }

    /// `ssh` takes the end of the question as a "no", so what it prints then must not be read.
    @Test func aCancelledHostKeyIsNoRefusalAndNotApproved() async throws {
        let handler = ScriptedHandler(.wait)
        let router = try router(handler)
        let question = Task { text(await router.answer(prompt(hostKey()))) }
        await handler.waitForACall()
        #expect(!router.hasApprovedEveryHostKey)
        question.cancel()
        #expect(await question.value == nil)
        #expect(router.refusal == nil)
        #expect(!router.hasApprovedEveryHostKey)
        #expect(!router.isWaitingForAnswer)
    }

    @Test func aRefusalIsRememberedAndNothingMoreIsAsked() async throws {
        let handler = ScriptedHandler(.refuse)
        let router = try router(handler)
        #expect(text(await router.answer(prompt(password))) == nil)
        #expect(router.refusal == .cancelled)
        // `ssh` asks again before it is stopped.
        #expect(text(await router.answer(prompt(password))) == nil)
        #expect(handler.questions.count == 1)
    }

    @Test func aCancelledQuestionIsNoRefusal() async throws {
        let handler = ScriptedHandler(.wait)
        let router = try router(handler)
        let question = Task { text(await router.answer(prompt(password))) }
        await handler.waitForACall()
        question.cancel()
        #expect(await question.value == nil)
        #expect(router.refusal == nil)
        #expect(!router.isWaitingForAnswer)
    }

    @Test(arguments: [(code, "123456", "123456"), (hostKey(), "trust", fingerprint)])
    func itWaitsForAnAnswerOnlyWhileAQuestionIsOpen(question: String, reply: String, answer: String) async throws {
        let handler = ScriptedHandler(.wait)
        let router = try router(handler)
        #expect(!router.isWaitingForAnswer)
        let asked = Task { text(await router.answer(prompt(question))) }
        await handler.waitForACall()
        #expect(router.isWaitingForAnswer)
        handler.release(reply)
        #expect(await asked.value == answer)
        #expect(!router.isWaitingForAnswer)
        #expect(router.refusal == nil)
    }
}
