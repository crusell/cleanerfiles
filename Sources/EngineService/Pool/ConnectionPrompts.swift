import Diagnostics
import EngineProtocol
import Synchronization
import VFS

/// The questions of one connection attempt.
final class ConnectionPrompts: Sendable {
    /// What the attempt notes, shared with the object that `limited(to:)` returns.
    private final class Notes: Sendable {
        struct State {
            var trustRefusal: VFSError?
            var unsavedHostKeys: [(host: String, port: UInt16)] = []
        }

        let state = Mutex(State())
    }

    private let connection: ConnectionID
    private let broker: PromptBroker
    private let isReconnection: Bool
    private let sendNotice: @Sendable (ConnectionNotice) -> Void
    private let notes: Notes

    convenience init(
        connection: ConnectionID, broker: PromptBroker, isReconnection: Bool,
        sendNotice: @escaping @Sendable (ConnectionNotice) -> Void
    ) {
        self.init(connection, broker, isReconnection, sendNotice, Notes())
    }

    private init(
        _ connection: ConnectionID, _ broker: PromptBroker, _ isReconnection: Bool,
        _ sendNotice: @escaping @Sendable (ConnectionNotice) -> Void, _ notes: Notes
    ) {
        self.connection = connection
        self.broker = broker
        self.isReconnection = isReconnection
        self.sendNotice = sendNotice
        self.notes = notes
    }

    /// Asked in a reconnection too (protocols.md section 2.3 rule 4).
    func needCredential(_ kind: CredentialKind, prompt: String) async throws -> Secret {
        try await broker.needCredential(
            CredentialRequest(kind: kind, fileSystem: .connection(connection), prompt: prompt))
    }

    func confirmHostKey(_ request: HostKeyRequest) async throws -> HostKeyDecision {
        try refuseInReconnection(.hostKeyRejected)
        return try await broker.confirmHostKey(request)
    }

    func confirmCertificate(_ request: CertificateRequest) async throws -> CertificateDecision {
        try refuseInReconnection(.certificateRejected(reason: "A reconnection does not ask about a certificate."))
        return try await broker.confirmCertificate(request)
    }

    func notice(_ text: String) {
        sendNotice(ConnectionNotice(connection: connection, text: text))
    }

    func hostKeyNotSaved(host: String, port: UInt16) {
        notes.state.withLock { $0.unsavedHostKeys.append((host, port)) }
    }

    /// Set when a reconnection would have needed a trust decision. The pool takes it as the error of the attempt,
    /// whatever the backend made of it.
    var trustRefusal: VFSError? { notes.state.withLock { $0.trustRefusal } }

    /// The pool sends these after the state `connected`, because a notice goes away when the state changes.
    var unsavedHostKeys: [(host: String, port: UInt16)] { notes.state.withLock { $0.unsavedHostKeys } }

    #if DEBUG
        /// For the debug connection: the same attempt, whose questions end after `timeout`. Shares `trustRefusal` and
        /// `unsavedHostKeys` with this one.
        func limited(to timeout: Duration) -> ConnectionPrompts {
            ConnectionPrompts(connection, broker.limited(to: timeout), isReconnection, sendNotice, notes)
        }
    #endif

    /// A reconnection answers no trust decision by itself and asks none: it stops.
    private func refuseInReconnection(_ refusal: VFSError) throws {
        guard isReconnection else { return }
        notes.state.withLock { $0.trustRefusal = $0.trustRefusal ?? refusal }
        throw refusal
    }
}
