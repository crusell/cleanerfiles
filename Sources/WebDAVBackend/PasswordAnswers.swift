import Diagnostics
import HTTPTransport
import Synchronization
import VFS

/// Answers the challenges of a server. Asks for the password at the first one and keeps it until the server refuses it,
/// or until `drop` (security.md section 5.5).
final class PasswordAnswers: Sendable {
    typealias Ask = @Sendable () async throws -> Secret

    private struct State {
        var ask: Ask?
        /// Shared by the requests that are challenged at the same time.
        var question: Task<Secret, any Error>?
    }

    private let user: String
    private let authentication: WebDAVConfiguration.Authentication
    private let state: Mutex<State>

    init(user: String, authentication: WebDAVConfiguration.Authentication, ask: @escaping Ask) {
        self.user = user
        self.authentication = authentication
        state = Mutex(State(ask: ask))
    }

    var holdsPassword: Bool { state.withLock { $0.question != nil } }

    func answer(_ challenge: HTTPChallenge) async throws -> HTTPChallengeAnswer {
        guard accepts(challenge.method) else { return .otherMethod }
        guard challenge.previousFailures == 0 else {
            // Not tried again, and not kept: the next challenge asks, and whoever answers decides.
            state.withLock { $0.question = nil }
            return .none
        }
        let question = state.withLock { state in
            if state.question == nil, let ask = state.ask { state.question = Task { try await ask() } }
            return state.question
        }
        guard let question else { return .none }
        do {
            return .credential(user: user, password: try await question.value)
        } catch {
            state.withLock { if $0.question == question { $0.question = nil } }
            throw error
        }
    }

    func drop() {
        state.withLock { state in
            state.question?.cancel()
            state.question = nil
            state.ask = nil
        }
    }

    /// Negotiate never, so that the offer of NTLM beside it is tried.
    private func accepts(_ method: HTTPChallenge.Method) -> Bool {
        switch (authentication, method) {
        case (.automatic, .basic), (.automatic, .digest), (.automatic, .ntlm), (.basic, .basic), (.digest, .digest):
            true
        default: false
        }
    }
}
