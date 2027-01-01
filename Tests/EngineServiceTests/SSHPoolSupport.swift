import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import SSHTransport

/// `ConnectionPools` over real `ssh` processes, with a home, a runtime directory and a known_hosts file of their own.
/// No `ssh` of it tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and
/// not from `HOME`, so the config of the test's home names a key that does not exist.
final class SSHPoolHarness: Sendable {
    private final class SessionKey: Sendable {}

    /// Short, because the limit for the path of a socket is 104 bytes.
    let root: String
    /// The `host:port` of the server, and the test user there.
    let spec: ConnectionSpec
    let app = AppDouble()
    let pools: ConnectionPools
    private let broker: PromptBroker
    private let key = SessionKey()
    private let madeLinks: Recorder<SSHLink>
    private let remoteConnections = Recorder<String>()
    private let answering: Task<Void, Never>

    /// What a fault test makes shorter, and the session it uses.
    struct Options {
        var keepAliveInterval = Duration.seconds(30)
        var loginTimeLimit = Duration.seconds(50)
        var reconnectAttempts = EngineSettings().reconnectAttempts
        /// Of the delays before a reconnection.
        var delayFactor = 1.0
        /// nil for a channel to `cat`, whose file system is in memory.
        var openSession: SSHLink.OpenSession?
        /// In place of the `SSHLink` of the test, for a factory of the engine with the test's settings.
        var makeLink: (@Sendable (ConnectionSpec, BackendContext) throws -> any BackendLink)?
        var adjustSpec: @Sendable (inout ConnectionSpec) -> Void = { _ in }
    }

    /// The app double trusts every host key and answers every question for a credential with `password`.
    init(host: String, port: UInt16, user: String, password: String, options testOptions: Options = Options()) throws {
        let root = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        self.root = root
        try makeClientFolder(root)
        try writeClientConfig(root, identityFile: "\(root)/none")

        var spec = ConnectionSpec(name: "n", protocol: .sftp, host: host)
        spec.port = port
        spec.user = user
        var options = SFTPOptions()
        options.ssh.authentication = .password
        spec.options = .sftp(options)
        testOptions.adjustSpec(&spec)
        self.spec = spec

        let settings = Self.settings(root, knownHosts: "known_hosts")
        let links = Recorder<SSHLink>()
        let connections = remoteConnections
        madeLinks = links
        broker = PromptBroker(transport: app)
        pools = ConnectionPools(
            delayFactor: { testOptions.delayFactor }, localFileSystem: { InMemoryFileSystem() },
            makeLink: { spec, pin in
                if let makeLink = testOptions.makeLink {
                    return try makeLink(spec, BackendContext(certificatePin: pin, ssh: settings))
                }
                let transport = SSHProcessTransport(
                    settings: settings, connection: spec.id, peerCheck: .none,
                    loginTimeLimit: testOptions.loginTimeLimit, keepAliveInterval: testOptions.keepAliveInterval)
                let link = SSHLink(spec: spec, transport: transport) { provider in
                    if let openSession = testOptions.openSession { return try await openSession(provider) }
                    return try await Self.session(on: provider, of: spec.id, connections)
                }
                links.append(link)
                return link
            })
        var engineSettings = EngineSettings()
        engineSettings.reconnectAttempts = testOptions.reconnectAttempts
        pools.begin(session: ObjectIdentifier(key), transport: app, settings: engineSettings)

        answering = Task { [app] in
            var answered: Set<RequestID> = []
            while !Task.isCancelled {
                for case .request(let id, let request) in app.log.values where answered.insert(id).inserted {
                    do {
                        switch request {
                        case .needCredential:
                            try app.answer(id, CredentialReply.secret(Secret(bytes: password.utf8)))
                        case .confirmHostKey: try app.answer(id, HostKeyDecision.trust)
                        case .confirmCertificate: app.fail(id)
                        }
                    } catch {
                        app.fail(id)
                    }
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    static func settings(_ root: String, knownHosts: String) -> SSHTransportSettings {
        SSHTransportSettings(
            runtimeDirectory: "\(root)/run", knownHosts: KnownHostsStore(path: "\(root)/\(knownHosts)"),
            homeDirectory: "\(root)/home", userName: "test", authSocket: nil, askpassPath: askpassPath)
    }

    /// Next to the test bundle in the build folder.
    private static var askpassPath: String {
        Bundle(for: SSHPoolHarness.self).bundleURL.deletingLastPathComponent().appending(path: "cfm-askpass").path
    }

    /// A channel that has answered, so that a refusal of the server shows as `serverBusy`. It first says which
    /// connection of the server carries it.
    private static func session(
        on provider: any SSHChannelProvider, of id: ConnectionID, _ connections: Recorder<String>
    ) async throws -> BackendSession {
        let channel = try await provider.openExec(#"echo "$SSH_CONNECTION"; exec cat"#)
        do {
            var line = Data()
            while true {
                guard let byte = try await channel.read(upTo: 1) else { throw VFSError.connectionLost }
                if byte == Data("\n".utf8) { break }
                line += byte
            }
            let sent = Data(".".utf8)
            try await channel.write(sent)
            guard try await channel.read(upTo: 1) == sent else { throw VFSError.connectionLost }
            connections.append(String(decoding: line, as: UTF8.self))
        } catch {
            _ = await channel.close()
            throw error
        }
        return BackendSession(fileSystem: InMemoryFileSystem(id: .connection(id))) { _ = await channel.close() }
    }

    // MARK: The connection

    var links: [SSHLink] { madeLinks.values }
    /// `SSH_CONNECTION` of every session that was opened: client address and port, server address and port.
    var connectionsOfSessions: [String] { remoteConnections.values }

    /// In a task, with the command given before this returns.
    func connect() -> Task<Void, any Error> {
        let work = pools.connect(spec, certificatePin: nil, prompts: broker)
        return Task { try await work() }
    }

    /// With another spec of the same connection, as after an edit.
    func connect(_ changed: ConnectionSpec) -> Task<Void, any Error> {
        let work = pools.connect(changed, certificatePin: nil, prompts: broker)
        return Task { try await work() }
    }

    func disconnect() async { await pools.disconnect(spec.id)() }

    /// Four at the same time.
    func openFourTransferSessions() async throws -> [TransferSession] {
        let pools = pools
        let id = spec.id
        return try await withThrowingTaskGroup(of: TransferSession.self) { group in
            for _ in 0..<4 { group.addTask { try await pools.openTransferSession(.connection(id)) } }
            return try await group.reduce(into: []) { $0.append($1) }
        }
    }

    /// The process id of the master of the only link.
    func masterPID() async -> pid_t? { await links.first?.transport.masterPID }

    var states: [ConnectionState] {
        app.log.values.compactMap {
            if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
        }
    }

    var passwordQuestions: Int {
        app.log.values.count {
            if case .request(_, .needCredential(let request)) = $0 { request.kind == .password } else { false }
        }
    }

    var hostKeyQuestions: Int {
        app.log.values.count { if case .request(_, .confirmHostKey) = $0 { true } else { false } }
    }

    // MARK: Processes

    /// The `ssh` processes of this test: every one has the unique `root` in its arguments.
    func processes() async throws -> [RunningProcess] { try await runningProcesses(under: root) }

    /// How long after `start` no process of this test was left. Gives up after 5 s.
    func timeUntilNoProcess(since start: ContinuousClock.Instant) async throws -> Duration {
        while try await !processes().isEmpty, ContinuousClock.now - start < .seconds(5) {
            try await Task.sleep(for: .milliseconds(20))
        }
        return ContinuousClock.now - start
    }

    /// Ends the connection and everything of the test, also after a failure.
    fileprivate func tearDown() async throws {
        await disconnect()
        answering.cancel()
        defer { try? FileManager.default.removeItem(atPath: root) }
        _ = try await timeUntilNoProcess(since: .now)
        #expect(try await processes().map(\.arguments) == [])
    }
}

/// Disconnects and removes the folder also when `body` throws.
func withSSHPool(_ test: SSHPoolHarness, _ body: (SSHPoolHarness) async throws -> Void) async throws {
    do {
        try await body(test)
    } catch {
        try await test.tearDown()
        throw error
    }
    try await test.tearDown()
}

/// Makes the folder of an `ssh` client with what `SSHPoolHarness.settings` expects in it.
func makeClientFolder(_ root: String) throws {
    for folder in ["", "/home", "/home/.ssh", "/run"] {
        try FileManager.default.createDirectory(
            atPath: root + folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
}

/// So that `ssh` tries no agent and no key of the real `~/.ssh`.
func writeClientConfig(_ root: String, identityFile: String) throws {
    try """
    Host *
      IdentityAgent none
      IdentitiesOnly yes
      IdentityFile \(identityFile)

    """.write(toFile: "\(root)/home/.ssh/config", atomically: true, encoding: .utf8)
}

extension LoopbackSSHServer {
    /// Makes a folder for a client of this server below `root`, with a home and a known_hosts file that has its key.
    func makeClientFolder() throws -> String {
        let folder = "\(root)/c"
        try EngineServiceTests.makeClientFolder(folder)
        let key = try String(contentsOfFile: "\(root)/host_key.pub", encoding: .utf8)
        try "[\(host)]:\(port) \(key)".write(toFile: "\(folder)/known_hosts", atomically: true, encoding: .utf8)
        return folder
    }

    /// With the key that has no passphrase.
    func spec() -> ConnectionSpec {
        var spec = ConnectionSpec(name: "n", protocol: .sftp, host: host)
        spec.port = port
        spec.user = user
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = plainKeyPath
        spec.options = .sftp(options)
        return spec
    }
}
