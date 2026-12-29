import Diagnostics
import Foundation
import VFS

private let log = Log(.sshTransport)

/// What the user decides about host keys during one `connect` call, which can take several attempts (security.md
/// sections 6.2 and 6.3). Nothing of it is kept for a later call.
///
/// For each attempt: `prepareAttempt`, `setHops`, the questions, and then either `finishLogin` or, when the attempt
/// failed, `readChangedKey`, `settle` and `prepareRetry`.
actor HostKeyFlow {
    private struct Decision {
        enum Kind { case trust, once, replace }

        let kind: Kind
        let keyType: String
        let fingerprint: String
        let host: String
        let port: UInt16
    }

    /// A changed key about which the user is to be asked.
    private struct ChangedKey {
        let key: ChangedHostKey
        let request: HostKeyRequest
    }

    private let connection: ConnectionID
    private let store: KnownHostsStore
    private let scratchPath: String
    private let userFile: String
    private let handler: any SSHPromptHandler

    /// By the name in known_hosts, in lower case. The last one counts.
    private var decisions: [String: Decision] = [:]
    /// The user chose "connect once", so no later attempt may write a key straight into the app's file.
    private var usesScratchFile = false
    /// The next attempt can go on without another question.
    private var hasNewDecision = false
    /// What was removed for a confirmed replacement that has not been stored yet.
    private var removed: (name: String, entries: RemovedKnownHosts)?

    // Of the attempt that runs.
    private var hops: [SSHResolvedHost] = []
    private var scratchFile: String?
    private var changedKey: ChangedKey?

    init(
        connection: ConnectionID, store: KnownHostsStore, scratchPath: String, homeDirectory: String,
        handler: any SSHPromptHandler
    ) {
        self.connection = connection
        self.store = store
        self.scratchPath = scratchPath
        userFile = SSHConfigFile.userKnownHostsFile(in: homeDirectory)
        self.handler = handler
    }

    /// Returns the scratch file, new and empty, if this attempt needs one. The caller removes it.
    func prepareAttempt() async throws(VFSError) -> String? {
        do throws(VFSError) {
            try await store.prepare()
        } catch {
            // ssh connects anyway.
            log.warning("Could not create the known-hosts file")
        }
        if usesScratchFile {
            try KnownHostsStore.create(scratchPath, with: Data())
            scratchFile = scratchPath
        }
        return scratchFile
    }

    func setHops(_ hosts: SSHResolution) { hops = [hosts.target] + hosts.jumpHosts.values }

    // MARK: First contact

    /// The fingerprint in the question if this key is trusted, otherwise nil. Runs in the task of the question.
    func answer(_ question: HostKeyQuestion) async -> String? {
        guard let address = HostKeyAddress(question.host) else { return nil }
        let name = address.name.lowercased()
        if let decision = decisions[name] {
            if decision.fingerprint == question.fingerprint {
                // Without a scratch file ssh would save the key.
                return decision.kind != .once || scratchFile != nil ? decision.fingerprint : nil
            }
            // The user confirmed one key instead of the known one, and this is neither. A key of another type is asked
            // about: `ssh` prefers the type of a known key, and there is none any more.
            if decision.kind == .replace, decision.keyType == question.keyType { return nil }
        }
        // The text has no port behind an alias.
        let port = hops.first { $0.knownHostsName == name }?.port ?? address.port
        let answer = await handler.confirmHostKey(
            HostKeyRequest(
                connection: connection, host: address.host, port: port, keyType: question.keyType,
                fingerprint: question.fingerprint, state: .unknown))
        guard !Task.isCancelled else { return nil }
        func decide(_ kind: Decision.Kind) {
            decisions[name] = Decision(
                kind: kind, keyType: question.keyType, fingerprint: question.fingerprint, host: address.host,
                port: port)
        }
        switch answer {
        case .trust:
            decide(.trust)
            return question.fingerprint
        case .connectOnce:
            // An `ssh` that is not ours would save the key for good. After a replacement the old key comes back unless
            // the new one is saved.
            guard !isPerhapsForeign(name), decisions[name]?.kind != .replace else { return nil }
            decide(.once)
            usesScratchFile = true
            hasNewDecision = true
            return nil
        case .replace, .cancel:
            return nil
        }
    }

    // MARK: The end of an attempt

    /// Whether the question may come from an `ssh` that a `ProxyCommand` runs. It asks here too, but does not get our
    /// files, so nobody knows where it saves the key.
    private func isPerhapsForeign(_ name: String) -> Bool {
        !hops.contains { $0.knownHostsName == name } && hops.contains(where: \.hasUnknownProxy)
    }

    /// After a login. A trusted key that should be in the app's file and is not is reported.
    func finishLogin() async {
        for (name, host, port) in await settle() where !isPerhapsForeign(name) {
            await untilCancelled { [handler] in await handler.hostKeyNotSaved(host: host, port: port) }
        }
    }

    /// Call it when `ssh` has ended or has logged in, while the scratch file is still there. Records the trusted keys
    /// that `ssh` has stored and returns the others: the name in known_hosts, the host and the port.
    ///
    /// The file decides what becomes of a replacement. With the new key in it the old ones stay away, even after a
    /// failed login, because otherwise both would be trusted. Without it they come back, so that the next connection
    /// warns again.
    @discardableResult
    func settle() async -> [(name: String, host: String, port: UInt16)] {
        var unsaved: [String: Decision] = [:]
        for (name, decision) in decisions where decision.kind != .once {
            let isSaved =
                if let scratchFile {
                    await store.adopt(host: name, fingerprint: decision.fingerprint, from: scratchFile)
                } else {
                    await store.recordTrust(host: name, fingerprint: decision.fingerprint)
                }
            if !isSaved { unsaved[name] = decision }
        }
        if let removed, unsaved[removed.name] != nil {
            do throws(VFSError) {
                try await store.restore(removed.entries)
            } catch {
                log.error("Could not put the replaced host keys back")
            }
        }
        removed = nil
        return unsaved.map { ($0.key, $0.value.host, $0.value.port) }
    }

    // MARK: Changed key

    /// For the standard error of an `ssh` that has ended because of a host key, and only if every question about one was
    /// approved. The text is a claim that any server on the way can make, so nothing is read or asked unless it fits
    /// this attempt.
    func readChangedKey(in standardError: Data) async {
        guard let key = ChangedHostKey(standardError: standardError) else { return }
        let name = key.address.name.lowercased()
        // The user is asked about a changed key once: after any other answer than "replace" the connect has ended.
        guard let hop = hops.first(where: { $0.knownHostsName == name }), decisions[name]?.kind != .replace,
            [scratchFile, store.path, userFile, SSHConfigFile.systemKnownHostsFile].contains(key.file)
        else { return }

        var old = TrustedHostKey(
            fingerprint: nil, trustedAt: nil, file: key.file, line: key.line, isReplaceable: key.file == store.path)
        if old.isReplaceable {
            guard
                let known = await store.replaceableKey(
                    host: name, line: key.line, keyType: key.oldKeyType, offered: key.fingerprint)
            else { return }
            (old.fingerprint, old.trustedAt) = known
        } else {
            old.fingerprint = KnownHostsStore.fingerprint(file: key.file, line: key.line, keyType: key.oldKeyType)
        }
        changedKey = ChangedKey(
            key: key,
            request: HostKeyRequest(
                connection: connection, host: key.address.host, port: hop.port, keyType: key.keyType,
                fingerprint: key.fingerprint, state: .changed(old)))
    }

    /// After `settle`: returns when the user's decision allows another attempt, and asks about a changed key for that.
    /// Throws otherwise.
    func prepareRetry(after error: VFSError) async throws(VFSError) {
        defer {
            hasNewDecision = false
            changedKey = nil
        }
        if Task.isCancelled { throw .cancelled }
        guard error == .hostKeyRejected else { throw error }
        if hasNewDecision { return }
        guard let changed = changedKey else { throw error }

        let (key, request) = (changed.key, changed.request)
        let name = key.address.name.lowercased()
        let answer = await untilCancelled { [handler] in await handler.confirmHostKey(request) }
        guard let answer, !Task.isCancelled else { throw .cancelled }
        guard answer == .replace, key.file == store.path else { throw .hostKeyRejected }
        let entries = try await store.remove(
            host: name, line: key.line, keyType: key.oldKeyType, offered: key.fingerprint)
        removed = (name, entries)
        decisions[name] = Decision(
            kind: .replace, keyType: key.keyType, fingerprint: key.fingerprint, host: request.host,
            port: request.port)
    }

    /// nil as soon as the task is cancelled, also when the handler does not react to that.
    @discardableResult
    private func untilCancelled<Answer: Sendable>(_ ask: @escaping @Sendable () async -> Answer) async -> Answer? {
        let (answers, continuation) = AsyncStream.makeStream(of: Answer.self)
        let question = Task { continuation.yield(await ask()) }
        defer { question.cancel() }
        return await answers.first { _ in true }
    }
}
