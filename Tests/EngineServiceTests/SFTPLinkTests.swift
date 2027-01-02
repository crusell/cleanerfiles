import EngineProtocol
import Foundation
import InMemoryFS
import SFTPBackend
import TestSupport
import Testing
import VFS

@testable import EngineService
@testable import SSHTransport

/// The SFTP factory of the engine over `/usr/bin/ssh` and an `sshd` of the test's own. The key has no passphrase and the
/// key of the server is known, so `ssh` asks nothing: `cfm-askpass` would be refused in a test process, because the
/// factory checks its signature.
@Suite(
    .serialized, .tags(.ssh), .timeLimit(.minutes(5)),
    .enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/sbin/sshd")))
struct Unit_Engine_SFTPLink {
    /// What the client needs, in a folder of its own below that of the server.
    private struct Client {
        let server: LoopbackSSHServer
        let root: String
        let context: BackendContext
        let registry = BackendRegistry()

        init(_ server: LoopbackSSHServer) throws {
            self.server = server
            root = try server.makeClientFolder()
            context = BackendContext(ssh: SSHPoolHarness.settings(root, knownHosts: "known_hosts"))
        }

        func spec() -> ConnectionSpec { server.spec() }

        func processes() async throws -> [RunningProcess] { try await runningProcesses(under: "\(root)/") }

        /// The `internal-sftp` processes of the test's server.
        func sftpServers() async throws -> Set<pid_t> {
            let named = try await runningProcesses(under: "@internal-sftp").map(\.pid)
            return try await server.processes().intersection(named)
        }

        /// The gap records of `count` sessions on a link of its own, which is closed again.
        func gaps(_ spec: ConnectionSpec, sessions count: Int) async throws -> [SFTPGapRecord] {
            let link = try registry.makeLink(for: spec, context)
            let prompts = ConnectionPrompts(
                connection: spec.id, broker: PromptBroker(transport: AppDouble()), isReconnection: false,
                sendNotice: { _ in })
            do {
                try await link.connect(prompts: prompts)
                var gaps: [SFTPGapRecord] = []
                for _ in 0..<count {
                    let session = try await link.openSession()
                    gaps.append(try #require(session.fileSystem as? SFTPFileSystem).gaps)
                    await session.close()
                }
                await link.close()
                return gaps
            } catch {
                await link.close()
                throw error
            }
        }
    }

    // MARK: The factory

    @Test("ssh gets the keep-alive interval of the settings")
    func keepAlive() async throws {
        try await LoopbackSSHServer.run { server in
            let client = try Client(server)
            var context = client.context
            context.keepAlive = .seconds(11)
            let spec = client.spec()
            let link = try client.registry.makeLink(for: spec, context)
            let prompts = ConnectionPrompts(
                connection: spec.id, broker: PromptBroker(transport: AppDouble()), isReconnection: false,
                sendNotice: { _ in })
            do {
                try await link.connect(prompts: prompts)
                let run = URL(filePath: "\(client.root)/run")
                let files = FileManager.default.enumerator(at: run, includingPropertiesForKeys: [.isRegularFileKey])
                let texts = (files?.allObjects as? [URL] ?? [])
                    .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                    .compactMap { try? String(contentsOf: $0, encoding: .utf8) }
                #expect(texts.contains { $0.contains("ServerAliveInterval 11\n") })
            } catch {
                await link.close()
                throw error
            }
            await link.close()
        }
    }

    /// SMB is mounted by macOS (ADR 0020).
    @Test func onlySMBHasNoFactory() throws {
        let registry = BackendRegistry()
        let context = BackendContext(ssh: SSHPoolHarness.settings("/nowhere", knownHosts: "known_hosts"))
        #expect(try registry.makeLink(for: ConnectionSpec(protocol: .sftp, host: "h"), context) is SFTPLink)
        var legacy = ConnectionSpec(protocol: .scp, host: "h")
        legacy.options = .scp(SSHOptions())
        #expect(try registry.makeLink(for: legacy, context) is SSHLink)
        let others: Set<ConnectionProtocol> = [.sftp, .scp, .ftp, .ftpsExplicit, .ftpsImplicit, .s3, .webdav]
        for other in ConnectionProtocol.allCases where !others.contains(other) {
            #expect(throws: VFSError.unsupported(operation: "connect")) {
                try registry.makeLink(for: ConnectionSpec(protocol: other, host: "h"), context)
            }
        }
    }

    @Test func itNeedsTheSSHSettingsAndTheOptionsOfSFTP() {
        let registry = BackendRegistry()
        var spec = ConnectionSpec(protocol: .sftp, host: "h")
        #expect(throws: VFSError.unsupported(operation: "connect")) {
            try registry.makeLink(for: spec, BackendContext())
        }
        spec.options = .scp(SSHOptions())
        let context = BackendContext(ssh: SSHPoolHarness.settings("/nowhere", knownHosts: "known_hosts"))
        #expect(throws: VFSError.nameInvalid("options")) { try registry.makeLink(for: spec, context) }
    }

    #if DEBUG
        /// So that a test of the whole engine reads no file of the user.
        @Test(arguments: [false, true])
        func aDebugEngineTakesTheHomeOfTheTest(isThere: Bool) async throws {
            let support = FileManager.default.temporaryDirectory.appending(path: "cfm-\(UUID().uuidString)")
            let home = support.appending(path: "debug-home")
            try FileManager.default.createDirectory(at: isThere ? home : support, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: support) }

            let homes = Recorder<String?>()
            let engine = Engine(runtimeDirectory: "/nowhere")
            engine.backends.register(.sftp) { _, context in
                homes.append(context.ssh?.homeDirectory)
                throw VFSError.readOnly
            }
            engine.store(
                Hello(
                    sshAuthSock: nil, supportDirectory: support.path, cacheDirectory: support.path,
                    settings: EngineSettings()))
            let connecting = engine.pools.connect(
                ConnectionSpec(protocol: .sftp, host: "h"), certificatePin: nil,
                prompts: PromptBroker(transport: AppDouble()))
            await #expect(throws: VFSError.readOnly) { try await connecting() }
            let used = try #require(homes.values.first ?? nil)
            #expect((used == home.path) == isThere)
        }
    #endif

    // MARK: Against a server

    @Test func aPoolListsAndLooks() async throws {
        try await withPool { client, pool in
            try FileManager.default.createDirectory(
                atPath: "\(client.server.tree)/folder", withIntermediateDirectories: false)
            try Data("seed".utf8).write(to: URL(filePath: "\(client.server.tree)/seed.txt"))
            try await pool.connect()

            let files = try await pool.fileSystem()
            #expect(files.id == .connection(pool.spec.id))
            let tree = try DiskFileSystem.path(client.server.tree)
            var names: Set<String> = []
            for try await batch in files.list(tree) { names.formUnion(batch.map(\.name.display)) }
            #expect(names == ["folder", "seed.txt"])
            let entry = try await files.stat(tree.appending("seed.txt"), followSymlinks: false)
            #expect(entry.size == 4)
            let capabilities = try await files.capabilities(at: tree)
            #expect(capabilities.atomicRename)
            #expect(capabilities.freeSpace)
            #expect(pool.app.log.values.filter(\.isRequest) == [])
        }
    }

    @Test func aConnectionKeepsItsGapRecord() async throws {
        try await LoopbackSSHServer.run { server in
            let client = try Client(server)
            let spec = client.spec()
            let first = try await client.gaps(spec, sessions: 2)
            #expect(first[0] === first[1])
            let later = try await client.gaps(spec, sessions: 1)
            #expect(later[0] === first[0])
            let other = try await client.gaps(client.spec(), sessions: 1)
            #expect(other[0] !== first[0])
        }
    }

    @Test func aLostSessionIsReplacedOnTheSameSSHConnection() async throws {
        try await withPool { client, pool in
            try await pool.connect()
            let tree = try DiskFileSystem.path(client.server.tree)
            _ = try await pool.fileSystem().stat(tree, followSymlinks: false)
            let master = try #require(await pool.masterPID())

            // Not `endSFTPSessions`: the master has a channel of its own and ends with the last channel.
            let ofMaster = try #require(pool.serversOfMaster.values.first)
            let ofSession = try await client.sftpServers().subtracting(ofMaster)
            try #require(ofSession.count == 1)
            for pid in ofSession { #expect(kill(pid, SIGTERM) == 0) }
            try await waitUntil { (try? await client.sftpServers()) == ofMaster }

            do {
                _ = try await pool.fileSystem().stat(tree, followSymlinks: false)
            } catch VFSError.connectionLost {
                _ = try await pool.fileSystem().stat(tree, followSymlinks: false)
            }
            #expect(await pool.masterPID() == master)
            #expect(pool.links.values.count == 1)
            #expect(pool.states == [.connecting, .connected])
        }
    }

    @Test func theLossOfEverySessionIsALossOfTheLink() async throws {
        try await withPool { client, pool in
            try await pool.connect()
            let master = try #require(await pool.masterPID())
            try await client.server.endSFTPSessions()
            try await waitUntil { pool.states.count > 2 && pool.states.last == .connected }
            #expect(pool.states[2] == .reconnecting(attempt: 1))
            #expect(await pool.masterPID() != master)
            #expect(pool.links.values.count == 1)
            let tree = try DiskFileSystem.path(client.server.tree)
            _ = try await pool.fileSystem().stat(tree, followSymlinks: false)
        }
    }

    // MARK: Helpers

    /// Notes the server of the master's channel.
    private struct WatchedLink: BackendLink {
        let link: SFTPLink
        let client: Client
        let serversOfMaster: Recorder<Set<pid_t>>

        func connect(prompts: ConnectionPrompts) async throws {
            try await link.connect(prompts: prompts)
            // The master's channel and the first session, which the link opened to see that the server has SFTP.
            // Every channel's server is a child of the same `sshd`, so only the order tells them apart: the master's
            // came first, and this `sshd` numbers its processes in order.
            try await waitUntil { (try? await client.sftpServers().count) == 2 }
            serversOfMaster.append([try #require(try await client.sftpServers().min())])
        }

        func openSession() async throws -> BackendSession { try await link.openSession() }
        func waitForLoss() async -> VFSError { await link.waitForLoss() }
        func close() async { await link.close() }
    }

    /// `ConnectionPools` with the links of a new `BackendRegistry`.
    private final class Pool: Sendable {
        private final class SessionKey: Sendable {}

        let spec: ConnectionSpec
        let app = AppDouble()
        let links = Recorder<SFTPLink>()
        let serversOfMaster = Recorder<Set<pid_t>>()
        private let pools: ConnectionPools
        private let broker: PromptBroker
        private let key = SessionKey()

        init(_ client: Client) {
            spec = client.spec()
            broker = PromptBroker(transport: app)
            pools = ConnectionPools(
                localFileSystem: { InMemoryFileSystem() },
                makeLink: { [links, serversOfMaster] spec, _ in
                    let link = try #require(try client.registry.makeLink(for: spec, client.context) as? SFTPLink)
                    links.append(link)
                    return WatchedLink(link: link, client: client, serversOfMaster: serversOfMaster)
                })
            pools.begin(session: ObjectIdentifier(key), transport: app, settings: EngineSettings())
        }

        func connect() async throws { try await pools.connect(spec, certificatePin: nil, prompts: broker)() }
        func disconnect() async { await pools.disconnect(spec.id)() }
        func fileSystem() async throws -> any FileSystem { try await pools.fileSystem(spec.id) }
        func masterPID() async -> pid_t? { await links.values.last?.transport.masterPID }

        var states: [ConnectionState] {
            app.log.values.compactMap {
                if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
            }
        }
    }

    /// Disconnects also when `body` throws, and checks that no `ssh` is left then.
    private func withPool(_ body: @Sendable (Client, Pool) async throws -> Void) async throws {
        try await LoopbackSSHServer.run { server in
            let client = try Client(server)
            let pool = Pool(client)
            do {
                try await body(client, pool)
            } catch {
                await pool.disconnect()
                throw error
            }
            #expect(try await !client.processes().isEmpty)
            await pool.disconnect()
            try await waitUntil { (try? await client.processes().isEmpty) == true }
        }
    }
}
