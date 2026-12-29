import Diagnostics
import Foundation
import Synchronization
import Testing

@testable import SSHTransport

/// Answers every question with `reply`, or waits for `release`. `opened` has an element for every call.
private final class ScriptedHandler: SSHPromptHandler {
    enum Reply: Sendable {
        case text(String)
        case refuse
        case wait
    }

    private struct Calls {
        var questions: [(question: PromptClass, text: String)] = []
        var notices: [String] = []
    }

    private let reply: Reply
    private let calls = Mutex(Calls())
    private let releases = AsyncStream.makeStream(of: String.self)
    let opened = AsyncStream.makeStream(of: Void.self)

    init(_ reply: Reply) { self.reply = reply }

    var questions: [(question: PromptClass, text: String)] { calls.withLock { $0.questions } }
    var notices: [String] { calls.withLock { $0.notices } }

    func release(_ answer: String) { releases.continuation.yield(answer) }

    func waitForACall() async {
        var iterator = opened.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func answer(_ question: PromptClass, text: String) async -> Secret? {
        calls.withLock { $0.questions.append((question, text)) }
        opened.continuation.yield()
        switch reply {
        case .text(let text): return Secret(bytes: Array(text.utf8))
        case .refuse: return nil
        case .wait:
            // A cancelled task ends the iteration.
            var iterator = releases.stream.makeAsyncIterator()
            return await iterator.next().map { Secret(bytes: Array($0.utf8)) }
        }
    }

    func notice(_ text: String) async {
        calls.withLock { $0.notices.append(text) }
        opened.continuation.yield()
    }
}

private let password = "alice@host.example's password: "
private let code = "(alice@host.example) Verification code: "

private func router(_ handler: ScriptedHandler) throws -> SSHPromptRouter {
    let target = try #require(SSHResolvedHost(output: "user alice\nhostname host.example", homeDirectory: "/h"))
    return SSHPromptRouter(
        classifier: PromptClassifier(target: target, authentication: .password), handler: handler)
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
        #expect(!router.wasRefused)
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
        #expect(!router.wasRefused)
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
        #expect(!router.wasRefused)
    }

    @Test func aRefusalIsRememberedAndNothingMoreIsAsked() async throws {
        let handler = ScriptedHandler(.refuse)
        let router = try router(handler)
        #expect(text(await router.answer(prompt(password))) == nil)
        #expect(router.wasRefused)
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
        #expect(!router.wasRefused)
        #expect(!router.isWaitingForAnswer)
    }

    @Test func itWaitsForAnAnswerOnlyWhileAQuestionIsOpen() async throws {
        let handler = ScriptedHandler(.wait)
        let router = try router(handler)
        #expect(!router.isWaitingForAnswer)
        let question = Task { text(await router.answer(prompt(code))) }
        await handler.waitForACall()
        #expect(router.isWaitingForAnswer)
        handler.release("123456")
        #expect(await question.value == "123456")
        #expect(!router.isWaitingForAnswer)
        #expect(!router.wasRefused)
    }
}
