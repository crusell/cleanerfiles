import Diagnostics
import FTPBackend
import Synchronization
import VFS

/// The one password of an FTP connection, and a control connection for each session (protocols.md section 6.6).
///
/// `waitForLoss` is that of the protocol: an idle session that ends says nothing about the others, and to report it
/// would end transfers that run. The pool notices a loss with the next request.
final class FTPLink: BackendLink {
    /// Opens one control connection and logs in.
    typealias Open =
        @Sendable (
            ConnectionSpec, CertificateVerifier?, @escaping @Sendable (CredentialRequest) async throws -> Secret,
            FTPTimeLimits, any Clock<Duration>
        ) async throws -> FTPConnection

    private struct State {
        var isClosed = false
        /// From the answer of the user until `close`, or until the server refuses it in an attempt that may ask again.
        var secret: Secret?
        var lastID = 0
        var logins: [Int: Task<Void, any Error>] = [:]
        /// Every one that is logged in.
        var sessions: [Int: FTPConnection] = [:]
        /// The session of `connect`, which the next `openSession` takes.
        var kept: Int?
    }

    /// What one login has done with the password and the certificate.
    private final class Notes: Sendable {
        let hasAsked = Atomic(false)
        let hadSecret = Atomic(false)
        /// The check of the certificate, while it runs.
        let verification = Mutex<Task<Void, any Error>?>(nil)
    }

    private static let mostQuestions = 3

    private let spec: ConnectionSpec
    /// nil for plain FTP. Kept over the reconnections, so that an accepted certificate still counts.
    private let trust: CertificateTrust?
    private let limits: FTPTimeLimits
    private let clock: any Clock<Duration>
    private let open: Open
    private let state = Mutex(State())

    init(
        spec: ConnectionSpec, trust: CertificateTrust?, limits: FTPTimeLimits, clock: any Clock<Duration>,
        open: @escaping Open
    ) {
        self.spec = spec
        self.trust = trust
        self.limits = limits
        self.clock = clock
        self.open = open
    }

    // MARK: BackendLink

    func connect(prompts: ConnectionPrompts) async throws {
        // Of an attempt that nobody wanted any more.
        if let kept = state.withLock({ $0.kept.take() }) { await end(kept) }
        var questions = 0
        var acceptedBefore = prompts.acceptedCertificates
        while true {
            let notes = Notes()
            do {
                let id = try await logIn(prompts: prompts, notes)
                state.withLock { $0.kept = id }
                return
            } catch let error as VFSError {
                let hasAsked = notes.hasAsked.load(ordering: .relaxed)
                if hasAsked { questions += 1 }
                switch error {
                case .connectionLost, .serverBusy:
                    // The server did not wait for the user. Some say `421` before they hang up, which is `serverBusy`.
                    // The next login has the password and asks nobody, so this happens once for each question.
                    // The same goes for a certificate, which `trust` keeps.
                    let accepted = prompts.acceptedCertificates
                    guard hasAsked || accepted > acceptedBefore else { throw error }
                    acceptedBefore = accepted
                case .authenticationFailed:
                    guard notes.hadSecret.load(ordering: .relaxed), !prompts.isReconnection,
                        questions < Self.mostQuestions
                    else { throw error }
                    // The app takes a second question for the news that its answer was wrong (security.md section 5.5).
                    state.withLock { $0.secret = nil }
                default: throw error
                }
            }
        }
    }

    func openSession() async throws -> BackendSession {
        let id: Int
        if let kept = state.withLock({ $0.kept.take() }) {
            id = kept
        } else {
            id = try await logIn(prompts: nil, Notes())
        }
        guard let connection = state.withLock({ $0.sessions[id] }) else { throw VFSError.connectionLost }
        return BackendSession(
            fileSystem: connection.fileSystem, close: { await self.end(id) }, isLost: { await connection.isLost })
    }

    func close() async {
        let (logins, sessions) = state.withLock { state in
            state.isClosed = true
            state.secret = nil
            state.kept = nil
            defer { state.sessions = [:] }
            return (state.logins.values, state.sessions.values)
        }
        for login in logins { login.cancel() }
        for session in sessions { await session.disconnect() }
        for login in logins { _ = await login.result }
    }

    // MARK: Sessions

    /// A new session, in `sessions`. Without `prompts` nobody is asked. In a task of its own, which `close` can end.
    private func logIn(prompts: ConnectionPrompts?, _ notes: Notes) async throws -> Int {
        let (id, login) = try state.withLock { state in
            guard !state.isClosed else { throw VFSError.connectionLost }
            state.lastID += 1
            let id = state.lastID
            // Its end waits for this lock.
            let login = Task { try await self.logIn(id, prompts, notes) }
            state.logins[id] = login
            return (id, login)
        }
        try await withTaskCancellationHandler {
            try await login.value
        } onCancel: {
            login.cancel()
        }
        return id
    }

    private func logIn(_ id: Int, _ prompts: ConnectionPrompts?, _ notes: Notes) async throws {
        defer { state.withLock { $0.logins[id] = nil } }
        let connection: FTPConnection
        do {
            connection = try await open(
                spec, verifier(prompts, notes), { try await self.secret(for: $0, prompts, notes) }, limits, clock)
        } catch {
            try await waitForVerification(after: error, notes)
            throw error
        }
        let isWanted = state.withLock { state in
            guard !state.isClosed, !Task.isCancelled else { return false }
            state.sessions[id] = connection
            return true
        }
        guard isWanted else {
            await connection.disconnect()
            throw VFSError.cancelled
        }
    }

    /// The end of the connection cancels its verifier, but not the question to the user, who can take longer to compare a
    /// fingerprint than the server waits.
    private func verifier(_ prompts: ConnectionPrompts?, _ notes: Notes) -> CertificateVerifier? {
        guard let verify = trust?.ftpVerifier(prompts: prompts), prompts != nil else {
            return trust?.ftpVerifier(prompts: nil)
        }
        return { chain, use in
            guard case .control = use else { return try await verify(chain, use) }
            let verification = Task { try await verify(chain, use) }
            notes.verification.withLock { $0 = verification }
            defer { notes.verification.withLock { $0 = nil } }
            try await verification.value
        }
    }

    /// Throws if the certificate is refused. `trust` keeps the one that is accepted.
    private func waitForVerification(after error: any Error, _ notes: Notes) async throws {
        guard let verification = notes.verification.withLock({ $0 }) else { return }
        switch error as? VFSError {
        case .connectionLost, .serverBusy:
            try await withTaskCancellationHandler {
                try await verification.value
            } onCancel: {
                verification.cancel()
            }
        default: verification.cancel()
        }
    }

    private func secret(
        for request: CredentialRequest, _ prompts: ConnectionPrompts?, _ notes: Notes
    ) async throws -> Secret {
        if let secret = state.withLock({ $0.secret }) {
            notes.hadSecret.store(true, ordering: .relaxed)
            return secret
        }
        guard let prompts else { throw VFSError.authenticationFailed(reason: "no password") }
        let secret = try await prompts.needCredential(request.kind, prompt: request.prompt)
        // At once, because the server may have hung up in the meantime.
        try state.withLock {
            guard !$0.isClosed else { throw VFSError.cancelled }
            $0.secret = secret
        }
        notes.hasAsked.store(true, ordering: .relaxed)
        notes.hadSecret.store(true, ordering: .relaxed)
        return secret
    }

    private func end(_ id: Int) async {
        await state.withLock { $0.sessions.removeValue(forKey: id) }?.disconnect()
    }

    // MARK: Test hooks

    /// The link or one of its sessions has the password.
    var holdsPassword: Bool {
        get async {
            let (hasSecret, sessions) = state.withLock { ($0.secret != nil, $0.sessions.values) }
            if hasSecret { return true }
            for session in sessions where await session.holdsPassword { return true }
            return false
        }
    }

    /// The commands that wait for their turn, of all sessions.
    var waitingCommands: Int {
        get async {
            var waiting = 0
            for session in state.withLock({ $0.sessions.values }) { waiting += await session.waitingCommands }
            return waiting
        }
    }

    /// The keep-alive NOOPs that the server has answered, one number for each open session.
    var answeredKeepAlives: [Int] {
        get async {
            var answered: [Int] = []
            for (_, session) in state.withLock({ $0.sessions.sorted { $0.key < $1.key } }) {
                answered.append(await session.answeredKeepAlives)
            }
            return answered
        }
    }
}
