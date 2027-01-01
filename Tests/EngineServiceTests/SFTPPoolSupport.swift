import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import SFTPBackend
@testable import SSHTransport

/// What the engine makes for an SFTP connection to `sshd-main`, and for one to another server if a test asks for it: the
/// links of the registry, the pool, the transfer queue and the local file system. The login is with the generated key,
/// and the key of each server is known from the start, so `ssh` asks nothing (see `Unit_Engine_SFTPLink`).
///
/// No `ssh` of it tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and
/// not from `HOME`, so the config of the test's home names the key of the test.
final class SFTPPoolHarness: Sendable {
    /// What a connection that was made for one run has seen.
    struct Use: Sendable {
        /// The most transfer sessions that were open at the same time.
        let peak: Int
        /// The limit of the pool at every change of its status and at the end.
        let slots: [Int?]
        let states: [ConnectionState]
    }

    struct Result: Sendable {
        /// In the order of their operations.
        let jobs: [Job]
        let duration: Duration
        /// Of `sshd-main`, and then of the other server.
        let uses: [Use]

        var job: Job { jobs[0] }
        var peak: Int { uses[0].peak }
        var slots: [Int?] { uses[0].slots }
        var states: [ConnectionState] { uses[0].states }
    }

    private struct Connection: Sendable {
        let spec: ConnectionSpec
        let sessions = SessionCounter()
        let slots = Recorder<Int?>()
        var id: FileSystemID { .connection(spec.id) }
    }

    private final class SessionKey: Sendable {}

    /// `sshd-main`, and then the other server if there is one.
    private let connections: [Connection]
    let local: any FileSystem
    /// Two empty folders on this Mac.
    let source: VFSPath
    let back: VFSPath
    /// Of the folder of the test on the server.
    private let name = "local-to-sftp-\(UUID().uuidString)"

    /// Short, because the limit for the path of a socket is 104 bytes.
    private let root: String
    /// Holds `source` and `back`.
    private let data: URL
    private let app = AppDouble()
    private let broker: PromptBroker
    private let key = SessionKey()
    private let pools: ConnectionPools
    private let queue: TransferQueue
    private let ends = Recorder<Job>()

    /// `wrapping`: what the transfers use instead of the local file system.
    fileprivate init(
        other: TestServer?, wrapping: @escaping @Sendable (any FileSystem) -> any FileSystem
    ) async throws {
        let root = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        self.root = root
        let data = FileManager.default.temporaryDirectory.appending(path: name)
        self.data = data
        source = try DiskFileSystem.path(data.path).appending("source")
        back = try DiskFileSystem.path(data.path).appending("back")
        do {
            try makeClientFolder(root)
            for folder in ["source", "back"] {
                try FileManager.default.createDirectory(
                    at: data.appending(path: folder), withIntermediateDirectories: true)
            }
            let connections = try await Self.logIn(root, to: [.sshMain] + (other.map { [$0] } ?? [])).map(
                Connection.init)
            self.connections = connections

            let registry = BackendRegistry()
            local = try registry.fileSystem(.local)
            let context = BackendContext(ssh: SSHPoolHarness.settings(root, knownHosts: "known_hosts"))
            broker = PromptBroker(transport: app)
            pools = ConnectionPools(
                localFileSystem: { wrapping(try registry.fileSystem(.local)) },
                makeLink: { spec, _ in
                    let connection = try #require(connections.first { $0.spec.id == spec.id })
                    return CountingLink(link: try registry.makeLink(for: spec, context), sessions: connection.sessions)
                })
            // More than the connection allows, so that it is the pool that sets the limit.
            var settings = EngineSettings()
            settings.runningItems = 8
            pools.begin(session: ObjectIdentifier(key), transport: app, settings: settings)
            queue = TransferQueue(
                journal: try Journal(directory: URL(filePath: "\(root)/journal"), engineBuild: "1"),
                sessions: pools, settings: settings, clock: .system, performer: DataPath(),
                onJobChange: { [ends] in if $0.state.isTerminal || $0.state == .paused { ends.append($0) } })
        } catch {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(at: data)
            throw error
        }
        pools.observe(
            statusChanged: { [weak pools, weak queue, connections] in
                if let pools {
                    for connection in connections {
                        connection.slots.append(pools.status(of: connection.id).transferSlots)
                    }
                }
                Task { await queue?.sessionsChanged() }
            },
            jobFileSystems: { [connections] in Set(connections.map(\.id)) })
    }

    /// Writes the files of the client below `root`.
    private static func logIn(_ root: String, to servers: [TestServer]) async throws -> [ConnectionSpec] {
        // A copy, because `ssh` refuses a key that others can read.
        let key = "\(root)/id_ed25519"
        try FileManager.default.copyItem(
            atPath: "\(try #require(TestEndpoints.keyDirectory))/id_ed25519", toPath: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)
        try writeClientConfig(root, identityFile: key)

        var (specs, known) = ([ConnectionSpec](), "")
        for server in servers {
            let endpoint = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
            let host = String(try #require(endpoint.first))
            let port = try #require(endpoint.last.flatMap { UInt16($0) })
            if server.key == TestServer.sshMain.key {
                let pki = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR"))
                let hostKey = try String(contentsOfFile: "\(pki)/hostkeys/main.pub", encoding: .utf8)
                known += "[\(host)]:\(port) \(hostKey)"
            } else {
                // It makes its key itself.
                known += try await output(of: "/usr/bin/ssh-keyscan", ["-T", "10", "-p", "\(port)", host])
            }

            var spec = ConnectionSpec(name: "n", protocol: .sftp, host: host)
            spec.port = port
            spec.user = TestEndpoints.user
            var options = SFTPOptions()
            options.ssh.authentication = .key
            options.ssh.privateKeyPath = key
            spec.options = .sftp(options)
            specs.append(spec)
        }
        try known.write(toFile: "\(root)/known_hosts", atomically: true, encoding: .utf8)
        return specs
    }

    private static func output(of program: String, _ arguments: [String]) async throws -> String {
        try await onDedicatedThread {
            let (process, output) = (Process(), Pipe())
            process.executableURL = URL(filePath: program)
            process.arguments = arguments
            process.standardOutput = output
            // Comments with the version of the server.
            process.standardError = FileHandle.nullDevice
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            try #require(process.terminationStatus == 0 && !data.isEmpty, "\(program)")
            return String(decoding: data, as: UTF8.self)
        }
    }

    // MARK: The connection

    var spec: ConnectionSpec { connections[0].spec }
    var remoteID: FileSystemID { connections[0].id }
    /// Only with another server.
    var otherID: FileSystemID { connections[1].id }

    /// The browse session, of `sshd-main` if nothing else is said.
    func remote(_ id: FileSystemID? = nil) async throws -> any FileSystem {
        try await pools.fileSystem(connection(id).spec.id)
    }

    func remoteFolder(_ id: FileSystemID? = nil) throws -> VFSPath {
        try #require(connection(id).sessions.loginFolder).appending("scratch").appending(name)
    }

    private func connection(_ id: FileSystemID?) throws -> Connection {
        try #require(connections.first { $0.id == id ?? remoteID })
    }

    fileprivate func connect() async throws {
        for connection in connections {
            let work = pools.connect(connection.spec, certificatePin: nil, prompts: broker)
            try await withDeadline(.seconds(60)) { try await work() }
        }
    }

    fileprivate func makeRemoteFolders() async throws {
        for connection in connections {
            try await remote(connection.id).createDirectory(remoteFolder(connection.id))
        }
    }

    /// Runs the jobs at the same time on new connections, because the pool keeps a session for a while after its use: so
    /// each session that is counted is one that these jobs needed while they used the others.
    func run(_ operations: JobSpec.Operation..., within limit: Duration) async throws -> Result {
        for connection in connections {
            await pools.disconnect(connection.spec.id)()
            connection.sessions.reset()
        }
        let (messagesBefore, slotsBefore) = (app.log.values.count, connections.map(\.slots.values.count))
        try await connect()

        let start = ContinuousClock.now
        var ids: [JobID] = []
        for operation in operations { ids.append(try await submit(operation)) }
        let jobs = try await withDeadline(limit) { [ends, ids] in
            while true {
                let jobs = ids.compactMap { id in ends.values.last { $0.id == id } }
                if jobs.count == ids.count { return jobs }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let duration = ContinuousClock.now - start

        let messages = app.log.values.dropFirst(messagesBefore)
        #expect(messages.filter(\.isRequest) == [])
        return Result(
            jobs: jobs, duration: duration,
            uses: zip(connections, slotsBefore).map { connection, before in
                Use(
                    peak: connection.sessions.peak,
                    slots: connection.slots.values.dropFirst(before) + [pools.status(of: connection.id).transferSlots],
                    states: messages.compactMap {
                        guard case .event(.connectionStateChanged(let change)) = $0,
                            change.connection == connection.spec.id
                        else { return nil }
                        return change.state
                    })
            })
    }

    /// Does not wait for the job.
    func submit(_ operation: JobSpec.Operation) async throws -> JobID {
        try await queue.submit(JobSpec(operation: operation))
    }

    func job(_ id: JobID) async throws -> Job { try #require(try await queue.jobs().first { $0.id == id }) }

    // MARK: The end

    /// Ends everything of the test and removes its folders, also after a failure.
    fileprivate func tearDown() async throws {
        defer {
            try? FileManager.default.removeItem(atPath: root)
            try? FileManager.default.removeItem(at: data)
        }
        // After a failure a job can still be writing.
        _ = await queue.endInOrder()
        await queue.waitUntilStopped()
        try await withCleanup {
            // Nothing was made on the servers if there was no connection.
            guard connections.allSatisfy({ $0.sessions.loginFolder != nil }) else { return }
            try await connect()
            for connection in connections {
                let (files, folder) = (try await remote(connection.id), try remoteFolder(connection.id))
                do { try await files.removeTree(folder) } catch VFSError.notFound {}
            }
        } cleanup: { [pools, connections, root] in
            for connection in connections { await pools.disconnect(connection.spec.id)() }
            try await waitUntil { (try? await runningProcesses(under: root).isEmpty) == true }
        }
    }
}

/// Connects, makes the folder of the test on each server, and removes everything also when `body` throws.
func withSFTPPool(
    alsoTo other: TestServer? = nil,
    wrapping: @escaping @Sendable (any FileSystem) -> any FileSystem = { $0 },
    _ body: (SFTPPoolHarness) async throws -> Void
) async throws {
    let test = try await SFTPPoolHarness(other: other, wrapping: wrapping)
    try await withCleanup {
        try await test.connect()
        try await test.makeRemoteFolders()
        try await body(test)
    } cleanup: {
        try await test.tearDown()
    }
}

/// Counts the sessions of transfers from the begin of the opening to the end of the closing.
private final class SessionCounter: Sendable {
    private struct State {
        var open = 0
        var peak = 0
        var loginFolder: VFSPath?
    }

    private let state = Mutex(State())

    var peak: Int { state.withLock { $0.peak } }
    /// Of the first session.
    var loginFolder: VFSPath? { state.withLock { $0.loginFolder } }

    func began() {
        state.withLock {
            $0.open += 1
            $0.peak = max($0.peak, $0.open)
        }
    }

    func ended() { state.withLock { $0.open -= 1 } }

    func found(_ folder: VFSPath) { state.withLock { $0.loginFolder = folder } }

    /// Call it while there is no connection. Nothing may be left open then.
    func reset() {
        let open = state.withLock {
            $0.peak = 0
            return $0.open
        }
        #expect(open == 0)
    }
}

/// Passes everything on. The first session of a link is the browse session, which is not counted; the pool opens another
/// one only after a loss, which the states of the connection show.
private final class CountingLink: BackendLink {
    private let link: any BackendLink
    private let sessions: SessionCounter
    private let hasBrowseSession = Mutex(false)

    init(link: any BackendLink, sessions: SessionCounter) {
        self.link = link
        self.sessions = sessions
    }

    func connect(prompts: ConnectionPrompts) async throws { try await link.connect(prompts: prompts) }
    func waitForLoss() async -> VFSError { await link.waitForLoss() }
    func close() async { await link.close() }

    func openSession() async throws -> BackendSession {
        let isBrowseSession = hasBrowseSession.withLock { has in
            defer { has = true }
            return !has
        }
        if isBrowseSession {
            let session = try await link.openSession()
            let files = try #require(session.fileSystem as? SFTPFileSystem)
            sessions.found(try DiskFileSystem.path(String(decoding: files.session.home, as: UTF8.self)))
            return session
        }
        sessions.began()
        do {
            let session = try await link.openSession()
            // The pool may close a session more than once.
            let isCounted = Mutex(true)
            return BackendSession(fileSystem: session.fileSystem) { [sessions] in
                await session.close()
                let isFirst = isCounted.withLock { isCounted in
                    defer { isCounted = false }
                    return isCounted
                }
                if isFirst { sessions.ended() }
            }
        } catch {
            sessions.ended()
            throw error
        }
    }
}
