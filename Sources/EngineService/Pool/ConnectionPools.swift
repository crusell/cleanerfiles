import Dispatch
import EngineProtocol
import Foundation
import Synchronization
import TransferEngine
import VFS

/// The pools of all connections, and the sessions of the transfer queue.
///
/// The commands are put on one serial queue, on which the pools run too, so they take effect in the order of the calls
/// and nothing here waits. Lock order: whoever calls this may hold a lock; nothing is called back under the one here.
final class ConnectionPools: SessionProvider {
    typealias Work = @Sendable () async throws -> Void

    /// What the closures of the pools read, from any thread.
    private final class Shared: Sendable {
        struct State {
            var settings = EngineSettings()
            var transports: [ObjectIdentifier: any EngineTransport] = [:]
            var terminals: [ConnectionID: [ObjectIdentifier: Int]] = [:]
            var statuses: [ConnectionID: SessionStatus] = [:]
            var isShutDown = false
            var statusChanged: @Sendable () -> Void = {}
            var jobFileSystems: @Sendable () -> Set<FileSystemID> = { [] }
        }

        let state = Mutex(State())

        func send(_ event: EngineEvent) {
            for transport in state.withLock({ Array($0.transports.values) }) { transport.send(.event(event)) }
        }

        func hasJob(_ id: ConnectionID) -> Bool {
            let fileSystems = state.withLock { $0.jobFileSystems }
            return fileSystems().contains { $0.connectionID == id }
        }

        func set(_ status: SessionStatus, _ id: ConnectionID) {
            let changed = state.withLock { state in
                state.statuses[id] = status
                return state.statusChanged
            }
            changed()
        }
    }

    /// The set itself, on the queue of the pools.
    private actor Registry {
        private let queue: DispatchSerialQueue
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

        private(set) var pools: [ConnectionID: ConnectionPool] = [:]

        init(queue: DispatchSerialQueue) { self.queue = queue }

        /// Keeps a new pool only if it could begin to connect.
        func connect(
            _ spec: ConnectionSpec, _ pin: Data?, _ broker: PromptBroker, _ caller: Promise<Void>,
            makePool: () -> ConnectionPool
        ) {
            let pool = pools[spec.id] ?? makePool()
            do {
                try pool.assumeIsolated {
                    try $0.connect(spec, certificatePin: pin, broker: broker, caller: caller)
                }
                pools[spec.id] = pool
            } catch {
                caller.resolve(.failure(error as? VFSError ?? .unsupported(operation: "connect")))
            }
        }
    }

    private let clock: EngineClock
    private let delayFactor: @Sendable () -> Double
    private let localFileSystem: @Sendable () throws -> any FileSystem
    private let makeLink: ConnectionPool.MakeLink
    private let queue = DispatchSerialQueue(label: "org.crusell.cleanerfiles.ConnectionPools")
    private let registry: Registry
    private let shared = Shared()

    init(
        clock: EngineClock = .system,
        delayFactor: @escaping @Sendable () -> Double = { .random(in: 0.8...1.2) },
        localFileSystem: @escaping @Sendable () throws -> any FileSystem,
        makeLink: @escaping @Sendable (ConnectionSpec, _ certificatePin: Data?) throws -> any BackendLink
    ) {
        self.clock = clock
        self.delayFactor = delayFactor
        self.localFileSystem = localFileSystem
        self.makeLink = makeLink
        registry = Registry(queue: queue)
    }

    /// Set once, by `Engine`. `statusChanged` is called after every change of a status. `jobFileSystems` answers at
    /// once with the file systems that active jobs name (neither terminal nor paused).
    func observe(
        statusChanged: @escaping @Sendable () -> Void, jobFileSystems: @escaping @Sendable () -> Set<FileSystemID>
    ) {
        shared.state.withLock {
            $0.statusChanged = statusChanged
            $0.jobFileSystems = jobFileSystems
        }
    }

    /// What `jobFileSystems` answers has changed. Reads it anew, so the order of calls does not matter. Connects those
    /// in it that were disconnected as idle.
    func jobFileSystemsChanged() { needsChanged() }

    // MARK: Sessions of the app

    /// A `hello`. Also allows connections again after `beginShutdown`.
    func begin(session: ObjectIdentifier, transport: any EngineTransport, settings: EngineSettings) {
        shared.state.withLock {
            $0.transports[session] = transport
            $0.settings = settings
            $0.isShutDown = false
        }
        needsChanged()
    }

    func update(_ settings: EngineSettings) {
        shared.state.withLock { $0.settings = settings }
        needsChanged()
    }

    /// Also ends the terminal exemptions of the session.
    func detach(session: ObjectIdentifier) {
        shared.state.withLock { state in
            state.transports[session] = nil
            for id in state.terminals.keys { state.terminals[id]?[session] = nil }
        }
        needsChanged()
    }

    func terminalOpened(_ id: ConnectionID, session: ObjectIdentifier) {
        shared.state.withLock { $0.terminals[id, default: [:]][session, default: 0] += 1 }
        needsChanged()
    }

    func terminalClosed(_ id: ConnectionID, session: ObjectIdentifier) {
        shared.state.withLock { state in
            guard let count = state.terminals[id]?[session] else { return }
            state.terminals[id]?[session] = count > 1 ? count - 1 : nil
        }
        needsChanged()
    }

    /// Throws `connectionLost` while the connection does not stand.
    func terminalInfo(_ id: ConnectionID) async throws -> TerminalInfo {
        guard let pool = await registry.pools[id] else { throw VFSError.connectionLost }
        return TerminalInfo(arguments: try await pool.connectedLink().terminalInvocation())
    }

    private func needsChanged() {
        onQueue { [shared] registry in
            let mayConnect = shared.state.withLock { !$0.isShutDown }
            for pool in registry.pools.values {
                pool.assumeIsolated { $0.needsChanged(mayConnect: mayConnect) }
            }
        }
    }

    // MARK: Connect and disconnect

    // The next three take effect in the order of the calls, before they return. What they return waits for the result.

    func connect(_ spec: ConnectionSpec, certificatePin: Data?, prompts: PromptBroker) -> Work {
        guard shared.state.withLock({ !$0.isShutDown }) else { return { throw VFSError.cancelled } }
        let caller = Promise<Void>()
        onQueue { [self] registry in
            registry.connect(spec, certificatePin, prompts, caller) { makePool(spec, prompts) }
        }
        return { [self] in
            try await withTaskCancellationHandler {
                try await caller.value()
            } onCancel: {
                onQueue { $0.pools[spec.id]?.assumeIsolated { $0.cancel(caller) } }
            }
        }
    }

    func disconnect(_ id: ConnectionID) -> @Sendable () async -> Void {
        let ending = Promise<Task<Void, Never>?>()
        onQueue { registry in
            ending.resolve(.success(registry.pools[id]?.assumeIsolated { $0.disconnect() }))
        }
        return { await (try? ending.value())??.value }
    }

    /// Refuses new connections and ends every attempt and reconnection at once. The result closes the pools that
    /// existed at this call; sessions in use work until then.
    func beginShutdown() -> @Sendable () async -> Void {
        shared.state.withLock { $0.isShutDown = true }
        let links = Promise<[(pool: ConnectionPool, link: Int)]>()
        onQueue { registry in
            links.resolve(
                .success(registry.pools.values.map { pool in (pool, pool.assumeIsolated { $0.beginEnding() }) }))
        }
        return {
            // First all, then the waiting, so that they close at the same time.
            var endings: [Task<Void, Never>] = []
            for (pool, link) in (try? await links.value()) ?? [] {
                if let ending = await pool.end(link: link) { endings.append(ending) }
            }
            for ending in endings { await ending.value }
        }
    }

    private func makePool(_ spec: ConnectionSpec, _ prompts: PromptBroker) -> ConnectionPool {
        let id = spec.id
        return ConnectionPool(
            spec: spec, broker: prompts, queue: queue,
            environment: PoolEnvironment(
                clock: clock, delayFactor: delayFactor,
                settings: { [shared] in shared.state.withLock { $0.settings } },
                hasTerminal: { [shared] in shared.state.withLock { $0.terminals[id]?.isEmpty == false } },
                hasJob: { [shared] in shared.hasJob(id) },
                send: { [shared] in shared.send($0) },
                statusChanged: { [shared] in shared.set($0, id) }),
            makeLink: makeLink)
    }

    private func onQueue(_ body: @escaping @Sendable (isolated Registry) -> Void) {
        queue.async { [registry] in registry.assumeIsolated { body($0) } }
    }

    // MARK: File systems

    /// The browse session for a request. Connects again after an idle disconnect.
    func fileSystem(_ id: ConnectionID) async throws -> any FileSystem {
        try await browseSession(id, mayConnect: shared.state.withLock { !$0.isShutDown })
    }

    /// The same for a comparison whose session was lost: it also waits while the pool reconnects, until that succeeds or
    /// is given up.
    func fileSystemAfterLoss(_ id: ConnectionID) async throws -> any FileSystem {
        let mayConnect = shared.state.withLock { !$0.isShutDown }
        return try await afterDisconnect {
            try await browseSession(id, mayConnect: mayConnect, waitsForReconnection: true)
        }
    }

    private func browseSession(
        _ id: ConnectionID, mayConnect: Bool, waitsForReconnection: Bool = false
    ) async throws -> any FileSystem {
        guard let pool = await registry.pools[id] else { throw VFSError.connectionLost }
        let session = await pool.browseSession(mayConnect: mayConnect, waitsForReconnection: waitsForReconnection)
        return try await withTaskCancellationHandler {
            try await session.value()
        } onCancel: {
            // The opening goes on, for the next request.
            session.resolve(.failure(.cancelled))
        }
    }

    // MARK: SessionProvider

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        if case .connection(let id) = fileSystem, let status = shared.state.withLock({ $0.statuses[id] }) {
            return status
        }
        let isLocal = fileSystem == .local
        return SessionStatus(
            isConnected: isLocal, transferSlots: nil, canResumeRead: isLocal, canResumeWrite: isLocal,
            canRemoveMany: false)
    }

    /// Does not connect: a job does that for its connections through `jobFileSystems`.
    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        if fileSystem == .local { return try localFileSystem() }
        guard case .connection(let id) = fileSystem else { throw VFSError.connectionLost }
        return try await afterDisconnect { try await browseSession(id, mayConnect: false) }
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        try await openTransferSession(fileSystem, isSecond: false)
    }

    func openSecondTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        try await openTransferSession(fileSystem, isSecond: true)
    }

    private func openTransferSession(_ fileSystem: FileSystemID, isSecond: Bool) async throws -> TransferSession {
        if fileSystem == .local { return TransferSession(fileSystem: try localFileSystem(), close: {}) }
        guard case .connection(let id) = fileSystem, let pool = await registry.pools[id] else {
            throw VFSError.connectionLost
        }
        return try await afterDisconnect { try await pool.openTransferSession(isSecond: isSecond) }
    }

    /// A disconnect of the user is no `cancelled` for those who did not ask for it. To the queue that would be a failure
    /// of the item, which must wait for the connection, and a comparison would seem to have been cancelled itself.
    private func afterDisconnect<Result: Sendable>(_ open: () async throws -> Result) async throws -> Result {
        do {
            return try await open()
        } catch VFSError.cancelled where !Task.isCancelled {
            throw VFSError.connectionLost
        }
    }
}
