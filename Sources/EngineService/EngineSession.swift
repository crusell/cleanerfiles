import Darwin
import Diagnostics
import EngineProtocol
import Synchronization
import TransferEngine
import VFS

private let log = Log(.engineService)

/// Answers the requests of one session.
final class EngineSession: Sendable {
    private static let batchLimit = 1_000

    private struct State {
        var isOpen = false  // `hello` has arrived
        var hasEnded = false
        var running: [RequestID: Task<Void, Never>] = [:]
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
        let engine = engine
        let jobs = engine.jobs
        let pools = engine.pools
        let session = ObjectIdentifier(self)
        func unsupported(_ operation: String) { reply(.failure(.unsupported(operation: operation))) }

        // No `default`, so that a new request must be handled here.
        switch message.request {
        case .hello(let hello):
            let isAccepted = state.withLock { state in
                // Nobody would detach the transport of a session that has ended.
                if state.hasEnded { return false }
                engine.store(hello)
                pools.begin(session: session, transport: transport, settings: hello.settings)
                engine.archives.begin(session: session, prompts: prompts)
                jobs.begin(hello, session: session, transport: transport)
                return true
            }
            reply(isAccepted ? .hello(HelloReply(processID: getpid())) : .failure(.cancelled))
        case .updateSettings(let settings):
            engine.store(settings)
            reply(.done)
        case .cancelRequest(let id):
            state.withLock { $0.running[id] }?.cancel()
            // The app has not got the reply, so it does not know the plan. Under the lock, like the adding in `compare`: a
            // plan is there now, or is not added any more.
            state.withLock { _ in engine.plans.remove(of: id, session: session) }
            reply(.done)
        case .disconnect(let connection):
            accept(id, reply) {
                let closing = pools.disconnect(connection)
                return {
                    await closing()
                    return .done
                }
            }
        case .connect(let spec, let certificatePin):
            accept(id, reply) {
                let connecting = pools.connect(spec, certificatePin: certificatePin, prompts: prompts)
                return {
                    try await connecting()
                    return .done
                }
            }
        case .list(let location, cursor: _):
            run(id, reply) { [self] in try await list(location, for: id) }
        case .stat(let location, let followSymlinks):
            run(id, reply) {
                let fileSystem = try await engine.browseFileSystem(location.fileSystem, looksAtServer: false)
                return .entry(try await fileSystem.stat(location.path, followSymlinks: followSymlinks))
            }
        case .capabilities(let location):
            run(id, reply) {
                .capabilities(try await engine.fileSystem(location.fileSystem).capabilities(at: location.path))
            }
        case .submit(let spec):
            accept(id, reply) { jobs.enqueueSubmission(of: spec, plans: engine.plans) }
        case .pause(let job):
            perform(id, reply) { try await $0.pause(job) }
        case .resume(let job):
            perform(id, reply) { try await $0.resume(job) }
        case .cancel(let job):
            perform(id, reply) { try await $0.cancel(job) }
        case .resolveConflict(let resolution):
            perform(id, reply) { try await $0.resolveConflict(resolution) }
        case .syncCompare(let spec):
            run(id, reply) { [self] in .syncPlan(try await compare(spec, for: id)) }
        case .fetchToCache(let location, let purpose, let discardingChanges):
            run(id, reply) {
                .cachedFile(
                    try await engine.fetchToCache(
                        location, for: purpose, discardingChanges: discardingChanges, as: id))
            }
        case .removeFromCache(let location, let purpose, let discardingChanges):
            run(id, reply) {
                try await engine.removeFromCache(location, for: purpose, discardingChanges: discardingChanges)
                return .done
            }
        case .openTerminalInfo(let connection):
            run(id, reply) { [pools] in .terminalInfo(try await pools.terminalInfo(connection)) }
        case .measureTree(let location):
            run(id, reply) { [transport] in
                let fileSystem = try await engine.fileSystem(location.fileSystem)
                let size = try await TreeMeasurement().size(of: location.path, on: fileSystem) { size in
                    transport.send(.event(.measureTreeProgress(MeasureTreeProgress(requestID: id, size: size))))
                }
                return .treeSize(size)
            }
        case .listSSHConfigHosts:
            run(id, reply) { .sshConfigHosts(try await engine.sshConfigHosts()) }
        case .listJobs:
            run(id, reply) { try await jobs.read { .jobs(try await $0.jobs()) } }
        case .jobItems(let job, let page):
            run(id, reply) { try await jobs.read { .jobItems(try await $0.items(of: job, page: page)) } }
        case .retryFailed(let job):
            perform(id, reply) { try await $0.retryFailed(job) }
        case .removeJobs(let ids):
            accept(id, reply) { jobs.enqueueRemoval(of: ids) }
        case .reorder(let job, let other):
            perform(id, reply) { try await $0.reorder(job, before: other) }
        case .syncPlanPage(let plan, let page):
            run(id, reply) { .syncPlanPage(try engine.plans.page(plan, page)) }
        case .discardSyncPlan(let plan):
            accept(id, reply) {
                engine.plans.remove(plan)
                return { .done }
            }
        case .probeFullDiskAccess: unsupported("probeFullDiskAccess")
        case .makeName(let fileSystem, let text):
            run(id, reply) { .name(try await engine.fileSystem(fileSystem).makeName(text)) }
        // An open session has had a `hello`, so there is a store.
        case .listKnownHosts:
            run(id, reply) { .knownHosts(try await engine.knownHosts!.list()) }
        case .forgetKnownHost(let host):
            run(id, reply) {
                try await engine.knownHosts!.forget(host)
                return .done
            }
        case .recentLog: unsupported("recentLog")
        // Not after `end`, which has ended the exemptions of this session.
        case .terminalOpened(let connection):
            accept(id, reply) {
                pools.terminalOpened(connection, session: session)
                return { .done }
            }
        case .terminalClosed(let connection):
            accept(id, reply) {
                pools.terminalClosed(connection, session: session)
                return { .done }
            }
        case .prepareShutdown:
            accept(id, reply) {
                // The connections that stand are closed after the queue, which may still need them for its end.
                let closing = engine.beginClosingSessions()
                return jobs.shutDown(andThen: closing)
            }
        }
    }

    /// Cancels everything that runs for this session and frees its plans. The commands for the queue that it has accepted
    /// still run.
    func end() {
        let running = state.withLock { state in
            state.hasEnded = true
            return state.running.values
        }
        for request in running { request.cancel() }
        // Nothing is added after `hasEnded`.
        engine.plans.removeAll(of: ObjectIdentifier(self))
        engine.pools.detach(session: ObjectIdentifier(self))
        engine.archives.detach(session: ObjectIdentifier(self))
        engine.jobs.detach(session: ObjectIdentifier(self))
    }

    private func run(
        _ id: RequestID, _ reply: @escaping @Sendable (Reply) -> Void,
        _ work: @escaping JobHost.Work
    ) {
        accept(id, reply) { work }
    }

    /// The queue performs the commands of all sessions in the order in which they arrive.
    private func command(
        _ id: RequestID, _ reply: @escaping @Sendable (Reply) -> Void,
        _ command: @escaping @Sendable (TransferQueue) async throws -> Reply
    ) {
        accept(id, reply) { engine.jobs.enqueue(command) }
    }

    /// A command that is answered with `done`.
    private func perform(
        _ id: RequestID, _ reply: @escaping @Sendable (Reply) -> Void,
        _ body: @escaping @Sendable (TransferQueue) async throws -> Void
    ) {
        command(id, reply) {
            try await body($0)
            return .done
        }
    }

    /// Runs the work in a task that `cancelRequest` and `end` can cancel from the moment this returns. `prepare` is
    /// called before that, and only if the request is accepted.
    private func accept(
        _ id: RequestID, _ reply: @escaping @Sendable (Reply) -> Void,
        _ prepare: () -> JobHost.Work
    ) {
        let refusal: VFSError? = state.withLock { state in
            if state.hasEnded { return .cancelled }
            if state.running[id] != nil { return .protocolViolation(detail: "The request id is already in use.") }
            let work = prepare()
            // A task that finishes at once waits for this lock before it removes itself.
            let task = Task { [self] in
                let answer: Reply
                do {
                    answer = try await work()
                } catch {
                    answer = .failure(Task.isCancelled ? .cancelled : VFSError(error, of: "request"))
                }
                self.state.withLock { $0.running[id] = nil }
                reply(answer)
            }
            state.running[id] = task
            return nil
        }
        if let refusal { reply(.failure(refusal)) }
    }

    /// Sends each batch as soon as it arrives, so that a folder fills progressively.
    private func list(_ location: Location, for id: RequestID) async throws -> Reply {
        var batchCount = 0
        let fileSystem = try await engine.browseFileSystem(location.fileSystem, looksAtServer: true)
        for try await batch in fileSystem.list(location.path) {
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

    /// Keeps the plan, unless the comparison was cancelled or the session has ended.
    private func compare(_ spec: SyncSpec, for id: RequestID) async throws -> SyncPlan {
        let result = try await SyncComparison(engine: engine).run(spec) { [transport] items, path in
            transport.send(
                .event(
                    .syncCompareProgress(
                        SyncCompareProgress(requestID: id, itemsCompared: items, currentPath: path))))
        }
        try state.withLock { state in
            try Task.checkCancellation()
            if state.hasEnded { throw CancellationError() }
            engine.plans.add(result, request: id, session: ObjectIdentifier(self))
        }
        return result.plan
    }
}

extension VFSError {
    /// What crosses to the app. `what` failed, for the log and for the text of an error that is not a `VFSError`.
    init(_ error: any Error, of what: StaticString) {
        switch error {
        case let error as VFSError: self = error
        case is CancellationError: self = .cancelled
        default:
            let type = String(reflecting: type(of: error))
            log.error("A \(.public("\(what)")) failed with an error of type \(.public(type))")
            self = .other(domain: "EngineService", code: 0, message: "The \(what) failed with an unexpected error.")
        }
    }
}
