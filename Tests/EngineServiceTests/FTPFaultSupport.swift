import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService
@testable import FTPBackend

extension FTPTimeLimits {
    /// Of `testing.md` section 8.1.
    static let fault = FTPTimeLimits(
        connect: FaultTimeouts.connect, login: FaultTimeouts.connect, reply: FaultTimeouts.reply,
        keepAlive: FaultTimeouts.keepAliveInterval, dataStall: FaultTimeouts.dataStall, abort: FaultTimeouts.reply)
}

extension ConnectionSpec {
    /// A new connection to a test server, as the test user if `user` is nil.
    static func ftp(
        _ server: TestServer, _ protocol: ConnectionProtocol = .ftp, user: String? = nil
    ) throws -> ConnectionSpec {
        let endpoint = try #require(TestEndpoints.current.value(for: server.key)).split(separator: ":")
        var spec = ConnectionSpec(protocol: `protocol`, host: String(endpoint[0]))
        let port = try #require(UInt16(endpoint[1]))
        let testUser = try #require(TestEndpoints.user)
        spec.port = port
        spec.user = user ?? testUser
        return spec
    }
}

/// Runs `body` with a session over plain FTP beside the pool, as the test user.
func outsideThePool(_ server: TestServer, _ body: (FTPFileSystem) async throws -> Void) async throws {
    let password = try #require(TestEndpoints.password)
    let files = FTPFileSystem(
        id: .connection(UUID()),
        session: try await FTPSession.connect(to: .ftp(server), needCredential: { _ in Secret(bytes: password.utf8) }))
    try await withCleanup {
        try await body(files)
    } cleanup: {
        await files.disconnect()
    }
}

/// A new folder in the scratch folder of the test user, made and removed beside the pool. Toxiproxy is reset before the
/// folder is removed.
func withPoolFolder(on server: TestServer, _ body: (VFSPath) async throws -> Void) async throws {
    let folders = Recorder<VFSPath>()
    try await outsideThePool(server) {
        let folder = try scratch(of: $0.session).appending("fault-\(UUID().uuidString)")
        try await $0.createDirectory(folder)
        folders.append(folder)
    }
    let folder = try #require(folders.values.first)
    try await withCleanup {
        try await body(folder)
    } cleanup: {
        try await Toxiproxy.current?.reset()
        // The server can have too many sessions or too few ports for a moment after the test.
        try await waitUntil {
            do {
                try await outsideThePool(server) { try await $0.removeTree(folder) }
                return true
            } catch let error as VFSError where error.isRetryable {
                return false
            }
        }
    }
}

func scratch(of session: FTPSession) throws -> VFSPath {
    let home = try #require(session.home).split(separator: UInt8(ascii: "/"))
    return try VFSPath(components: home.map { FileName(raw: Data($0)) }).appending("scratch")
}

/// The real pools with the links of `FTPLinks` and one connection to a server that is a process of its own, on the
/// clocks of the system. `FTPPoolHarness` is for a server in this process.
final class FTPFaultHarness: Sendable {
    struct Setup: Sendable {
        /// Short, from `FaultTimeouts`, where a test waits for one of them.
        var limits = FTPTimeLimits()
        var reusesTLSSession = true
        /// The endpoint of each new control connection. nil: that of the spec.
        var endpoint: (@Sendable () -> (host: String, port: UInt16))?
    }

    private final class SessionKey: Sendable {}

    let spec: ConnectionSpec
    let app: AppDouble
    let pools: ConnectionPools
    /// The local file system of the pools.
    let local = InMemoryFileSystem()
    private let broker: PromptBroker
    private let key = SessionKey()
    private let madeLinks = Recorder<Void>()
    private let madeSessions = Recorder<FTPSession>()
    private let answering = Recorder<Task<Void, Never>>()

    /// The system of the test trusts the test authority too.
    init(spec: ConnectionSpec, setup: Setup = Setup(), settings: EngineSettings = EngineSettings()) {
        self.spec = spec
        app = AppDouble()
        broker = PromptBroker(transport: app)
        let factory = FTPLinks(
            limits: setup.limits,
            evaluate: {
                let authority = try Integration_FTP_Certificates().certificate("ca")
                return try await SystemTrust(extraAnchors: [authority]).evaluate($0, host: $1)
            },
            open: { [madeSessions] spec, verify, needCredential, limits, clock in
                var spec = spec
                if let endpoint = setup.endpoint?() { (spec.host, spec.port) = (endpoint.host, endpoint.port) }
                let connection = try await FTPConnection.open(
                    spec, verifyCertificate: verify, needCredential: needCredential, limits: limits, clock: clock,
                    reusesTLSSession: setup.reusesTLSSession)
                madeSessions.append(connection.session)
                return connection
            })
        pools = ConnectionPools(
            // The first delay of a reconnection is 1 s times this.
            delayFactor: { FaultTimeouts.backOffStep / .seconds(1) },
            localFileSystem: { [local] in local },
            makeLink: { [madeLinks] spec, pin in
                let context = BackendContext(certificatePin: pin, keepAlive: setup.limits.keepAlive)
                let link = try factory.makeLink(spec, context)
                madeLinks.append(())
                return link
            })
        pools.begin(session: ObjectIdentifier(key), transport: app, settings: settings)
    }

    /// In a task, with the command given before this returns.
    func connect(pin: Data? = nil) -> Task<Void, any Error> {
        let work = pools.connect(spec, certificatePin: pin, prompts: broker)
        return Task { try await work() }
    }

    /// The next question about a certificate, when it can be answered. Those for a password are left out.
    func nextCertificateQuestion() async throws -> (id: RequestID, request: CertificateRequest) {
        try await withDeadline(.seconds(30)) { [app] in
            // In a task of its own, because `nextQuestion` does not survive a cancellation.
            await Task {
                while true {
                    let question = await app.nextQuestion()
                    if case .confirmCertificate(let request) = question.request { return (question.id, request) }
                }
            }.value
        }
    }

    /// Answers every question for a password with `password`, until the task is cancelled or `close`.
    @discardableResult
    func answerPasswords(with password: String) -> Task<Void, Never> {
        let task = Task { [app] in
            while !Task.isCancelled {
                // All of them each time: the log has a question a moment before it can be answered, and a second answer
                // does nothing.
                for case .request(let id, .needCredential(let request)) in app.log.values
                where request.kind == .password {
                    do {
                        try app.answer(id, CredentialReply.secret(Secret(bytes: password.utf8)))
                    } catch {
                        app.fail(id)
                    }
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        answering.append(task)
        return task
    }

    var passwordQuestions: Int {
        app.log.values.count {
            if case .request(_, .needCredential(let request)) = $0 { request.kind == .password } else { false }
        }
    }

    /// Of every kind.
    var questions: Int { app.log.values.count(where: \.isRequest) }

    /// Every session that has logged in, over all links.
    var sessions: [FTPSession] { madeSessions.values }

    /// The number of links that the pool has made.
    var links: Int { madeLinks.values.count }

    var states: [ConnectionState] {
        app.log.values.compactMap {
            if case .event(.connectionStateChanged(let change)) = $0 { change.state } else { nil }
        }
    }

    var status: SessionStatus { pools.status(of: .connection(spec.id)) }

    /// A request of the browse session that needs no data connection.
    func look() async throws { _ = try await pools.fileSystem(spec.id).stat(.root, followSymlinks: false) }

    /// Closes the connections at the proxy and refuses new ones. Returns when the pool tries to connect again, which it
    /// does for as long as 6 s. The link does not watch for a loss, so a request has to find it.
    func loseConnection(at proxy: String) async throws {
        try await #require(Toxiproxy.current).setEnabled(false, proxy: proxy)
        await #expect(throws: VFSError.connectionLost) { try await look() }
        try await waitUntil { [self] in if case .reconnecting = states.last { true } else { false } }
    }

    /// The end: nobody answers any more. For a later `connect` call `disconnect` of the pools.
    func close() async {
        await pools.disconnect(spec.id)()
        for task in answering.values { task.cancel() }
    }
}

// MARK: - Jobs

extension FTPFaultHarness {
    struct Run {
        /// Every state that the job had, in order.
        let states: [JobState]
        /// Of each transfer session that the queue did not get.
        let refusals: [VFSError]
        /// Of each attempt at an item that failed.
        let failures: [VFSError]
    }

    /// Copies files of the root of `local` to `folder` with the real queue over the pools. `onFailure` runs after each
    /// attempt at an item that failed, before the queue hears of it.
    func copy(
        _ names: [String], to folder: VFSPath, onFailure: @escaping @Sendable (VFSError) async throws -> Void = { _ in }
    ) async throws -> Run {
        let id = FileSystemID.connection(spec.id)
        let states = Recorder<JobState>()
        let sessions = Sessions(pools: pools)
        let performer = Performer(onFailure: onFailure)
        let directory = FileManager.default.temporaryDirectory.appending(path: "fault-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = TransferQueue(
            journal: try Journal(directory: directory, engineBuild: "1"), sessions: sessions,
            settings: EngineSettings(), clock: .system, performer: performer,
            retry: RetryPolicy(jitter: { FaultTimeouts.backOffStep / .seconds(1) }),
            onJobChange: { states.append($0.state) })
        pools.observe(
            statusChanged: { [weak queue] in Task { await queue?.sessionsChanged() } }, jobFileSystems: { [id] })
        try await withCleanup {
            try await queue.submit(
                JobSpec(
                    operation: .copy(
                        sources: names.map { SourceRef(location: Location(fileSystem: .local, path: .named($0))) },
                        destinationDirectory: Location(fileSystem: id, path: folder))))
            try await withDeadline(.seconds(60)) {
                while states.values.last.map({ $0.isTerminal || $0 == .paused }) != true {
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
        } cleanup: {
            _ = await queue.endInOrder()
            await queue.waitUntilStopped()
        }
        return Run(states: states.values, refusals: sessions.refusals.values, failures: performer.failures.values)
    }

    private struct Sessions: SessionProvider {
        let pools: ConnectionPools
        let refusals = Recorder<VFSError>()

        func status(of fileSystem: FileSystemID) -> SessionStatus { pools.status(of: fileSystem) }
        func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
            try await pools.browseSession(fileSystem)
        }
        func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
            do {
                return try await pools.openTransferSession(fileSystem)
            } catch {
                if let error = error as? VFSError { refusals.append(error) }
                throw error
            }
        }
    }

    private struct Performer: ItemPerformer {
        let onFailure: @Sendable (VFSError) async throws -> Void
        let failures = Recorder<VFSError>()
        private let path = DataPath()

        init(onFailure: @escaping @Sendable (VFSError) async throws -> Void) { self.onFailure = onFailure }

        func perform(_ work: ItemWork) async throws -> ItemDetails {
            do {
                return try await path.perform(work)
            } catch {
                if let error = error as? VFSError {
                    failures.append(error)
                    try await onFailure(error)
                }
                throw error
            }
        }

        func removeMany(
            _ items: [TransferItem], on fileSystem: any FileSystem
        ) async throws -> [JobItemID: VFSError] { try await path.removeMany(items, on: fileSystem) }

        func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
            try await path.discard(item, on: destination)
        }

        func takeBack(
            _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
        ) async throws -> TakenBack { try await path.takeBack(item, cycle, on: fileSystem) }
    }
}
