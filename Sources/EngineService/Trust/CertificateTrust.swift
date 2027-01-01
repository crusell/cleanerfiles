import CryptoKit
import Diagnostics
import Foundation
import Security
import Synchronization
import VFS

private let log = Log(.engineService)

/// Decides whether the certificate of a server is accepted (security.md section 7.2), for every backend with TLS.
/// One per `BackendLink`, kept over its reconnections. Bound to one connection, host and port.
final class CertificateTrust: Sendable {
    typealias Evaluate = @Sendable (_ chain: [Data], _ host: String) async throws -> CertificateEvaluation

    /// Leaf certificates by the SHA-256 of their DER form.
    private struct State {
        /// What came with `connect`. It can have any length, and then matches nothing.
        var pin: Data?
        /// By the user, here. It takes the place of the pin, and of the one accepted before. Only these two excuse a
        /// failed evaluation.
        var userAccepted: Data?
        /// Every leaf that `verify` let through, for the data connections of all sessions of the link. One that the
        /// system trusted once is not excused when it fails later, for example because it has expired.
        var letThrough: Set<Data> = []
    }

    private static let timeLimit = Duration.seconds(15)

    private let connection: ConnectionID
    private let host: String
    private let port: UInt16
    private let clock: any Clock<Duration>
    private let evaluate: Evaluate
    private let state: Mutex<State>

    init(
        connection: ConnectionID, host: String, port: UInt16, pin: Data?,
        clock: any Clock<Duration> = ContinuousClock(),
        evaluate: @escaping Evaluate = { try await SystemTrust().evaluate($0, host: $1) }
    ) {
        self.connection = connection
        self.host = host
        self.port = port
        self.clock = clock
        self.evaluate = evaluate
        state = Mutex(State(pin: pin))
    }

    /// A full check. DER, leaf first. Throws only `VFSError`. Without `prompts` it asks nobody and refuses instead.
    func verify(_ chain: [Data], prompts: ConnectionPrompts?) async throws {
        guard let leaf = chain.first, SecCertificateCreateWithData(nil, leaf as CFData) != nil else {
            throw Self.refusal("The server sent no certificate that can be read.")
        }
        let hash = Self.hash(leaf)
        do {
            try await decide(chain, hash, prompts)
            _ = state.withLock { $0.letThrough.insert(hash) }
        } catch let error as VFSError where error == .cancelled || error == .timedOut {
            // Says nothing about the leaf, which another session can be using.
            throw error
        } catch {
            _ = state.withLock { $0.letThrough.remove(hash) }
            throw error
        }
    }

    /// For a data connection: any leaf that `verify` has let through in this object, for whatever reason. Never
    /// evaluates and never asks.
    func verifyDataConnection(_ chain: [Data]) throws {
        guard let leaf = chain.first, state.withLock({ $0.letThrough.contains(Self.hash(leaf)) }) else {
            throw Self.refusal("The data connection has another certificate.")
        }
    }

    /// Returns when the leaf is accepted.
    private func decide(_ chain: [Data], _ leaf: Data, _ prompts: ConnectionPrompts?) async throws {
        let evaluation = try await evaluateInTime(chain)
        let failures = evaluation.failures
        if failures.isEmpty {
            // Without `prompts` nobody would hear of it, so a later call with them still finds the pin.
            if let prompts, state.withLock({ $0.pin.take() }) != nil { prompts.certificatePinIsStale() }
            return
        }

        // Before the pin: these have no exception.
        if failures.contains(.revoked) { throw Self.refusal("The certificate is revoked.") }
        if failures.contains(.other) { throw Self.refusal("The certificate has a fault that cannot be excused.") }
        if isAmazonEndpoint { throw Self.refusal("The certificate of an Amazon endpoint is not trusted.") }

        let (isExcused, hasOther) = state.withLock { state in
            (state.pin == leaf || state.userAccepted == leaf, state.pin != nil || state.userAccepted != nil)
        }
        if isExcused { return }

        let problem: CertificateProblem =
            if hasOther {
                .pinChanged
            } else if failures.contains(.untrustedIssuer) {
                .untrustedIssuer
            } else if failures.contains(.hostNameMismatch) {
                .hostNameMismatch
            } else {
                .notValidNow
            }
        guard let prompts else { throw Self.refusal("The certificate is not trusted.") }
        let request = CertificateRequest(
            connection: connection, host: host, port: port, chain: evaluation.chain, problem: problem)
        // In a reconnection this throws, and the attempt ends with that error.
        guard try await prompts.confirmCertificate(request) == .accept else {
            throw Self.refusal("The certificate was not accepted.")
        }
        state.withLock {
            $0.userAccepted = leaf
            $0.pin = nil
        }
    }

    /// Not a task group, which would wait for an evaluation that does not end.
    private func evaluateInTime(_ chain: [Data]) async throws -> CertificateEvaluation {
        let (results, sink) = AsyncStream.makeStream(of: Result<CertificateEvaluation, VFSError>.self)
        let work = Task { [evaluate, host] in
            do {
                sink.yield(.success(try await evaluate(chain, host)))
            } catch {
                sink.yield(.failure(Self.refusal("The certificate could not be evaluated.")))
            }
        }
        let timer = Task { [clock] in
            try await clock.sleep(for: Self.timeLimit)
            log.warning("A server certificate could not be evaluated in time")
            // Not a refusal, which would end every further try.
            sink.yield(.failure(.timedOut))
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        // Without a result this task was cancelled.
        guard let result = await results.first(where: { _ in true }), !Task.isCancelled else {
            throw VFSError.cancelled
        }
        return try result.get()
    }

    private var isAmazonEndpoint: Bool {
        let name = host.hasSuffix(".") ? host.dropLast() : host[...]
        return name.lowercased().hasSuffix(".amazonaws.com")
    }

    private static func hash(_ certificate: Data) -> Data { Data(SHA256.hash(data: certificate)) }

    /// `reason` is a fixed text, never one with a name or a host.
    private static func refusal(_ reason: StaticString) -> VFSError {
        log.warning("A server certificate was refused: \(.public("\(reason)"))")
        return .certificateRejected(reason: "\(reason)")
    }
}
