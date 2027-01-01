import Diagnostics
import Dispatch
import EngineProtocol
import Foundation
import Synchronization
import VFS

private let log = Log(.engineService)

/// Asks the app of one session for secrets and trust decisions (protocols.md section 2.2). Each function returns with
/// the answer of the user. When its task is cancelled, or no answer comes in time, the request is void: the app hears
/// `requestCancelled`, and a later answer is ignored.
final class PromptBroker: Sendable {
    private struct Pending {
        let fail: @Sendable (VFSError) -> Void
        let timer: Task<Void, Never>?
    }

    private let transport: any EngineTransport
    private let clock: any Clock<Duration>
    private let timeout: Duration?
    private let pending = Mutex<[RequestID: Pending]>([:])
    /// Everything for the app goes through here in order, so that `requestCancelled` cannot overtake its request.
    private let queue = DispatchQueue(label: "org.crusell.cleanerfiles.PromptBroker")

    /// Without a `timeout` a question waits as long as the user does, because nothing may close a decision by itself
    /// (ui.md section 8). It still ends with the connection attempt and with the session.
    init(
        transport: any EngineTransport, clock: any Clock<Duration> = ContinuousClock(),
        timeout: Duration? = nil
    ) {
        self.transport = transport
        self.clock = clock
        self.timeout = timeout
    }

    #if DEBUG
        /// For the debug connection.
        func limited(to timeout: Duration) -> PromptBroker {
            PromptBroker(transport: transport, clock: clock, timeout: timeout)
        }
    #endif

    /// Throws `cancelled` when the user cancels.
    func needCredential(_ request: CredentialRequest) async throws -> Secret {
        let reply: CredentialReply = try await ask(.needCredential(request))
        switch reply {
        case .secret(let secret): return secret
        case .cancelled: throw VFSError.cancelled
        }
    }

    func confirmHostKey(_ request: HostKeyRequest) async throws -> HostKeyDecision {
        try await ask(.confirmHostKey(request))
    }

    func confirmCertificate(_ request: CertificateRequest) async throws -> CertificateDecision {
        try await ask(.confirmCertificate(request))
    }

    func certificatePinIsStale(_ connection: ConnectionID) {
        queue.async { [transport] in transport.send(.event(.certificatePinIsStale(connection))) }
    }

    private func ask<Answer: Codable & Sendable>(_ request: EngineRequest) async throws -> Answer {
        let id = RequestID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let timer = timeout.map { timeout in
                    Task { [weak self, clock] in
                        guard (try? await clock.sleep(for: timeout)) != nil else { return }
                        self?.void(id, .authenticationFailed(reason: "The question was not answered in time."))
                    }
                }
                pending.withLock { pending in
                    pending[id] = Pending(fail: { continuation.resume(throwing: $0) }, timer: timer)
                    queue.async { [self] in
                        transport.ask(id, request) { (result: Result<Answer, any Error>) in
                            guard self.take(id) != nil else { return }
                            continuation.resume(with: result.mapError(Self.vfsError))
                        }
                    }
                }
                // The handler below did nothing if it ran before the request was pending.
                if Task.isCancelled { void(id, .cancelled) }
            }
        } onCancel: {
            void(id, .cancelled)
        }
    }

    /// Does nothing when the request has its answer.
    private func void(_ id: RequestID, _ error: VFSError) {
        guard let request = take(id) else { return }
        queue.async { [transport] in transport.send(.event(.requestCancelled(id))) }
        request.fail(error)
    }

    /// Whoever takes a request out finishes it, so nothing finishes twice.
    private func take(_ id: RequestID) -> Pending? {
        let request = pending.withLock { $0.removeValue(forKey: id) }
        request?.timer?.cancel()
        return request
    }

    private static func vfsError(_ error: any Error) -> any Error {
        // The error can quote the answer.
        log.warning("The app did not answer a question: \(.public(String(reflecting: type(of: error))))")
        return VFSError.protocolViolation(detail: "The app gave no answer that can be read.")
    }
}
