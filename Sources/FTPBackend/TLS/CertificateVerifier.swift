import NIOCore
import NIOSSL
import Synchronization
import VFS

/// Which connection of a session shows the certificate.
package enum CertificateUse: Sendable {
    /// The first login of a session.
    case control
    /// The session logs in again by itself, in the middle of its work: nobody may be asked.
    case reconnection
    case data
}

/// Decides about the chain of a full handshake, in DER form, leaf first. Returning accepts it, throwing refuses it.
package typealias CertificateVerifier = @Sendable (_ chain: [[UInt8]], _ use: CertificateUse) async throws -> Void

/// The decision about the certificate of one connection. Until the verifier has accepted, and whenever the connection
/// ends before that, the certificate is refused.
package final class CertificateCheck: Sendable {
    private struct State {
        /// What the TLS handler waits for. nil before the certificate has come and after the decision.
        var decision: EventLoopPromise<NIOSSLVerificationResult>?
        /// nil once it runs.
        var verify: (@Sendable () async throws -> Void)?
        var task: Task<Void, Never>?
        var refusal: VFSError?
        var isOver = false
    }

    private let state = Mutex(State())
    private let shown: EventLoopPromise<Void>?
    private let accepted: EventLoopPromise<Void>?

    /// With `shown` the verifier waits for `start()` after the certificate has come. Who makes the promises fails them
    /// when the connection ends.
    init(shown: EventLoopPromise<Void>? = nil, accepted: EventLoopPromise<Void>? = nil) {
        self.shown = shown
        self.accepted = accepted
    }

    /// Why the certificate was refused. nil also if the connection ended before the decision.
    var refusal: VFSError? { state.withLock { $0.refusal } }

    /// The certificate has come.
    func ask(
        _ decision: EventLoopPromise<NIOSSLVerificationResult>, _ verify: @escaping @Sendable () async throws -> Void
    ) {
        let isOver = state.withLock { state in
            guard !state.isOver else { return true }
            state.decision = decision
            state.verify = verify
            return false
        }
        if isOver { return decision.succeed(.failed) }
        if let shown { shown.succeed() } else { start() }
    }

    /// Runs the verifier. Does nothing before the certificate has come, and the second time.
    func start() {
        state.withLock { state in
            guard let verify = state.verify else { return }
            state.verify = nil
            state.task = Task {
                do {
                    try await verify()
                    self.decide(nil)
                } catch {
                    self.decide(error as? VFSError ?? .unverifiedCertificate)
                }
            }
        }
    }

    private func decide(_ refusal: VFSError?) {
        let decision = state.withLock { state -> EventLoopPromise<NIOSSLVerificationResult>? in
            // Too late after `end()`.
            guard let decision = state.decision else { return nil }
            state.decision = nil
            state.task = nil
            state.refusal = refusal
            return decision
        }
        guard let decision else { return }
        if refusal == nil { accepted?.succeed() }
        decision.succeed(refusal == nil ? .certificateVerified : .failed)
    }

    /// The connection has ended: cancels the verifier, whose answer no longer counts.
    func end() {
        let (decision, task) = state.withLock { state in
            defer {
                state.isOver = true
                state.decision = nil
                state.verify = nil
                state.task = nil
            }
            return (state.decision, state.task)
        }
        task?.cancel()
        decision?.succeed(.failed)
    }
}
