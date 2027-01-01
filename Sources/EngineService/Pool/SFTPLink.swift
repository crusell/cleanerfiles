import SCPBackend
import SFTPBackend
import SSHTransport
import Synchronization
import VFS

/// An SFTP connection, which becomes one of legacy SCP when the server has no SFTP and `ssh.fallBackToSCP` is on
/// (protocols.md section 4.2, step 1).
final class SFTPLink: BackendLink {
    private enum Mode {
        case sftp, scp
    }

    let transport: SSHProcessTransport
    private let spec: ConnectionSpec
    private let options: SFTPOptions
    private let gaps: SFTPGapRecord
    private let memory: NoSFTPMemory
    private let mode = Mutex(Mode.sftp)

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

    /// Whether the sessions are those of legacy SCP.
    var isLegacySCP: Bool { mode.withLock { $0 == .scp } }

    func connect(prompts: ConnectionPrompts) async throws {
        // Starts nothing, and throws unless the master still stands.
        if (try? await transport.terminalInvocation()) != nil { return }
        let prompts = SSHPrompts(prompts: prompts)
        let fallsBack = options.fallBackToSCP
        // Known to have no SFTP: the master carries `cat` from the start, and there is one login.
        if fallsBack, memory.remembers(spec) {
            try await transport.connect(Self.legacy(spec, options), prompts: prompts)
            mode.withLock { $0 = .scp }
            return
        }
        do {
            try await transport.connect(spec, prompts: prompts)
            mode.withLock { $0 = .sftp }
        } catch VFSError.other("ssh", _, _) {
            // The master's `sftp` channel ended after the login without a failure of section 3.6: perhaps a server
            // without SFTP. Once more with `cat`, which means a second login (roadmap.md section 9, gap 15).
            try await transport.connect(Self.legacy(spec, options), prompts: prompts)
            do {
                try await fallBack(allowed: fallsBack)
            } catch {
                await transport.disconnect()
                throw error
            }
        }
    }

    /// On a master with `cat`. Remembers the server only when the SCP probe has passed.
    private func fallBack(allowed: Bool) async throws {
        do {
            let session = try await openSFTP()
            // The server has SFTP after all; the master with `cat` serves it as well.
            await session.close()
            mode.withLock { $0 = .sftp }
            return
        } catch VFSError.unsupported(operation: "sftp subsystem") where allowed {
        }
        _ = try await SCPFileSystem.open(id: .connection(spec.id), on: transport)
        memory.remember(spec)
        mode.withLock { $0 = .scp }
    }

    /// Each session probes the server again (protocols.md section 5.2).
    func openSession() async throws -> BackendSession {
        if isLegacySCP {
            let fileSystem = try await SCPFileSystem.open(id: .connection(spec.id), on: transport)
            return BackendSession(fileSystem: fileSystem, close: {})
        }
        return try await openSFTP()
    }

    private func openSFTP() async throws -> BackendSession {
        let fileSystem = try await SFTPFileSystem.open(
            id: .connection(spec.id), on: transport, options: options, gaps: gaps)
        return BackendSession(fileSystem: fileSystem, close: { await fileSystem.disconnect() })
    }

    func waitForLoss() async -> VFSError { await transport.waitForLoss() }

    func close() async { await transport.disconnect() }

    /// The same login, with a master that carries `cat` (protocols.md section 3.2).
    private static func legacy(_ spec: ConnectionSpec, _ options: SFTPOptions) -> ConnectionSpec {
        var legacy = spec
        legacy.protocol = .scp
        legacy.options = .scp(options.ssh)
        return legacy
    }
}

/// The SFTP connections whose server turned out to have no SFTP, for the life of the engine. A change to what the login
/// depends on forgets it.
final class NoSFTPMemory: Sendable {
    private struct Login: Hashable {
        let `protocol`: ConnectionProtocol
        let host: String
        let port: UInt16?
        let user: String?
        let options: ConnectionOptions

        init(_ spec: ConnectionSpec) {
            `protocol` = spec.protocol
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
