import Synchronization
import VFS

/// The questions about a server's certificate, by origin. One request asks for all that share its connection, so the
/// others must not run out of time meanwhile, and learn of a refusal here.
final class HTTPTrustQuestions: Sendable {
    private struct Origin {
        var askers: Set<ObjectIdentifier> = []
        var lastAnswer: SuspendingClock.Instant?
        var refusal: (error: VFSError, at: SuspendingClock.Instant)?
    }

    private let origins = Mutex<[HTTPExchange.Origin: Origin]>([:])

    func open(by asker: AnyObject, at origin: HTTPExchange.Origin) {
        _ = origins.withLock { $0[origin, default: Origin()].askers.insert(ObjectIdentifier(asker)) }
    }

    /// Answered, or the request that asked has ended. Does nothing if it has not asked.
    func close(by asker: AnyObject, at origin: HTTPExchange.Origin) {
        origins.withLock { origins in
            guard origins[origin]?.askers.remove(ObjectIdentifier(asker)) != nil else { return }
            origins[origin]?.lastAnswer = .now
        }
    }

    func refuse(_ error: VFSError, at origin: HTTPExchange.Origin) {
        origins.withLock { $0[origin, default: Origin()].refusal = (error, .now) }
    }

    func isOpen(at origin: HTTPExchange.Origin) -> Bool { origins.withLock { $0[origin]?.askers.isEmpty == false } }
    func lastAnswer(at origin: HTTPExchange.Origin) -> SuspendingClock.Instant? {
        origins.withLock { $0[origin]?.lastAnswer }
    }

    /// The last refusal, if it came after `start`. An earlier one was about another connection.
    func refusal(at origin: HTTPExchange.Origin, since start: SuspendingClock.Instant) -> VFSError? {
        origins.withLock { origins in
            guard let refusal = origins[origin]?.refusal, refusal.at >= start else { return nil }
            return refusal.error
        }
    }
}
