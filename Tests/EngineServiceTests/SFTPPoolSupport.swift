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

/// What the engine makes for one SFTP connection, over `sshd-main`: the link of the registry, the pool, the transfer
/// queue and the local file system. The login is with the generated key, and the key of the server is known from the
/// start, so `ssh` asks nothing (see `Unit_Engine_SFTPLink`).
///
/// No `ssh` of it tries an agent or a key of the real `~/.ssh`: `ssh` takes that folder from the password database and
/// not from `HOME`, so the config of the test's home names the key of the test.
final class SFTPPoolHarness: Sendable {
    /// A connection that was made for one job, and what it has seen.
    struct Result: Sendable {
        let job: Job
        let duration: Duration
        /// The most transfer sessions that were open at the same time.
        let peak: Int
        /// The limit of the pool at every change of its status and at the end.
        let slots: [Int?]
        let states: [ConnectionState]
    }

    private final class SessionKey: Sendable {}

    let spec: ConnectionSpec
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
    private let sessions = SessionCounter()
    private let slots = Recorder<Int?>()

    fileprivate init() throws {
        let root = "/tmp/cfm-\(UUID().uuidString.prefix(8))"
        self.root = root
        let data = FileManager.default.temporaryDirectory.appending(path: name)
        self.data = data
        source = try Self.path(data.path).appending("source")
        back = try Self.path(data.path).appending("back")
        do {
            for folder in ["", "/home", "/home/.ssh", "/run"] {
                try FileManager.default.createDirectory(
                    atPath: root + folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            for folder in ["source", "back"] {
                try FileManager.default.createDirectory(
                    at: data.appending(path: folder), withIntermediateDirectories: true)
            }
            spec = try Self.logIn(root)

            let registry = BackendRegistry()
            local = try registry.fileSystem(.local)
            let context = BackendContext(ssh: SSHPoolHarness.settings(root, knownHosts: "known_hosts"))
            broker = PromptBroker(transport: app)
            pools = ConnectionPools(
                localFileSystem: { try registry.fileSystem(.local) },
                makeLink: { [sessions] spec, _ in
                    CountingLink(link: try registry.makeLink(for: spec, context), sessions: sessions)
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
        let id = spec.id
        pools.observe(
            statusChanged: { [weak pools, weak queue, slots] in
                if let pools { slots.append(pools.status(of: .connection(id)).transferSlots) }
                Task { await queue?.sessionsChanged() }
            },
            jobFileSystems: { [.connection(id)] })
    }

    /// Writes the files of the client below `root`.
    private static func logIn(_ root: String) throws -> ConnectionSpec {
        let endpoint = try #require(TestEndpoints.sshMain).split(separator: ":")
        let host = String(try #require(endpoint.first))
        let port = try #require(endpoint.last.flatMap { UInt16($0) })

        // A copy, because `ssh` refuses a key that others can read.
        let key = "\(root)/id_ed25519"
        try FileManager.default.copyItem(
            atPath: "\(try #require(TestEndpoints.keyDirectory))/id_ed25519", toPath: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key)
        try """
        Host *
          IdentityAgent none
          IdentitiesOnly yes
          IdentityFile \(key)

        """.write(toFile: "\(root)/home/.ssh/config", atomically: true, encoding: .utf8)
        let pki = try #require(TestEndpoints.current.value(for: "CFM_TEST_PKI_DIR"))
        let hostKey = try String(contentsOfFile: "\(pki)/hostkeys/main.pub", encoding: .utf8)
        try "[\(host)]:\(port) \(hostKey)".write(toFile: "\(root)/known_hosts", atomically: true, encoding: .utf8)

        var spec = ConnectionSpec(name: "n", protocol: .sftp, host: host)
        spec.port = port
        spec.user = TestEndpoints.user
        var options = SFTPOptions()
        options.ssh.authentication = .key
        options.ssh.privateKeyPath = key
        spec.options = .sftp(options)
        return spec
    }

    /// The path of a local file or folder as the file system of the engine has it.
    static func path(_ path: String) throws -> VFSPath {
        try path.split(separator: "/").reduce(.root) { try $0.appending(String($1)) }
    }

    // MARK: The connection

    var remoteID: FileSystemID { .connection(spec.id) }

    /// The browse session.
    func remote() async throws -> any FileSystem { try await pools.fileSystem(spec.id) }

    func remoteFolder() throws -> VFSPath {
        try #require(sessions.loginFolder).appending("scratch").appending(name)
    }

    fileprivate func connect() async throws {
        let work = pools.connect(spec, certificatePin: nil, prompts: broker)
        try await withDeadline(.seconds(60)) { try await work() }
    }

    /// Runs the job on a new connection, because the pool keeps a session for a while after its use: so each session
    /// that is counted is one that this job needed while it used the others.
    func run(_ operation: JobSpec.Operation, within limit: Duration) async throws -> Result {
        await pools.disconnect(spec.id)()
        sessions.reset()
        let (messagesBefore, slotsBefore) = (app.log.values.count, slots.values.count)
        try await connect()

        let start = ContinuousClock.now
        let id = try await queue.submit(JobSpec(operation: operation))
        let job = try await withDeadline(limit) { [ends] in
            while true {
                if let job = ends.values.last(where: { $0.id == id }) { return job }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        let duration = ContinuousClock.now - start

        let messages = app.log.values.dropFirst(messagesBefore)
        #expect(messages.filter(\.isRequest) == [])
        return Result(
            job: job, duration: duration, peak: sessions.peak,
            slots: slots.values.dropFirst(slotsBefore) + [pools.status(of: remoteID).transferSlots],
            states: messages.compactMap {
                if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
            })
    }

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
            // Nothing was made on the server if there was no connection.
            guard sessions.loginFolder != nil else { return }
            try await connect()
            let (files, folder) = (try await remote(), try remoteFolder())
            do { try await files.removeTree(folder) } catch VFSError.notFound {}
        } cleanup: { [pools, spec, root] in
            await pools.disconnect(spec.id)()
            try await waitUntil { (try? await runningProcesses(under: root).isEmpty) == true }
        }
    }
}

/// Connects, makes the folder of the test on the server, and removes everything also when `body` throws.
func withSFTPPool(_ body: (SFTPPoolHarness) async throws -> Void) async throws {
    let test = try SFTPPoolHarness()
    try await withCleanup {
        try await test.connect()
        try await test.remote().createDirectory(test.remoteFolder())
        try await body(test)
    } cleanup: {
        try await test.tearDown()
    }
}

extension VFSPath {
    /// For Foundation, which is not what the engine reads and writes with.
    var localPath: String { "/" + components.map(\.display).joined(separator: "/") }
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
            sessions.found(
                try VFSPath(
                    components: files.session.home.split(separator: UInt8(ascii: "/")).map {
                        FileName(raw: Data($0))
                    }))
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
