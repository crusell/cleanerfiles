import Diagnostics
import Foundation
import Synchronization
import VFS

/// Takes the prompts of one connection attempt, those of a jump host's `ssh` included, to the handler
/// (protocols.md section 3.3). Neither a prompt nor an answer is ever logged.
final class SSHPromptRouter: Sendable {
    private struct State {
        /// Sees the prompts one at a time, in the order of arrival (security.md section 5.7).
        var classifier: PromptClassifier
        var openQuestions = 0
        var refusal: VFSError?
        /// Questions about a host key, open ones included, that `ssh` got no approval for.
        var unapprovedHostKeys = 0
    }

    private let state: Mutex<State>
    private let handler: any SSHPromptHandler
    private let hostKeys: HostKeyFlow

    init(classifier: PromptClassifier, handler: any SSHPromptHandler, hostKeys: HostKeyFlow) {
        state = Mutex(State(classifier: classifier))
        self.handler = handler
        self.hostKeys = hostKeys
    }

    /// The error of the attempt after a refusal: `hostKeyRejected` for a host key, otherwise `cancelled`. The attempt has
    /// to stop, because `ssh` would ask again.
    var refusal: VFSError? { state.withLock { $0.refusal } }

    /// A question other than a notice is open, so time does not count for the authentication timeout.
    var isWaitingForAnswer: Bool { state.withLock { $0.openQuestions > 0 } }

    /// Otherwise `ssh` ends with the same line as after a changed key, and a server's banner could supply the lines
    /// before it.
    var hasApprovedEveryHostKey: Bool { state.withLock { $0.unapprovedHostKeys == 0 } }

    /// The handler of `AskpassServer`.
    func answer(_ prompt: AskpassPrompt) async -> Secret? {
        let question = state.withLock { state in
            let question = state.classifier.classify(prompt)
            switch question {
            case .refusedHostKey:
                state.unapprovedHostKeys += 1
                state.refusal = state.refusal ?? .hostKeyRejected
            case .hostKey: state.unapprovedHostKeys += 1
            default: break
            }
            return question
        }
        let text = ServerText.cleaned(String(decoding: prompt.text, as: UTF8.self))
        switch question {
        case .refusedHostKey:
            return Secret(bytes: "no".utf8)
        case .hostKey(let question):
            let fingerprint = await ask(refusal: .hostKeyRejected) { await hostKeys.answer(question) }
            guard let fingerprint else { return Task.isCancelled ? nil : Secret(bytes: "no".utf8) }
            state.withLock { $0.unapprovedHostKeys -= 1 }
            // Not `yes`: ssh takes a fingerprint only when it is that of the offered key.
            return Secret(bytes: fingerprint.utf8)
        case .notice:
            await handler.notice(text)
            // Any reply would end `cfm-askpass`. `ssh` ends it when the notice is over, which cancels this task.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            return nil
        case .password, .keyPassphrase, .securityKeyPIN, .oneTimeCode, .unknown:
            return await ask(refusal: .cancelled) { await handler.answer(question, text: text) }
        }
    }

    /// `question` returns nil when the user refuses.
    private func ask<Answer>(refusal: VFSError, _ question: () async -> Answer?) async -> Answer? {
        // After a refusal `ssh` may ask again before it is stopped, and the user must not see that.
        let isAsked = state.withLock { state in
            guard state.refusal == nil else { return false }
            state.openQuestions += 1
            return true
        }
        guard isAsked else { return nil }
        let answer = await question()
        // A question that was cancelled got no answer from the user, so it is no refusal.
        let isRefusal = answer == nil && !Task.isCancelled
        state.withLock { state in
            state.openQuestions -= 1
            if isRefusal { state.refusal = state.refusal ?? refusal }
        }
        return answer
    }
}
