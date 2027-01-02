import Diagnostics
import HTTPTransport
import Synchronization
import VFS

/// The file system of an S3 or WebDAV connection, which every session shares with its URLSession, and its secrets
/// (protocols.md sections 7 and 8). The secret key, the session token and the password are kept until `close`, or until
/// the server refuses them in an attempt that may ask again. None is ever written anywhere.
///
/// `waitForLoss` is that of the protocol: HTTP has no lasting connection, and the pool notices a loss with the next
/// request.
final class HTTPLink: BackendLink {
    struct Connection: Sendable {
        let fileSystem: any FileSystem
        let close: @Sendable () -> Void
    }

    typealias Open = @Sendable (
        ConnectionSpec, HTTPTransport.ServerTrustHook?,
        _ needCredential: @escaping @Sendable (CredentialRequest) async throws -> Secret
    ) async throws -> Connection

    private struct State {
        var isClosed = false
        var secrets: [CredentialKind: Secret] = [:]
        var connection: Connection?
        var login: Task<Connection, any Error>?
        /// Those of the attempt that runs. A later handshake or challenge has nobody to ask.
        var prompts: ConnectionPrompts?
    }

    /// What one attempt has done with the secrets.
    private final class Notes: Sendable {
        let hasAsked = Atomic(false)
        let hadSecret = Atomic(false)
    }

    private static let mostQuestions = 3

    private let spec: ConnectionSpec
    /// nil for plain HTTP. Kept over the reconnections, so that an accepted certificate still counts.
    private let trust: CertificateTrust?
    private let open: Open
    private let state = Mutex(State())

    init(spec: ConnectionSpec, trust: CertificateTrust?, open: @escaping Open) {
        self.spec = spec
        self.trust = trust
        self.open = open
    }

    // MARK: BackendLink

    /// Always checks the server again: a loss is noticed only with a request.
    func connect(prompts: ConnectionPrompts) async throws {
        state.withLock { $0.connection.take() }?.close()
        var questions = 0
        var acceptedBefore = prompts.acceptedCertificates
        while true {
            let notes = Notes()
            do {
                try await logIn(prompts: prompts, notes)
                return
            } catch let error as VFSError {
                if notes.hasAsked.load(ordering: .relaxed) { questions += 1 }
                switch error {
                case .connectionLost, .timedOut:
                    // The server did not wait while the user looked at its certificate, which `trust` now keeps.
                    let accepted = prompts.acceptedCertificates
                    guard accepted > acceptedBefore else { throw error }
                    acceptedBefore = accepted
                case .authenticationFailed:
                    guard notes.hadSecret.load(ordering: .relaxed), !prompts.isReconnection,
                        questions < Self.mostQuestions
                    else { throw error }
                    // The app takes a second question for the news that its answer was wrong (security.md section 5.5).
                    state.withLock { $0.secrets = [:] }
                default: throw error
                }
            }
        }
    }

    func openSession() async throws -> BackendSession {
        guard let connection = state.withLock({ $0.isClosed ? nil : $0.connection }) else {
            throw VFSError.connectionLost
        }
        // The file system belongs to the link, and ends with it.
        return BackendSession(fileSystem: connection.fileSystem, close: {})
    }

    func close() async {
        let (login, connection) = state.withLock { state in
            state.isClosed = true
            state.secrets = [:]
            state.prompts = nil
            defer { state.connection = nil }
            return (state.login, state.connection)
        }
        login?.cancel()
        connection?.close()
        _ = await login?.result
    }

    // MARK: The login

    /// In a task of its own, which `close` can end.
    private func logIn(prompts: ConnectionPrompts, _ notes: Notes) async throws {
        let login = try state.withLock { state in
            guard !state.isClosed else { throw VFSError.connectionLost }
            state.prompts = prompts
            let login = Task { try await self.open(self.spec, self.checkServer, { try await self.secret(for: $0, notes) }) }
            state.login = login
            return login
        }
        let connection: Connection
        do {
            connection = try await withTaskCancellationHandler {
                try await login.value
            } onCancel: {
                login.cancel()
            }
        } catch {
            state.withLock { state in
                state.login = nil
                state.prompts = nil
            }
            throw error
        }
        let isWanted = state.withLock { state in
            state.login = nil
            state.prompts = nil
            guard !state.isClosed, !Task.isCancelled else { return false }
            state.connection = connection
            return true
        }
        guard isWanted else {
            connection.close()
            throw VFSError.cancelled
        }
    }

    /// nil for plain HTTP.
    private var checkServer: HTTPTransport.ServerTrustHook? {
        guard let trust else { return nil }
        return { [weak self] identity in
            let prompts = self?.currentPrompts
            try await trust.verify(identity.certificates, prompts: prompts)
        }
    }

    private var currentPrompts: ConnectionPrompts? { state.withLock { $0.prompts } }

    private func secret(for request: CredentialRequest, _ notes: Notes) async throws -> Secret {
        let (held, prompts) = state.withLock { ($0.secrets[request.kind], $0.prompts) }
        if let held {
            notes.hadSecret.store(true, ordering: .relaxed)
            return held
        }
        guard let prompts else { throw VFSError.authenticationFailed(reason: "no secret") }
        let secret = try await prompts.needCredential(request.kind, prompt: request.prompt)
        try state.withLock {
            guard !$0.isClosed else { throw VFSError.cancelled }
            $0.secrets[request.kind] = secret
        }
        notes.hasAsked.store(true, ordering: .relaxed)
        notes.hadSecret.store(true, ordering: .relaxed)
        return secret
    }

    // MARK: Test hooks

    /// The kinds of secret that the link holds.
    var heldSecrets: Set<CredentialKind> { Set(state.withLock { $0.secrets.keys }) }
}
