import Diagnostics
import EngineProtocol
import Foundation
import InMemoryFS
import Synchronization
import TestSupport
import TransferEngine
import VFS

@testable import EngineService

/// A server of which the test decides what each step does. Without a decision a step succeeds at once.
final class FakeServer: Sendable {
    enum Step: Sendable {
        case fail(VFSError)
        /// Waits for the gate, or until the task is cancelled or the link is closed.
        case wait(Gate)
        /// Waits for the gate and hears nothing else.
        case waitDeaf(Gate)
        case askForPassword
        case askAboutHostKey
        case hostKeyNotSaved
    }

    struct State {
        var connectSteps: [Step] = []
        var openSteps: [Step] = []
        /// All sessions together, the browse session included. More are refused with `serverBusy`.
        var sessionLimit = Int.max
        /// As FTP does: a session is of no use after a cancelled request.
        var breaksOnCancel = false
        /// While set, closing a session waits for this.
        var closingGate: Gate?
        var hasLossSignal = true
        var capabilities = Capabilities.inMemoryDefault
        var makeError: VFSError?

        var links: [FakeLink] = []
        var connects = 0
        var lastSession = 0
        var open: Set<Int> = []
        var closed: [Int] = []
        var broken: Set<Int> = []
        var pins: [Data?] = []
    }

    let state = Mutex(State())

    func set(_ change: (inout State) -> Void) { state.withLock { change(&$0) } }

    var links: [FakeLink] { state.withLock { $0.links } }
    var connects: Int { state.withLock { $0.connects } }
    /// How many sessions were opened in all.
    var opened: Int { state.withLock { $0.lastSession } }
    var openSessions: Set<Int> { state.withLock { $0.open } }
    var closedSessions: [Int] { state.withLock { $0.closed } }

    func makeLink(pin: Data?) throws -> any BackendLink {
        try state.withLock { state in
            if let error = state.makeError { throw error }
            let link = FakeLink(self)
            state.links.append(link)
            state.pins.append(pin)
            return state.hasLossSignal ? link : SilentLink(link: link)
        }
    }

    fileprivate func take(_ steps: WritableKeyPath<State, [Step]>) -> Step? {
        state.withLock { $0[keyPath: steps].isEmpty ? nil : $0[keyPath: steps].removeFirst() }
    }
}

final class FakeLink: BackendLink {
    private let server: FakeServer
    private let loss = Gate()
    private let lossError = Mutex(VFSError.connectionLost)
    private let closing = Gate()
    private let sessions = Mutex<Set<Int>>([])

    init(_ server: FakeServer) { self.server = server }

    var isClosed: Bool { closing.isOpen }

    func lose(_ error: VFSError = .connectionLost) {
        lossError.withLock { $0 = error }
        loss.open()
    }

    func connect(prompts: ConnectionPrompts) async throws {
        server.set { $0.connects += 1 }
        try await perform(server.take(\.connectSteps), prompts)
        if closing.isOpen { throw VFSError.connectionLost }
        loss.shut()
    }

    func openSession() async throws -> BackendSession {
        try await perform(server.take(\.openSteps), nil)
        if closing.isOpen { throw VFSError.connectionLost }
        let id: Int? = server.state.withLock { state in
            guard state.open.count < state.sessionLimit else { return nil }
            state.lastSession += 1
            state.open.insert(state.lastSession)
            return state.lastSession
        }
        guard let id else { throw VFSError.serverBusy }
        _ = sessions.withLock { $0.insert(id) }
        return BackendSession(fileSystem: FakeFileSystem(server: server, session: id)) { [self] in await close(id) }
    }

    func waitForLoss() async -> VFSError {
        try? await loss.wait()
        return lossError.withLock { $0 }
    }

    func close() async {
        closing.open()
        for id in sessions.withLock({ $0 }) { end(id) }
    }

    private func close(_ id: Int) async {
        if let gate = server.state.withLock({ $0.closingGate }) { await gate.waitDeaf() }
        end(id)
    }

    private func end(_ id: Int) {
        server.set { if $0.open.remove(id) != nil { $0.closed.append(id) } }
    }

    private func perform(_ step: FakeServer.Step?, _ prompts: ConnectionPrompts?) async throws {
        switch step {
        case nil: break
        case .fail(let error): throw error
        case .wait(let gate):
            closing.also(gate)
            try await gate.wait()
        case .waitDeaf(let gate): await gate.waitDeaf()
        case .askForPassword: _ = try await prompts?.needCredential(.password, prompt: "Password:")
        case .askAboutHostKey:
            let request = HostKeyRequest(
                connection: UUID(), host: "example.org", port: 22, keyType: "ssh-ed25519", fingerprint: "SHA256:new",
                state: .unknown)
            // What the backend makes of it is not the error that the pool must report.
            do { _ = try await prompts?.confirmHostKey(request) } catch { throw VFSError.connectionLost }
        case .hostKeyNotSaved: prompts?.hostKeyNotSaved(host: "example.org", port: 22)
        }
    }
}

/// As S3: it has the `waitForLoss` of the protocol, which never says anything.
private struct SilentLink: BackendLink {
    let link: FakeLink

    func connect(prompts: ConnectionPrompts) async throws { try await link.connect(prompts: prompts) }
    func openSession() async throws -> BackendSession { try await link.openSession() }
    func close() async { await link.close() }
}

/// `stat` of "hang" waits until it is cancelled, "gone" loses the session and "slow" times out.
struct FakeFileSystem: FileSystem {
    let server: FakeServer
    let session: Int
    var id: FileSystemID { .local }

    private func check() throws {
        try server.state.withLock { state in
            if !state.open.contains(session) || state.broken.contains(session) { throw VFSError.connectionLost }
        }
    }

    func capabilities(at path: VFSPath) async throws -> Capabilities {
        try check()
        return server.state.withLock { $0.capabilities }
    }

    func stat(_ path: VFSPath, followSymlinks: Bool) async throws -> Entry {
        try check()
        switch path.components.last?.display {
        case "hang":
            do { try await Gate().wait() } catch {
                server.set { if $0.breaksOnCancel { $0.broken.insert(session) } }
                throw VFSError.cancelled
            }
        case "gone":
            server.set { $0.broken.insert(session) }
            throw VFSError.connectionLost
        case "slow": throw VFSError.timedOut
        default: break
        }
        return try await InMemoryFileSystem().stat(.root, followSymlinks: false)
    }

    func list(_ directory: VFSPath) -> AsyncThrowingStream<[Entry], any Error> { AsyncThrowingStream { $0.finish() } }
    func makeName(_ display: String) async throws -> FileName { FileName(raw: Data(display.utf8)) }
    func openRead(_ path: VFSPath, offset: UInt64) async throws -> any ByteSource {
        try check()
        return Source()
    }
    func openWrite(_ path: VFSPath, options: WriteOptions) async throws -> any ByteSink {
        throw VFSError.unsupported(operation: "openWrite")
    }
    func createDirectory(_ path: VFSPath) async throws { throw VFSError.unsupported(operation: "createDirectory") }
    func remove(_ path: VFSPath) async throws { throw VFSError.unsupported(operation: "remove") }
    func rename(_ from: VFSPath, to: VFSPath, overwrite: Bool) async throws {
        throw VFSError.unsupported(operation: "rename")
    }
    func setAttributes(_ path: VFSPath, _ changes: AttributeChanges) async throws {
        throw VFSError.unsupported(operation: "setAttributes")
    }

    private struct Source: ByteSource {
        func read(upTo count: Int) async throws -> Data? { nil }
        func close() async {}
    }
}

extension VFSPath {
    static func named(_ name: String) -> VFSPath {
        // Only for names that are known to be good.
        (try? VFSPath.root.appending(name)) ?? .root
    }
}

/// Holds any number of tasks until it is open.
final class Gate: Sendable {
    private struct State {
        var isOpen = false
        var lastID = 0
        var waiting: [Int: CheckedContinuation<Void, any Error>] = [:]
        var others: [Gate] = []
    }

    private let state = Mutex(State())

    var isOpen: Bool { state.withLock { $0.isOpen } }
    var waiterCount: Int { state.withLock { $0.waiting.count } }

    func open() {
        let (waiting, others) = state.withLock { state in
            state.isOpen = true
            defer { state.waiting = [:] }
            return (state.waiting.values, state.others)
        }
        for continuation in waiting { continuation.resume() }
        for other in others { other.open() }
    }

    func shut() { state.withLock { $0.isOpen = false } }

    /// `other` opens with this one.
    func also(_ other: Gate) {
        let isOpen = state.withLock { state in
            state.others.append(other)
            return state.isOpen
        }
        if isOpen { other.open() }
    }

    /// Throws when the task is cancelled.
    func wait() async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await hold(id, checksCancellation: true)
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }

    func waitDeaf() async {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try? await hold(id, checksCancellation: false)
    }

    private func hold(_ id: Int, checksCancellation: Bool) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let result: Result<Void, any Error>? = state.withLock { state in
                if checksCancellation, Task.isCancelled { return .failure(CancellationError()) }
                if state.isOpen { return .success(()) }
                state.waiting[id] = continuation
                return nil
            }
            if let result { continuation.resume(with: result) }
        }
    }
}

/// Time that moves only when the test says so, and that says how long each sleeper wants to sleep.
final class PoolClock: Sendable {
    private struct Sleeper {
        let duration: Duration
        let deadline: Duration
        let continuation: CheckedContinuation<Void, any Error>
    }

    private struct State {
        var now = Duration.zero
        var lastID = 0
        var sleepers: [Int: Sleeper] = [:]
    }

    private let state = Mutex(State())

    /// What those who sleep now asked for, shortest first.
    var sleeps: [Duration] { state.withLock { $0.sleepers.values.map(\.duration).sorted() } }

    var engineClock: EngineClock {
        EngineClock(
            now: { self.state.withLock { $0.now } }, sleep: { try await self.sleep($0) },
            date: { Date(timeIntervalSinceReferenceDate: 0) })
    }

    func advance(by duration: Duration) {
        let due = state.withLock { state in
            state.now += duration
            let due = state.sleepers.filter { $0.value.deadline <= state.now }
            for id in due.keys { state.sleepers[id] = nil }
            return due.values
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    func waitForSleep(_ duration: Duration) async throws {
        try await waitUntil { self.sleeps.contains(duration) }
    }

    private func sleep(_ duration: Duration) async throws {
        let id = state.withLock { state in
            state.lastID += 1
            return state.lastID
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock { state in
                    if Task.isCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if duration <= .zero {
                        continuation.resume()
                    } else {
                        state.sleepers[id] = Sleeper(
                            duration: duration, deadline: state.now + duration, continuation: continuation)
                    }
                }
            }
        } onCancel: {
            state.withLock { $0.sleepers.removeValue(forKey: id) }?.continuation.resume(throwing: CancellationError())
        }
    }
}

/// The pools with a fake server, one app and a clock.
final class PoolHarness: Sendable {
    final class SessionKey: Sendable {}

    let clock = PoolClock()
    let server = FakeServer()
    let app = AppDouble()
    let key = SessionKey()
    let prompts: PromptBroker
    let pools: ConnectionPools
    /// The statuses are read in it, as the queue does.
    let statusChanges = Recorder<Void>()
    private let jobs = Mutex<Set<FileSystemID>>([])

    init(_ change: (inout EngineSettings) -> Void = { _ in }, delayFactor: Double = 1) {
        prompts = PromptBroker(transport: app)
        pools = ConnectionPools(
            clock: clock.engineClock, delayFactor: { delayFactor }, localFileSystem: { InMemoryFileSystem() },
            makeLink: { [server] _, pin in try server.makeLink(pin: pin) })
        pools.observe(
            statusChanged: { [statusChanges] in statusChanges.append(()) },
            jobFileSystems: { [weak self] in self?.jobs.withLock { $0 } ?? [] })
        var settings = EngineSettings()
        change(&settings)
        pools.begin(session: ObjectIdentifier(key), transport: app, settings: settings)
    }

    static func spec(_ change: (inout ConnectionSpec) -> Void = { _ in }) -> ConnectionSpec {
        var spec = ConnectionSpec(protocol: .sftp, host: "example.org")
        change(&spec)
        return spec
    }

    func setJobs(_ fileSystems: Set<FileSystemID>) {
        jobs.withLock { $0 = fileSystems }
        pools.jobFileSystemsChanged()
    }

    /// The job is there, but the pools have not heard of it.
    func setJobsSilently(_ fileSystems: Set<FileSystemID>) { jobs.withLock { $0 = fileSystems } }

    /// In a task, with the command given before this returns.
    func connect(_ spec: ConnectionSpec, pin: Data? = nil) -> Task<Void, any Error> {
        let work = pools.connect(spec, certificatePin: pin, prompts: prompts)
        return Task { try await work() }
    }

    func connected(_ change: (inout ConnectionSpec) -> Void = { _ in }) async throws -> ConnectionID {
        let spec = Self.spec(change)
        try await connect(spec).value
        return spec.id
    }

    func givePassword(_ question: RequestID) throws {
        try app.answer(question, CredentialReply.secret(Secret(bytes: "pw".utf8)))
    }

    func openTransfers(_ count: Int, _ id: ConnectionID) async throws -> [TransferSession] {
        var sessions: [TransferSession] = []
        for _ in 0..<count { sessions.append(try await pools.openTransferSession(.connection(id))) }
        return sessions
    }

    func stat(_ id: ConnectionID, _ name: String = "a") async throws {
        _ = try await pools.fileSystem(id).stat(.named(name), followSymlinks: false)
    }

    func status(_ id: ConnectionID) -> SessionStatus { pools.status(of: .connection(id)) }

    func states(_ id: ConnectionID) -> [ConnectionState] {
        app.log.values.compactMap {
            if case .event(.connectionStateChanged(let change)) = $0, change.connection == id {
                change.state
            } else {
                nil
            }
        }
    }

    func waitForState(_ state: ConnectionState, _ id: ConnectionID) async throws {
        try await waitUntil { self.states(id).last == state }
    }

    /// Time for something that must not happen. Too short, it lets a test pass, but never fail.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(30))
    }
}
