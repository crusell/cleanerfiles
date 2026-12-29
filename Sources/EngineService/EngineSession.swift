import Darwin
import Diagnostics
import EngineProtocol
import Synchronization
import VFS

private let log = Log(.engineService)

/// Answers the requests of one session.
final class EngineSession: Sendable {
    private static let batchLimit = 1_000

    private struct State {
        var isOpen = false  // `hello` has arrived
        var hasEnded = false
        var running: [RequestID: Running] = [:]
    }

    private struct Running {
        let task: Task<Void, Never>
        let connecting: ConnectionID?  // set for `connect`
    }

    private let engine: Engine
    private let transport: any EngineTransport
    private let prompts: PromptBroker
    private let state = Mutex(State())

    init(engine: Engine, transport: any EngineTransport) {
        self.engine = engine
        self.transport = transport
        prompts = PromptBroker(transport: transport)
    }

    /// Called in arrival order on the transport's queue. Returns at once. `reply` is called exactly once, from any thread.
    func receive(_ message: RequestMessage, reply: @escaping @Sendable (Reply) -> Void) {
        let isOpen = state.withLock { state in
            if case .hello = message.request { state.isOpen = true }
            return state.isOpen
        }
        guard isOpen else {
            log.warning("A request arrived before hello")
            reply(.failure(.protocolViolation(detail: "The first request of a session must be hello.")))
            return
        }

        let id = message.id
        let backends = engine.backends
        func unsupported(_ operation: String) { reply(.failure(.unsupported(operation: operation))) }

        // No `default`, so that a new request must be handled here.
        switch message.request {
        case .hello(let hello):
            engine.store(hello)
            reply(.hello(HelloReply(processID: getpid())))
        case .updateSettings(let settings):
            engine.store(settings)
            reply(.done)
        case .cancelRequest(let id):
            state.withLock { $0.running[id] }?.task.cancel()
            reply(.done)
        case .disconnect(let id):
            // Each `connect` that is under way ends, and with it the questions that it has asked.
            let connects = state.withLock { $0.running.values.filter { $0.connecting == id } }
            for connect in connects { connect.task.cancel() }
            backends.unregister(.connection(id))
            reply(.done)
        case .connect(let spec, certificatePin: _):
            run(id, reply, connecting: spec.id) { [prompts] in
                try await backends.connect(spec, prompts: prompts)
                return .done
            }
        case .list(let location, cursor: _):
            run(id, reply) { [self] in try await list(location, for: id) }
        case .stat(let location, let followSymlinks):
            run(id, reply) {
                let fileSystem = try backends.fileSystem(location.fileSystem)
                return .entry(try await fileSystem.stat(location.path, followSymlinks: followSymlinks))
            }
        case .capabilities(let location):
            run(id, reply) {
                .capabilities(try await backends.fileSystem(location.fileSystem).capabilities(at: location.path))
            }
        case .submit: unsupported("submit")
        case .pause: unsupported("pause")
        case .resume: unsupported("resume")
        case .cancel: unsupported("cancel")
        case .resolveConflict: unsupported("resolveConflict")
        case .syncCompare: unsupported("syncCompare")
        case .fetchToCache: unsupported("fetchToCache")
        case .removeFromCache: unsupported("removeFromCache")
        case .openTerminalInfo: unsupported("openTerminalInfo")
        case .measureTree: unsupported("measureTree")
        case .listSSHConfigHosts: unsupported("listSSHConfigHosts")
        case .listJobs: unsupported("listJobs")
        case .jobItems: unsupported("jobItems")
        case .retryFailed: unsupported("retryFailed")
        case .removeJobs: unsupported("removeJobs")
        case .reorder: unsupported("reorder")
        case .syncPlanPage: unsupported("syncPlanPage")
        case .discardSyncPlan: unsupported("discardSyncPlan")
        case .probeFullDiskAccess: unsupported("probeFullDiskAccess")
        case .makeName(let fileSystem, let text):
            run(id, reply) { .name(try await backends.fileSystem(fileSystem).makeName(text)) }
        // An open session has had a `hello`, so there is a store.
        case .listKnownHosts:
            run(id, reply) { [engine] in .knownHosts(try await engine.knownHosts!.list()) }
        case .forgetKnownHost(let host):
            run(id, reply) { [engine] in
                try await engine.knownHosts!.forget(host)
                return .done
            }
        case .recentLog: unsupported("recentLog")
        case .terminalOpened: unsupported("terminalOpened")
        case .terminalClosed: unsupported("terminalClosed")
        case .prepareShutdown: unsupported("prepareShutdown")
        }
    }

    /// Cancels everything that runs for this session.
    func end() {
        let running = state.withLock { state in
            state.hasEnded = true
            return state.running.values
        }
        for request in running { request.task.cancel() }
    }

    /// Runs `work` in a task that `cancelRequest` and `end` can cancel from the moment this returns.
    private func run(
        _ id: RequestID, _ reply: @escaping @Sendable (Reply) -> Void, connecting: ConnectionID? = nil,
        _ work: @escaping @Sendable () async throws -> Reply
    ) {
        let refusal: VFSError? = state.withLock { state in
            if state.hasEnded { return .cancelled }
            if state.running[id] != nil { return .protocolViolation(detail: "The request id is already in use.") }
            // A task that finishes at once waits for this lock before it removes itself.
            let task = Task { [self] in
                let answer: Reply
                do {
                    answer = try await work()
                } catch {
                    answer = .failure(Task.isCancelled ? .cancelled : Self.vfsError(error))
                }
                self.state.withLock { $0.running[id] = nil }
                reply(answer)
            }
            state.running[id] = Running(task: task, connecting: connecting)
            return nil
        }
        if let refusal { reply(.failure(refusal)) }
    }

    /// Sends each batch as soon as it arrives, so that a folder fills progressively.
    private func list(_ location: Location, for id: RequestID) async throws -> Reply {
        var batchCount = 0
        for try await batch in try engine.backends.fileSystem(location.fileSystem).list(location.path) {
            for start in stride(from: 0, to: batch.count, by: Self.batchLimit) {
                try Task.checkCancellation()
                let entries = Array(batch[start..<min(start + Self.batchLimit, batch.count)])
                transport.send(.event(.listingBatch(ListingBatch(requestID: id, entries: entries))))
                batchCount += 1
            }
        }
        // The stream of a cancelled task ends without an error.
        try Task.checkCancellation()
        return .list(batchCount: batchCount)
    }

    private static func vfsError(_ error: any Error) -> VFSError {
        switch error {
        case let error as VFSError: return error
        case is CancellationError: return .cancelled
        default:
            log.error("A request failed with an error of type \(.public(String(reflecting: type(of: error))))")
            return .other(domain: "EngineService", code: 0, message: "The request failed with an unexpected error.")
        }
    }
}
