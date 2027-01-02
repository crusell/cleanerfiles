import ConnectionStore
import Credentials
import Diagnostics
import EngineClient
import EngineProtocol
import Foundation
import Observation
import VFS

private let log = Log(.appCore)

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
        /// The one that the engine was given, which is not always the stored one.
        var certificatePin: Data?
        /// The engine has reported that pin as stale.
        var isPinStale = false
    }

    public let prompts: PromptQueue
    public let connections: ConnectionStates
    @ObservationIgnored let credentials: CredentialStore
    /// Set by `AppEngine`. Until then it throws.
    @ObservationIgnored package var send: @Sendable (Request) async throws -> Reply = { _ in
        throw VFSError.connectionLost
    }
    /// Set by `AppEngine`. Only for what the user asks for while the engine is `stopped`.
    @ObservationIgnored package var allowRelaunch: @Sendable () -> Void = {}
    /// The stored pins. Without it nothing is stored.
    @ObservationIgnored package var certificatePins: (any CertificatePinStore)?
    /// Without it nothing is stored, and the user is asked at every connect.
    @ObservationIgnored package var acknowledgements: (any UnencryptedAcknowledgementStore)?

    /// Those of the app. Set by `MainWindows`.
    @ObservationIgnored var settings = SettingsModel()

    private var targets: [ConnectionID: Target] = [:]
    @ObservationIgnored private var attempts: [ConnectionID: ConnectionAttempt] = [:]
    /// Connections with a background request that nobody has reviewed in time.
    private var unanswered: Set<ConnectionID> = []
    /// The leaves that the user accepted last, for the address in `targets`: that of its endpoint, and for S3 and WebDAV
    /// those of hosts below it, each of which counts for its own host only. The engine makes a new link with the pin
    /// that it was given first, for example after an idle disconnect, and then asks again.
    @ObservationIgnored private var acceptedLeaves: [ConnectionID: [CertificatePlace: Data]] = [:]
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
    /// `certificatePin` is the one that is stored now, or nil for an ad-hoc connection.
    public func connect(
        _ spec: ConnectionSpec, isSaved: Bool, certificatePin: Data? = nil, origin: PromptOrigin
    ) async throws {
        var target = Target(spec: spec, isSaved: isSaved, certificatePin: certificatePin)
        if let current = targets[spec.id], isOpen(spec.id), current.spec.forEngine == spec.forEngine,
            isCovered(certificatePin, by: current)
        {
            // With another pin the engine would end the connection.
            target.certificatePin = current.certificatePin
            target.isPinStale = current.isPinStale
        }
        try await perform(target, begin(target, origin: origin))
    }

    /// The stored pin is the one that the engine was given, or has changed only because of this login.
    private func isCovered(_ pin: Data?, by current: Target) -> Bool {
        if pin == current.certificatePin { return true }
        let id = current.spec.id
        guard attempts[id]?.followsOtherValues == false else { return false }
        return pin == nil ? current.isPinStale : pin == acceptedLeaves[id]?[.endpoint]
    }

    public func disconnect(_ connection: ConnectionID) async throws {
        acceptedLeaves[connection] = nil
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
        if let old = targets[id], !old.spec.hasAddress(of: target.spec) { acceptedLeaves[id] = nil }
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

    /// The host aliases of `~/.ssh/config`, which only the engine reads. nil when it cannot tell.
    func sshConfigHosts() async -> [String]? {
        guard case .sshConfigHosts(let aliases) = try? await send(.listSSHConfigHosts) else { return nil }
        return aliases
    }

    // MARK: - Changes of the state

    private func stateChanged(of connection: ConnectionID, from old: ConnectionState, to state: ConnectionState) {
        if case .disconnected(let reason) = state, reason != .idle { acceptedLeaves[connection] = nil }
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
            if target.isSaved, !isOpen(connection), let certificatePins {
                connectAgain(target, in: window, with: certificatePins)
            } else {
                let attempt = begin(target, origin: .window(window))
                Task { try? await perform(target, attempt) }
            }
        }
    }

    /// Shows the questions that wait for the user in this window. Returns when that login has connected, and false at once
    /// if none waits.
    func goOn(_ connection: ConnectionID, in window: WindowID) async throws -> Bool {
        guard !background(of: connection).isEmpty, let target = targets[connection], let attempt = attempts[connection]
        else { return false }
        review(connection, in: window)
        // The engine goes on with the login that asks.
        try await perform(target, attempt)
        return true
    }

    /// With the pin that is stored now. Does nothing if something else has begun before that was read.
    private func connectAgain(_ target: Target, in window: WindowID, with pins: any CertificatePinStore) {
        let id = target.spec.id
        let last = attempts[id]
        Task {
            let pin = await pins.certificatePin(for: id)
            guard attempts[id] === last, !isOpen(id) else { return }
            let target = Target(spec: target.spec, isSaved: true, certificatePin: pin)
            try? await perform(target, begin(target, origin: .window(window)))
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
        if target.spec.isUnencrypted {
            // An anonymous login has no secret, so a request for one is refused.
            guard target.spec.sendsPasswordUnencrypted, await mayGoUnencrypted(target, during: attempt) else {
                return .cancelled
            }
        }
        switch request.kind {
        case .password, .keyPassphrase, .s3SecretKey: return await secret(for: request, of: target, during: attempt)
        case .s3SessionToken:
            // Typed with the secret key; asked for alone when the Keychain had the key.
            if let token = attempt.sessionToken {
                attempt.sessionToken = nil
                return .secret(token)
            }
            fallthrough
        case .oneTimeCode:
            let question = CredentialQuestion(
                request: request, connection: target.spec, offersRemember: false, note: nil)
            guard case .credential(let code, _) = await ask(.credential(question), of: connection, during: attempt)
            else { return .cancelled }
            return .secret(code)
        // Its sheet comes with M7-T05.
        case .archivePassword: return .cancelled
        }
    }

    /// Warns before the first password (security.md section 7.4), and before one is read from the Keychain. Once for a
    /// saved connection, and at every connect for an ad-hoc one.
    private func mayGoUnencrypted(_ target: Target, during attempt: ConnectionAttempt) async -> Bool {
        // Nothing is stored as accepted, so that the warning comes when the user turns it on again.
        guard settings.warnsBeforeUnencrypted else { return true }
        let spec = target.spec
        if attempt.acceptedUnencrypted?.hasAddress(of: spec) == true { return true }
        /// After a wait: the login is still the one that asked.
        func goesOn() -> Bool {
            !Task.isCancelled && isCurrent(attempt, of: spec.id) && !attempt.followsOtherValues
                && targets[spec.id]?.spec.forEngine == spec.forEngine
        }
        let store = target.isSaved ? acknowledgements : nil
        if await store?.hasAcknowledgedUnencrypted(spec) != true {
            let warning = PromptRequest.unencrypted(spec, isSaved: target.isSaved)
            guard goesOn(), case .connectAnyway = await ask(warning, of: spec.id, during: attempt), goesOn()
            else { return false }
            do {
                try await store?.acknowledgeUnencrypted(acceptedFor: spec)
            } catch {
                log.error("Cannot store an acknowledgement: \(.public(String(reflecting: type(of: error))))")
            }
        }
        guard goesOn() else { return false }
        attempt.acceptedUnencrypted = spec
        return true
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

        // ssh asks three times and may then log in in another way, so a wrong third answer could look right. A secret
        // is stored once it has led to a connection, so one asked for after that, by a WebDAV server that wants a login
        // only for changes, never is.
        let question = CredentialQuestion(
            request: request, connection: target.spec,
            offersRemember: reference != nil && count < 3 && connections.states[connection] != .connected, note: note)
        let secret: Secret
        let remember: Bool
        switch await ask(.credential(question), of: connection, during: attempt) {
        case .credential(let typed, let tick) where !question.asksSessionToken: (secret, remember) = (typed, tick)
        case .keys(let typed, let token, let tick) where question.asksSessionToken:
            (secret, remember) = (typed, tick)
            if isCurrent(attempt, of: connection) { attempt.sessionToken = token }
        default: return .cancelled
        }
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

    /// Continue stores the leaf as the pin of a saved connection (security.md section 7.2). For an ad-hoc one it counts
    /// only until the connection ends.
    public func confirmCertificate(_ request: CertificateRequest) async -> CertificateDecision {
        let connection = request.connection
        guard isOpen(connection), let asked = targets[connection]?.spec, let attempt = attempts[connection],
            !attempt.followsOtherValues, let place = CertificatePlace(of: request, for: asked),
            let leaf = request.chain.first?.sha256, leaf.count == 32, !Task.isCancelled
        else { return .cancel }
        if acceptedLeaves[connection]?[place] == leaf { return .accept }
        guard case .certificate(.accept) = await ask(.certificate(request), of: connection, during: attempt),
            // Otherwise the app has given this login up, and the engine has yet to hear of it.
            isCurrent(attempt, of: connection), !attempt.followsOtherValues,
            let target = targets[connection], target.spec.hasAddress(of: asked)
        else { return .cancel }
        // Before the pin is stored, so that a `connect` with it is known.
        acceptedLeaves[connection, default: [:]][place] = leaf
        // The pin holds for the endpoint's own host only.
        if place == .endpoint, target.isSaved, let certificatePins {
            do {
                try await certificatePins.storeCertificatePin(leaf, acceptedFor: target.spec)
            } catch {
                log.error("Cannot store a certificate exception: \(.public(String(reflecting: type(of: error))))")
            }
        }
        return .accept
    }

    /// Asks the user. The end of the task means that the question is void.
    private func ask(
        _ request: PromptRequest, of connection: ConnectionID, during attempt: ConnectionAttempt
    ) async -> PromptAnswer {
        guard !Task.isCancelled else { return .cancel }
        let answer = await prompts.ask(request, origin: attempt.origin)
        if Task.isCancelled {
            attempt.remembered = nil
            attempt.sessionToken = nil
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
            attempt.sessionToken = nil
            unanswered.insert(connection)
        case .cancel:
            attempt.remembered = nil
            attempt.sessionToken = nil
        case .credential, .keys, .hostKey, .certificate, .connectAnyway: break
        }
        return answer
    }
}

extension PromptCoordinator: EngineEventReceiver {
    /// `certificatePinIsStale`: the system trusts the certificate again, so the pin that was sent goes.
    public func receive(_ event: EngineEvent) -> Bool {
        guard case .certificatePinIsStale(let connection) = event, let target = targets[connection] else {
            return false
        }
        // While the old login of a `connect` with other values is there, it speaks of the pin of that one.
        guard let pin = target.certificatePin, attempts[connection]?.followsOtherValues == false else { return true }
        targets[connection]?.isPinStale = true
        Task { [certificatePins] in
            do {
                try await certificatePins?.deleteCertificatePin(pin, for: connection)
            } catch {
                log.error("Cannot delete a stale certificate pin: \(.public(String(reflecting: type(of: error))))")
            }
        }
        return true
    }
}

extension Prompt {
    /// The connection of a request.
    var connection: ConnectionID? {
        switch content {
        case .request(.credential(let question)): question.connection.id
        case .request(.hostKey(let request)): request.connection
        case .request(.certificate(let request)): request.connection
        case .request(.unencrypted(let connection, _)): connection.id
        case .conflict: nil
        }
    }
}

/// Where a certificate was accepted (security.md section 7.2).
private enum CertificatePlace: Hashable {
    /// The host and port of the connection.
    case endpoint
    /// For S3 and WebDAV a host below that of the endpoint, on its port: S3 with virtual-hosted addressing sends
    /// requests to `<bucket>.<host>`.
    case below(host: String)

    /// nil for a question about another server, which is refused.
    init?(of request: CertificateRequest, for spec: ConnectionSpec) {
        let endpoint = spec.endpoint
        // Lower case, without the dot of a fully qualified name, as the engine takes them.
        func normal(_ host: String) -> String { (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased() }
        let host = normal(request.host)
        let own = normal(endpoint.host)
        guard request.port == endpoint.port ?? request.port else { return nil }
        if host == own {
            self = .endpoint
        } else if spec.protocol.isAddressedByURL, !own.isEmpty, host.hasSuffix("." + own) {
            self = .below(host: host)
        } else {
            return nil
        }
    }
}
