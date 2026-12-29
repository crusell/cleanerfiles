import EngineProtocol
import Synchronization
import VFS

/// Answers the questions of the engine (architecture.md section 5). The task of a call is cancelled when its request is
/// void: the engine has sent `requestCancelled`, or the session is over. The answer is then ignored, but the call must
/// still return soon.
public protocol EngineRequestHandler: Sendable {
    func needCredential(_ request: CredentialRequest) async -> CredentialReply
    func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision
    func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision
}

enum EngineRequestAnswer: Sendable {
    case credential(CredentialReply)
    case hostKey(HostKeyDecision)
    case certificate(CertificateDecision)
}

/// The questions of one session that wait for an answer.
final class EngineRequests: Sendable {
    private struct State {
        var tasks: [RequestID: Task<Void, Never>] = [:]
        var hasEnded = false
    }

    private let handler: any EngineRequestHandler
    private let state = Mutex(State())

    init(handler: any EngineRequestHandler) {
        self.handler = handler
    }

    /// Returns at once. `answer` is called exactly once, also for a request that is void, because XPC ends a session
    /// only when nothing is outstanding.
    func receive(
        _ id: RequestID, _ request: EngineRequest, answer: @escaping @Sendable (EngineRequestAnswer) -> Void
    ) {
        state.withLock { state in
            // A task that finishes at once waits for this lock before it removes itself.
            let task = Task { [self, handler] in
                switch request {
                case .needCredential(let request):
                    let reply = await handler.needCredential(request)
                    // Nobody waits for the secret of a void question, so it stays here.
                    answer(.credential(Task.isCancelled ? .cancelled : reply))
                case .confirmHostKey(let request): answer(.hostKey(await handler.confirmHostKey(request)))
                case .confirmCertificate(let request): answer(.certificate(await handler.confirmCertificate(request)))
                }
                self.state.withLock { $0.tasks[id] = nil }
            }
            if state.hasEnded { task.cancel() } else { state.tasks[id] = task }
        }
    }

    func cancel(_ id: RequestID) {
        state.withLock { $0.tasks[id] }?.cancel()
    }

    /// The session is over.
    func end() {
        let tasks = state.withLock { state in
            state.hasEnded = true
            return Array(state.tasks.values)
        }
        for task in tasks { task.cancel() }
    }
}
