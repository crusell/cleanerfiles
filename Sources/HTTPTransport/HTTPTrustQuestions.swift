import Synchronization
import VFS

/// The questions about a server's certificate, by origin. One request asks for all that share its connection, so the
/// others must not run out of time meanwhile, and learn of a refusal here.
final class HTTPTrustQuestions: Sendable {
    private struct Origin {
        var open = 0
        var lastAnswer: SuspendingClock.Instant?
        var refusal: VFSError?
    }

    private let origins = Mutex<[HTTPExchange.Origin: Origin]>([:])

    func ask(at origin: HTTPExchange.Origin) {
        origins.withLock { $0[origin, default: Origin()].open += 1 }
    }

    func answer(at origin: HTTPExchange.Origin, refusal: VFSError?) {
        origins.withLock { origins in
            origins[origin]?.open -= 1
            origins[origin]?.lastAnswer = .now
            origins[origin]?.refusal = refusal
        }
    }

    func isOpen(at origin: HTTPExchange.Origin) -> Bool { origins.withLock { ($0[origin]?.open ?? 0) > 0 } }
    func lastAnswer(at origin: HTTPExchange.Origin) -> SuspendingClock.Instant? {
        origins.withLock { $0[origin]?.lastAnswer }
    }
    func refusal(at origin: HTTPExchange.Origin) -> VFSError? { origins.withLock { $0[origin]?.refusal } }
}
