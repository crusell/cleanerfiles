import Diagnostics
import Foundation
import Synchronization

/// Takes the prompts of one connection attempt, those of a jump host's `ssh` included, to the handler
/// (protocols.md section 3.3). Neither a prompt nor an answer is ever logged.
final class SSHPromptRouter: Sendable {
    private struct State {
        /// Sees the prompts one at a time, in the order of arrival (security.md section 5.7).
        var classifier: PromptClassifier
        var openQuestions = 0
        var wasRefused = false
    }

    private let state: Mutex<State>
    private let handler: any SSHPromptHandler

    init(classifier: PromptClassifier, handler: any SSHPromptHandler) {
        state = Mutex(State(classifier: classifier))
        self.handler = handler
    }

    /// The user refused a question. The attempt has to stop, because `ssh` would ask again.
    var wasRefused: Bool { state.withLock { $0.wasRefused } }

    /// A question other than a notice is open, so time does not count for the authentication timeout.
    var isWaitingForAnswer: Bool { state.withLock { $0.openQuestions > 0 } }

    /// The handler of `AskpassServer`.
    func answer(_ prompt: AskpassPrompt) async -> Secret? {
        let question = state.withLock { $0.classifier.classify(prompt) }
        let text = ServerText.cleaned(String(decoding: prompt.text, as: UTF8.self))
        switch question {
        case .refusedHostKey:
            return Secret(bytes: "no".utf8)
        case .notice:
            await handler.notice(text)
            // Any reply would end `cfm-askpass`. `ssh` ends it when the notice is over, which cancels this task.
            while !Task.isCancelled { try? await Task.sleep(for: .seconds(3600)) }
            return nil
        case .password, .keyPassphrase, .hostKey, .securityKeyPIN, .oneTimeCode, .unknown:
            return await ask(question, text: text)
        }
    }

    private func ask(_ question: PromptClass, text: String) async -> Secret? {
        // After a refusal `ssh` may ask again before it is stopped, and the user must not see that.
        let isAsked = state.withLock { state in
            guard !state.wasRefused else { return false }
            state.openQuestions += 1
            return true
        }
        guard isAsked else { return nil }
        let answer = await handler.answer(question, text: text)
        // A question that was cancelled got no answer from the user, so it is no refusal.
        let isRefusal = answer == nil && !Task.isCancelled
        state.withLock { state in
            state.openQuestions -= 1
            if isRefusal { state.wasRefused = true }
        }
        return answer
    }
}
