import SCPBackend
import SFTPBackend
import SSHTransport
import Synchronization
import VFS

/// An SFTP connection, which becomes one of legacy SCP when the server has no SFTP and `ssh.fallBackToSCP` is on
/// (protocols.md section 4.2, step 1).
final class SFTPLink: BackendLink {
    private struct State {
        var isSCP = false
        /// The session whose opening decided on the fallback, for the pool's first session.
        var checked: BackendSession?
    }

    let transport: SSHProcessTransport
    private let spec: ConnectionSpec
    private let options: SFTPOptions
    private let gaps: SFTPGapRecord
    private let memory: NoSFTPMemory
    private let state = Mutex(State())

    init(
        spec: ConnectionSpec, options: SFTPOptions, transport: SSHProcessTransport, gaps: SFTPGapRecord,
        memory: NoSFTPMemory
    ) {
        self.spec = spec
        self.options = options
        self.transport = transport
        self.gaps = gaps
        self.memory = memory
    }

    func connect(prompts: ConnectionPrompts) async throws {
        // Starts nothing, and throws unless the master still stands.
        if (try? await transport.terminalInvocation()) != nil { return }
        let prompts = SSHPrompts(prompts: prompts)
        let fallsBack = options.fallBackToSCP
        // Known to have no SFTP: the master carries `cat` from the start, and there is one login.
        if fallsBack, memory.remembers(spec) {
            try await transport.connect(legacySpec, prompts: prompts)
            set(isSCP: true)
            return
        }
        do {
            try await transport.connect(spec, prompts: prompts)
            // The server may refuse the master's `sftp` channel only after `ssh -O check` has answered, which ends the
            // login. The first session shows it.
            if try await opensSFTP() { return }
            await transport.disconnect()
        } catch VFSError.other("ssh", _, _) {
            // The refusal came during the login.
        }
        // Perhaps a server without SFTP. Once more with `cat`, which means a second login (roadmap.md section 9,
        // gap 15).
        try await transport.connect(legacySpec, prompts: prompts)
        do {
            try await fallBack(allowed: fallsBack)
        } catch {
            await transport.disconnect()
            throw error
        }
    }

    /// On the master with `sftp`. False when the server has no SFTP: the session found no subsystem, or the master
    /// ended without a failure of section 3.6. Any other failure, the loss of the network among them, is thrown.
    private func opensSFTP() async throws -> Bool {
        do {
            set(isSCP: false, checked: try await openSFTP())
            return true
        } catch VFSError.unsupported(operation: "sftp subsystem") {
            return false
        } catch {
            // What the session says of a master that ends meanwhile varies, `connectionLost` among it.
            if case .other("ssh", _, _) = await lossOfMaster(within: .seconds(2)) { return false }
            await transport.disconnect()
            throw error
        }
    }

    /// Why the master ended, if it does within `limit`.
    private func lossOfMaster(within limit: Duration) async -> VFSError? {
        let end = ContinuousClock.now + limit
        while true {
            do {
                _ = try await transport.terminalInvocation()
            } catch let error as VFSError {
                return error
            } catch {
                return nil
            }
            guard ContinuousClock.now < end else { return nil }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
    }

    /// On a master with `cat`. Remembers the server only when the SCP probe has passed.
    private func fallBack(allowed: Bool) async throws {
        do {
            // The server has SFTP after all; the master with `cat` serves it as well.
            set(isSCP: false, checked: try await openSFTP())
            return
        } catch VFSError.unsupported(operation: "sftp subsystem") where allowed {
        }
        let session = try await openSCP()
        memory.remember(spec)
        set(isSCP: true, checked: session)
    }

    private func set(isSCP: Bool, checked: BackendSession? = nil) {
        state.withLock { $0 = State(isSCP: isSCP, checked: checked) }
    }

    /// Each session probes the server again (protocols.md section 5.2), except the first after a fallback, whose probe
    /// has just passed.
    func openSession() async throws -> BackendSession {
        let (isSCP, checked) = state.withLock { state in
            defer { state.checked = nil }
            return (state.isSCP, state.checked)
        }
        if let checked { return checked }
        return try await isSCP ? openSCP() : openSFTP()
    }

    private func openSFTP() async throws -> BackendSession {
        let fileSystem = try await SFTPFileSystem.open(
            id: .connection(spec.id), on: transport, options: options, gaps: gaps)
        return BackendSession(fileSystem: fileSystem, close: { await fileSystem.disconnect() })
    }

    private func openSCP() async throws -> BackendSession {
        BackendSession(fileSystem: try await SCPFileSystem.open(id: .connection(spec.id), on: transport), close: {})
    }

    func waitForLoss() async -> VFSError { await transport.waitForLoss() }

    func terminalInvocation() async throws -> [String] { try await transport.terminalInvocation() }

    func close() async {
        await state.withLock { $0.checked.take() }?.close()
        await transport.disconnect()
    }

    /// The same login, with a master that carries `cat` (protocols.md section 3.2). A connection of type SCP cannot
    /// ask each time, which is a rule of what the app stores: `ssh` gets the same arguments for a password.
    private var legacySpec: ConnectionSpec {
        var ssh = options.ssh
        if ssh.authentication == .askEachTime { ssh.authentication = .password }
        var legacy = spec
        legacy.protocol = .scp
        legacy.options = .scp(ssh)
        return legacy
    }
}

/// The SFTP connections whose server turned out to have no SFTP, for the life of the engine. A change to what the login
/// depends on forgets it; the protocol is always SFTP.
final class NoSFTPMemory: Sendable {
    private struct Login: Hashable {
        let host: String
        let port: UInt16?
        let user: String?
        let options: ConnectionOptions

        init(_ spec: ConnectionSpec) {
            host = spec.host
            port = spec.port
            user = spec.user
            options = spec.options
        }
    }

    private let logins = Mutex<[ConnectionID: Login]>([:])

    func remembers(_ spec: ConnectionSpec) -> Bool {
        logins.withLock { logins in
            guard let login = logins[spec.id] else { return false }
            if login == Login(spec) { return true }
            logins[spec.id] = nil
            return false
        }
    }

    func remember(_ spec: ConnectionSpec) { logins.withLock { $0[spec.id] = Login(spec) } }
}
