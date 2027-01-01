import Credentials
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Observation
import VFS

/// Connects for the app and answers the questions that the engine then has (ui.md section 8; security.md sections 5.5
/// and 6). `PromptQueue` decides which window shows a question.
///
/// A question is judged by the state of its connection, so that state should be here before it. `EngineClient` reports
/// an event before it starts the task of a later request, and both then wait for the main actor. Only that scheduling
/// keeps the order: a question that came first would be refused, or count for the attempt before.
@MainActor @Observable
public final class PromptCoordinator: EngineRequestHandler {
    /// What the app asked the engine to connect.
    private struct Target {
        let spec: ConnectionSpec
        let isSaved: Bool
        let certificatePin: Data?
    }

    public let prompts: PromptQueue
    public let connections: ConnectionStates
    @ObservationIgnored let credentials: CredentialStore
    /// Set by `AppEngine`. Until then it throws.
    @ObservationIgnored package var send: @Sendable (Request) async throws -> Reply = { _ in
        throw VFSError.connectionLost
    }

    private var targets: [ConnectionID: Target] = [:]
    @ObservationIgnored private var attempts: [ConnectionID: ConnectionAttempt] = [:]
    /// Connections with a background request that nobody has reviewed in time.
    private var unanswered: Set<ConnectionID> = []
    private var lost: Set<ConnectionID> = []
    /// Connections whose session with the engine was given up. The next session must connect them again.
    @ObservationIgnored private var toRenew: Set<ConnectionID> = []

    public init(prompts: PromptQueue, connections: ConnectionStates, credentials: CredentialStore) {
        self.prompts = prompts
        self.connections = connections
        self.credentials = credentials
        connections.onStateChange = { [weak self] in self?.stateChanged(of: $0, from: $1, to: $2) }
        connections.onEngineChange = { [weak self] in self?.engineChanged(to: $0) }
    }

    // MARK: - Connecting

    /// Returns when the connection is connected. Questions of this attempt go to the window of `origin`.
    public func connect(
        _ spec: ConnectionSpec, isSaved: Bool, certificatePin: Data? = nil, origin: PromptOrigin
    ) async throws {
        let target = Target(spec: spec, isSaved: isSaved, certificatePin: certificatePin)
        try await perform(target, begin(target, origin: origin))
    }

    public func disconnect(_ connection: ConnectionID) async throws {
        if targets[connection] != nil {
            replaceAttempt(of: connection, with: ConnectionAttempt(origin: .background, awaitsEngine: false))
        }
        unanswered.remove(connection)
        lost.remove(connection)
        _ = try await send(.disconnect(connection))
    }

    /// What the app asked the engine to connect.
    public func connection(_ id: ConnectionID) -> ConnectionSpec? { targets[id]?.spec }

    private func begin(_ target: Target, origin: PromptOrigin) -> ConnectionAttempt {
        let id = target.spec.id
        let hasOtherValues =
            isOpen(id)
            && targets[id].map {
                $0.spec.forEngine != target.spec.forEngine || $0.certificatePin != target.certificatePin
            } ?? false
        let attempt: ConnectionAttempt
        if connections.states[id] == .connecting, let current = attempts[id] {
            // The engine goes on with its attempt if the values are the same, and then reports nothing. So what has been
            // asked still counts. If it begins anew, its next `connecting` says so.
            attempt = current
            attempt.origin = origin
            attempt.awaitsEngine = true
        } else {
            attempt = ConnectionAttempt(origin: origin, awaitsEngine: true)
            replaceAttempt(of: id, with: attempt)
        }
        if hasOtherValues { attempt.followsOtherValues = true }
        targets[id] = target
        toRenew.remove(id)
        unanswered.remove(id)
        lost.remove(id)
        connections.add(id)
        return attempt
    }

    private func perform(_ target: Target, _ attempt: ConnectionAttempt) async throws {
        let id = target.spec.id
        attempt.connects += 1
        let number = attempt.connects
        do {
            _ = try await send(.connect(target.spec, certificatePin: target.certificatePin))
            if attempt.connects == number { attempt.awaitsEngine = false }
        } catch {
            // Otherwise a later `connect` has taken the attempt over.
            guard attempt.connects == number else { throw error }
            attempt.awaitsEngine = false
            attempt.origin = .background
            attempt.remembered = nil
            // Without a report of the engine nothing else would end the state `connecting`.
            if attempts[id] === attempt, !attempt.hasReport {
                _ = connections.change(id, to: .disconnected(.failed(error as? VFSError ?? .connectionLost)))
            }
            throw error
        }
    }

    /// The secret that the old attempt holds goes at once.
    private func replaceAttempt(of connection: ConnectionID, with attempt: ConnectionAttempt) {
        attempts[connection]?.remembered = nil
        attempts[connection] = attempt
    }

    // MARK: - Changes of the state

    private func stateChanged(of connection: ConnectionID, from old: ConnectionState, to state: ConnectionState) {
        guard let attempt = attempts[connection] else { return }
        attempt.hasReport = true
        if state == .connecting { attempt.followsOtherValues = false }
        switch state {
        case .connecting, .reconnecting:
            lost.remove(connection)
            if attempt.awaitsEngine {
                // A `connect` with other values first ends the old connection, whose states still come here.
                if state == .connecting {
                    attempt.awaitsEngine = false
                    if state != old { attempt.beginAnew() }
                }
            } else if state != old {
                replaceAttempt(of: connection, with: ConnectionAttempt(origin: .background, awaitsEngine: false))
            }
        case .connected:
            unanswered.remove(connection)
            lost.remove(connection)
            attempt.awaitsEngine = false
            attempt.origin = .background
            if let remembered = attempt.remembered.take() {
                // The store logs a failure. The user is asked again next time.
                Task { [credentials] in
                    try? await credentials.save(
                        remembered.secret, for: remembered.reference, name: remembered.name)
                }
            }
        case .disconnected(let reason):
            attempt.remembered = nil
            if !attempt.awaitsEngine { attempt.origin = .background }
            // Any other end can be what the question was lost by, and then the pane still has to say so.
            if reason == .requested { lost.remove(connection) }
        }
    }

    /// After `EngineClient.renewSession` the engine still has its connections, but would ask a session that is over. So
    /// each is connected again in the new one. An engine that has gone has no connections, and Reconnect is for the user.
    private func engineChanged(to status: EngineStatus) {
        switch status {
        case .idle: toRenew = Set(targets.keys.filter(isOpen))
        case .interrupted, .stopped: toRenew = []
        case .starting, .waiting: break
        case .running:
            for connection in toRenew where isOpen(connection) {
                guard let target = targets[connection] else { continue }
                let attempt = ConnectionAttempt(origin: .background, awaitsEngine: true)
                replaceAttempt(of: connection, with: attempt)
                Task { try? await perform(target, attempt) }
            }
            toRenew = []
        }
    }

    /// Connecting, reconnecting or connected.
    private func isOpen(_ connection: ConnectionID) -> Bool {
        switch connections.states[connection] {
        case .connecting, .reconnecting, .connected: true
        case .disconnected, nil: false
        }
    }

    /// After a wait: the connection still goes on with this attempt.
    private func isCurrent(_ attempt: ConnectionAttempt, of connection: ConnectionID) -> Bool {
        attempts[connection] === attempt && isOpen(connection)
    }

    // MARK: - Attention

    /// Some connection needs the user, and no window asks.
    public var needsAttention: Bool { !unanswered.isEmpty || !prompts.background.isEmpty }

    public func needsAttention(_ connection: ConnectionID) -> Bool {
        unanswered.contains(connection) || !background(of: connection).isEmpty
    }

    /// A sheet closed because its question became void; until the connection's next state change or connect. The end of
    /// the connection itself does not count, because it comes together with the end of the question.
    public func lostQuestion(_ connection: ConnectionID) -> Bool { lost.contains(connection) }

    /// Shows what waits for the user in this window, or connects again if nothing waits any more.
    public func review(_ connection: ConnectionID, in window: WindowID) {
        let wasUnanswered = unanswered.remove(connection) != nil
        let waiting = background(of: connection)
        if !waiting.isEmpty {
            for prompt in waiting { prompts.review(prompt.id, in: window) }
            attempts[connection]?.origin = .window(window)
        } else if let target = targets[connection],
            // Otherwise it is the second click of two.
            wasUnanswered || attempts[connection]?.origin != .window(window)
        {
            let attempt = begin(target, origin: .window(window))
            Task { try? await perform(target, attempt) }
        }
    }

    private func background(of connection: ConnectionID) -> [Prompt] {
        prompts.background.filter { $0.connection == connection }
    }

    // MARK: - Questions of the engine

    public func needCredential(_ request: CredentialRequest) async -> CredentialReply {
        guard case .connection(let connection) = request.fileSystem, isOpen(connection),
            let target = targets[connection], let attempt = attempts[connection], !attempt.followsOtherValues
        else { return .cancelled }
        switch request.kind {
        case .password, .keyPassphrase: return await secret(for: request, of: target, during: attempt)
        case .oneTimeCode:
            let question = CredentialQuestion(
                request: request, connection: target.spec, offersRemember: false, note: nil)
            guard case .credential(let code, _) = await ask(.credential(question), of: connection, during: attempt)
            else { return .cancelled }
            return .secret(code)
        // Their sheets come with M6-T14 and M7-T05.
        case .s3SecretKey, .s3SessionToken, .archivePassword: return .cancelled
        }
    }

    private func secret(
        for request: CredentialRequest, of target: Target, during attempt: ConnectionAttempt
    ) async -> CredentialReply {
        let connection = target.spec.id
        // ssh may have given up on the secret before, so nothing says any more that it was right.
        attempt.remembered = nil
        let count = attempt.count(request)
        let number = attempt.secretRequests
        let reference = target.isSaved ? target.spec.credentialReference(for: request) : nil
        var note: CredentialQuestion.Note? = count > 1 ? .rejected : nil

        if count == 1, attempt.mayUseKeychain(for: request.kind), let reference {
            // Any error means that nothing is stored; until M8-T04 that is always `missingEntitlement`.
            let lookup = try? await credentials.secret(for: reference)
            guard !Task.isCancelled, isCurrent(attempt, of: connection) else { return .cancelled }
            switch lookup {
            case .found(let secret):
                if attempt.takeKeychainAnswer(request.kind) { return .secret(secret) }
            case .endpointChanged: note = .endpointChanged
            case .notFound, nil: break
            }
        }

        // ssh asks three times and may then log in in another way, so a wrong third answer could look right.
        let question = CredentialQuestion(
            request: request, connection: target.spec, offersRemember: reference != nil && count < 3,
            note: note)
        guard
            case .credential(let secret, let remember) = await ask(
                .credential(question), of: connection, during: attempt)
        else { return .cancelled }
        if remember, question.offersRemember, let reference, isCurrent(attempt, of: connection),
            attempt.secretRequests == number
        {
            attempt.remembered = ConnectionAttempt.Remembered(
                secret: secret, reference: reference, name: target.spec.credentialName(for: request))
        }
        return .secret(secret)
    }

    public func confirmHostKey(_ request: HostKeyRequest) async -> HostKeyDecision {
        let connection = request.connection
        guard isOpen(connection), let attempt = attempts[connection], !attempt.followsOtherValues,
            case .hostKey(let decision) = await ask(.hostKey(request), of: connection, during: attempt)
        else { return .cancel }
        // Whatever the sheet says, a changed key is only ever replaced, and an unknown one never.
        switch (decision, request.state) {
        case (.trust, .unknown), (.connectOnce, .unknown): return decision
        case (.replace, .changed(let key)) where key.isReplaceable: return decision
        default: return .cancel
        }
    }

    /// The sheet comes with M5-T10.
    public func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision { .cancel }

    /// Asks the user. The end of the task means that the question is void.
    private func ask(
        _ request: PromptRequest, of connection: ConnectionID, during attempt: ConnectionAttempt
    ) async -> PromptAnswer {
        guard !Task.isCancelled else { return .cancel }
        let answer = await prompts.ask(request, origin: attempt.origin)
        if Task.isCancelled {
            attempt.remembered = nil
            unanswered.remove(connection)
            if case .cancel = answer, !prompts.isOver, connections.states[connection] != .disconnected(.requested),
                !prompts.waiting.contains(where: { $0.connection == connection })
            {
                lost.insert(connection)
            }
            return .cancel
        }
        switch answer {
        case .timedOut:
            attempt.remembered = nil
            unanswered.insert(connection)
        case .cancel: attempt.remembered = nil
        case .credential, .hostKey, .certificate: break
        }
        return answer
    }
}

extension Prompt {
    /// The connection of a request.
    fileprivate var connection: ConnectionID? {
        switch content {
        case .request(.credential(let question)): question.connection.id
        case .request(.hostKey(let request)): request.connection
        case .request(.certificate(let request)): request.connection
        case .conflict: nil
        }
    }
}
