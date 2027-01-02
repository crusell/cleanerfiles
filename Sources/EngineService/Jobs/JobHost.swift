import Diagnostics
import EngineProtocol
import Foundation
import SyncEngine
import Synchronization
import TransferEngine
import VFS

private let log = Log(.engineService)

/// Hosts the transfer queue for all sessions: opens it, passes the commands on in their order, sends its events, and
/// ends it (transfers.md sections 12, 14 and 16).
///
/// What a request does to the state here happens before `EngineSession.receive` returns, so the next request finds it.
/// Everything that can take time is in tasks. Lock order: `EngineSession` or `IdleExit`, then this. Nothing is called
/// back under the lock. For the idle disconnect it also keeps which file systems the active jobs name
/// (architecture.md section 6).
final class JobHost: Sendable {
    typealias Work = @Sendable () async throws -> Reply
    private typealias Answer = AsyncThrowingStream<Reply, any Error>.Continuation

    /// One queue, from its opening on. The next `hello` replaces one that is over.
    private struct Hosted: Sendable {
        let id: Int
        let opening: Task<TransferQueue, any Error>
        /// It could not be opened, or has halted.
        var hasFailed = false
        /// Its orderly end, from the moment it was asked for.
        var ending: Task<Void, Never>?
        /// The file systems that each active job names (`JobState.isActive`), as far as they are known.
        var activeJobs: [JobID: Set<FileSystemID>] = [:]
        /// `activeJobs` will be read from the queue: first when it is open, and then for each new job.
        var isLookingUpJobs = true
        /// Removes completed transfers every minute. Set only while the setting asks for it.
        var timer: Task<Void, Never>?

        var isOver: Bool { hasFailed || ending != nil }
    }

    private struct State {
        var settings = EngineSettings()
        var transports: [ObjectIdentifier: any EngineTransport] = [:]
        /// Nil before the first `hello`.
        var hosted: Hosted?
        /// The last command. Each waits for the one before it.
        var last: Task<Void, Never>?
        /// The removals that have not been answered. All are of one queue: the next one opens only when the tasks that
        /// they wait for have ended.
        var removals: [UUID: Answer] = [:]
        /// The downloads to the cache that run now. Each is told once when its job no longer goes on by itself.
        var downloads: [JobID: AsyncStream<Never>.Continuation] = [:]

        var activeFileSystems: Set<FileSystemID> {
            guard let hosted, !hosted.isOver else { return [] }
            return hosted.activeJobs.values.reduce(into: []) { $0.formUnion($1) }
        }
    }

    private static let notOpen = VFSError.other(
        domain: "EngineService", code: 1, message: "The transfer queue is not open.")
    private static let unknownJob = VFSError.other(
        domain: "EngineService", code: 2, message: "The job is no longer in the queue.")

    let submittedPlans = SubmittedPlans()
    private let sessions: any SessionProvider
    private let clock: EngineClock
    private let cache: @Sendable () -> FileCache?
    private let activeFileSystemsChanged: @Sendable () -> Void
    private let state = Mutex(State())

    /// `activeFileSystemsChanged` is called when `fileSystemsOfActiveJobs()` has another answer, from any thread. The
    /// lock of `EngineSession` or `IdleExit` can be held then, so it must return at once.
    init(
        sessions: any SessionProvider, clock: EngineClock, cache: @escaping @Sendable () -> FileCache?,
        activeFileSystemsChanged: @escaping @Sendable () -> Void
    ) {
        self.sessions = sessions
        self.clock = clock
        self.cache = cache
        self.activeFileSystemsChanged = activeFileSystemsChanged
    }

    deinit { state.withLock { $0.hosted?.timer }?.cancel() }

    // MARK: Sessions and settings

    /// A session has said hello. Opens the queue, unless one is open; that one keeps its folder.
    func begin(_ hello: Hello, session: ObjectIdentifier, transport: any EngineTransport) {
        state.withLock { state in
            // First, so that this session gets a problem of the opening.
            state.transports[session] = transport
            state.settings = hello.settings
            if state.hosted?.isOver != false {
                let old = state.hosted
                let id = (old?.id ?? 0) + 1
                let directory = URL(filePath: hello.supportDirectory).appending(path: "Transfers")
                state.hosted = Hosted(
                    id: id,
                    opening: Task {
                        if let old { await Self.stopped(old) }
                        return try await self.open(id, in: directory)
                    })
            }
            // The new session has not seen the questions, and neither has any after an opening.
            applySettings(&state, raisesConflicts: true)
        }
    }

    /// The session has ended.
    func detach(session: ObjectIdentifier) {
        state.withLock { $0.transports[session] = nil }
    }

    func update(_ settings: EngineSettings) {
        state.withLock { state in
            state.settings = settings
            applySettings(&state, raisesConflicts: false)
        }
    }

    private func open(_ id: Int, in directory: URL) async throws -> TransferQueue {
        do {
            let queue = try await TransferQueue.open(
                directory: directory,
                engineBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                systemBootedAt: SystemBoot.date(), sessions: sessions,
                settings: state.withLock { $0.settings }, clock: clock, performer: CachePerformer(cache: cache),
                // The queue must not keep the host.
                onConflict: { [weak self] in self?.send(.conflictRaised($0)) },
                onEvent: { [weak self] event in
                    switch event {
                    case .queueProblem(.journalUnavailable(let error)):
                        self?.noteFailure(of: id)
                        self?.endWaits(with: error)
                    case .jobStateChanged(let change):
                        self?.noteState(change.state, of: change.jobID)
                        // Nobody is asked about a file of the cache. One that the queue shows can be paused there.
                        let goesOn = change.state.isActive || change.showInQueue && change.state == .paused
                        if !goesOn || change.counters.pendingDecisions > 0 {
                            self?.state.withLock { $0.downloads[change.jobID] }?.finish()
                        }
                    default: break
                    }
                    self?.send(event)
                })
            await endFetches(in: queue)
            await noteActiveJobs(of: queue, id)
            return queue
        } catch {
            log.error("The transfer queue could not be opened: \(.public(String(reflecting: type(of: error))))")
            throw error
        }
    }

    /// The queue calls this on its actor, in order, and has coalesced already.
    private func send(_ event: EngineEvent) {
        for transport in state.withLock({ Array($0.transports.values) }) { transport.send(.event(event)) }
    }

    /// To every app, in no order with the events of the queue.
    func report(_ problem: QueueProblem) { send(.queueProblem(problem)) }

    private func noteFailure(of id: Int) {
        let timer = changeState { state in
            guard state.hosted?.id == id else { return nil as Task<Void, Never>? }
            state.hosted?.hasFailed = true
            return state.hosted?.timer
        }
        timer?.cancel()
    }

    // MARK: The connections

    /// The status of a connection has changed.
    func sessionsChanged() {
        guard let hosted = state.withLock({ $0.hosted }), !hosted.isOver else { return }
        // Not in line: a command before it can wait long, and jobs would not start meanwhile.
        Task {
            guard let queue = try? await hosted.opening.value, isCurrent(hosted) else { return }
            await queue.sessionsChanged()
        }
    }

    /// The file systems that the active jobs name. None when the queue is over.
    func fileSystemsOfActiveJobs() -> Set<FileSystemID> { state.withLock { $0.activeFileSystems } }

    private func isCurrent(_ hosted: Hosted) -> Bool {
        state.withLock { $0.hosted?.id == hosted.id && $0.hosted?.isOver == false }
    }

    private func noteState(_ jobState: JobState, of job: JobID) {
        if jobState.isActive {
            lookUp(job)
        } else {
            changeState { $0.hosted?.activeJobs[job] = nil }
        }
    }

    /// Does nothing for a job that is known. An event does not say what the job names, and a submitted job that waits
    /// has no event.
    private func lookUp(_ job: JobID) {
        let hosted: Hosted? = state.withLock { state in
            guard let hosted = state.hosted, !hosted.isOver, hosted.activeJobs[job] == nil, !hosted.isLookingUpJobs
            else { return nil }
            state.hosted?.isLookingUpJobs = true
            return hosted
        }
        guard let hosted else { return }
        Task {
            guard let queue = try? await hosted.opening.value else { return }
            await noteActiveJobs(of: queue, hosted.id)
        }
    }

    /// On the queue, as its events are, so no change of a job comes between the reading and the noting.
    private func noteActiveJobs(of queue: isolated TransferQueue, _ id: Int) {
        let jobs = queue.unendedJobs
        let syncs = queue.unendedSyncs
        changeState { state in
            guard state.hosted?.id == id else { return }
            state.hosted?.isLookingUpJobs = false
            state.hosted?.activeJobs = Dictionary(
                uniqueKeysWithValues: jobs.filter(\.state.isActive).map { job in
                    let sides = syncs[job.id].map { [$0.left.fileSystem, $0.right.fileSystem] } ?? []
                    return (job.id, job.spec.operation.fileSystems.union(sides))
                })
        }
    }

    /// For the changes after which the active jobs can name other file systems.
    private func changeState<Result: Sendable>(_ body: (inout State) -> Result) -> Result {
        let (result, hasChanged) = state.withLock { state in
            let before = state.activeFileSystems
            let result = body(&state)
            return (result, state.activeFileSystems != before)
        }
        if hasChanged { activeFileSystemsChanged() }
        return result
    }

    /// In its turn, with the settings that are the latest then.
    private func applySettings(_ state: inout State, raisesConflicts: Bool) {
        guard let hosted = state.hosted, !hosted.isOver else { return }
        append(to: &state) { [self] in
            guard let queue = try? await hosted.opening.value else { return }
            let settings = self.state.withLock { $0.settings }
            await queue.update(settings)
            // It throws only after a halt, of which the app is told.
            if raisesConflicts { try? await queue.raiseConflictsAgain() }
            await removeCompleted(settings.completedTransfers == .removeAfterOneHour, from: queue, hosted.id)
        }
    }

    /// Now and every minute, or not any more. The timer keeps neither the host nor the engine.
    private func removeCompleted(_ isWanted: Bool, from queue: TransferQueue, _ id: Int) async {
        var timer: Task<Void, Never>?
        if isWanted {
            let remove = { @Sendable [clock] in
                try await queue.removeCompleted(endedBefore: clock.date().addingTimeInterval(-3600))
            }
            do { try await remove() } catch { return }
            timer = Task { [clock] in
                // Ends with the queue, which then throws, or when it is cancelled.
                while (try? await clock.sleep(.seconds(60))) != nil, !Task.isCancelled, (try? await remove()) != nil {}
            }
        }
        let old = state.withLock { state in
            guard state.hosted?.id == id, state.hosted?.isOver == false else { return timer }
            let old = state.hosted?.timer
            state.hosted?.timer = timer
            return old
        }
        old?.cancel()
    }

    // MARK: Requests

    /// Puts a command in line for the queue as it is now. Call it when the session has accepted the request. What it
    /// returns waits for the answer: cancelling that leaves the command alone.
    func enqueue(_ command: @escaping @Sendable (TransferQueue) async throws -> Reply) -> Work {
        enqueue { [self] queue, answer in
            let reply = try await command(queue)
            if case .jobID(let job) = reply { lookUp(job) }
            answer.yield(reply)
            answer.finish()
        }
    }

    /// Like the other commands, but those after it do not wait for the clean-ups, which can take long.
    func enqueueRemoval(of jobs: [JobID]) -> Work {
        enqueue { [self] queue, answer in await startRemoval(of: jobs, from: queue, answer) }
    }

    private func enqueue(_ command: @escaping @Sendable (TransferQueue, Answer) async throws -> Void) -> Work {
        let (answers, answer) = AsyncThrowingStream.makeStream(of: Reply.self)
        state.withLock { state in
            guard let hosted = state.hosted, hosted.ending == nil else {
                return answer.finish(throwing: Self.notOpen)
            }
            append(to: &state) {
                do {
                    try await command(try await hosted.opening.value, answer)
                } catch {
                    answer.finish(throwing: Self.vfsError(error))
                }
            }
        }
        return { try await Self.first(of: answers) }
    }

    /// Has begun on the queue when it returns, so that a later command cannot overtake it.
    private func startRemoval(of jobs: [JobID], from queue: isolated TransferQueue, _ answer: Answer) {
        let id = UUID()
        state.withLock { $0.removals[id] = answer }
        Task.immediate {
            defer { state.withLock { $0.removals[id] = nil } }
            do {
                try await queue.removeJobsAfterCleanUp(jobs)
                answer.yield(.done)
                answer.finish()
            } catch {
                answer.finish(throwing: Self.vfsError(error))
            }
        }
    }

    // MARK: The cache

    /// Downloads a file to the cache as the job `id`. When this returns or throws, nothing of it can write any more. A
    /// job that is not shown in the queue leaves it then, and so does one that has not ended well: tried again there, it
    /// would write into the cache when nobody waits for the file.
    func download(_ item: PlannedItem, _ spec: JobSpec, as id: JobID) async throws {
        let (ends, end) = AsyncStream.makeStream(of: Never.self)
        state.withLock { $0.downloads[id] = end }
        defer { state.withLock { $0.downloads[id] = nil } }
        let result: Result<Void, any Error>
        do {
            _ = try await enqueue { .jobID(try await $0.submit(spec, id: id, items: [item])) }()
            for await _ in ends {}
            try Task.checkCancellation()
            guard case .jobItems(let page) = try await read({ .jobItems(try await $0.items(of: id, page: 0)) }),
                let item = page.items.first
            else { throw Self.unknownJob }
            result =
                switch item.state {
                case .done: .success(())
                // The user can cancel it in the queue.
                case .cancelled: .failure(VFSError.cancelled)
                default: .failure(item.lastError ?? Self.notOpen)
                }
        } catch {
            result = .failure(error)
        }
        // Not in this task, which can be cancelled.
        await Task {
            var leaves = !spec.showInQueue
            if case .failure = result {
                leaves = true
                _ = try? await enqueue { queue in
                    try await queue.cancel(id)
                    return .done
                }()
            }
            if leaves { _ = try? await enqueueRemoval(of: [id])() }
        }.value
        try result.get()
    }

    /// The fetches of an earlier process: nobody waits for their files any more.
    private func endFetches(in queue: TransferQueue) async {
        let fetches = ((try? await queue.jobs()) ?? []).filter {
            if case .fetchToCache = $0.spec.operation { true } else { false }
        }
        for job in fetches where !job.state.isTerminal { try? await queue.cancel(job.id) }
        let hidden = fetches.filter { !$0.spec.showInQueue }.map(\.id)
        if !hidden.isEmpty { try? await queue.removeJobsAfterCleanUp(hidden) }
    }

    /// The queue is over. What a removal still waits for may never end, and no event comes of the downloads any more.
    private func endWaits(with error: VFSError) {
        let (removals, downloads) = state.withLock { state in
            defer { state.removals = [:] }
            return (Array(state.removals.values), Array(state.downloads.values))
        }
        for answer in removals { answer.finish(throwing: error) }
        for end in downloads { end.finish() }
    }

    /// Does not wait in line, only for the opening. Works also when the queue has halted.
    func read(_ body: (TransferQueue) async throws -> Reply) async throws -> Reply {
        guard let hosted = state.withLock({ $0.hosted }) else { throw Self.notOpen }
        let (queues, opened) = AsyncThrowingStream.makeStream(of: TransferQueue.self)
        Task {
            opened.yield(with: await hosted.opening.result)
            opened.finish()
        }
        do {
            return try await body(try await Self.first(of: queues))
        } catch {
            throw Self.vfsError(error)
        }
    }

    /// Throws `CancellationError` at once when the task is cancelled, unlike `Task.value`.
    private static func first<Element: Sendable>(
        of stream: AsyncThrowingStream<Element, any Error>
    ) async throws -> Element {
        for try await element in stream { return element }
        throw CancellationError()
    }

    /// No text of the journal or of a file system may go to the app.
    private static func vfsError(_ error: any Error) -> VFSError {
        switch error {
        case is QueueHasShutDown: notOpen
        case JournalError.unknownJob: unknownJob
        default: Journal.problem(for: error)
        }
    }

    // MARK: The end

    /// `prepareShutdown`: ends the queue in order, after the commands before this. Done also without a queue. Call it
    /// when the session has accepted the request. `closeSessions` runs before the answer, also if nobody waits for that
    /// any more.
    func shutDown(andThen closeSessions: @escaping @Sendable () async -> Void) -> Work {
        let (answers, answer) = AsyncThrowingStream.makeStream(of: Reply.self)
        let ending = changeState { end(&$0, isQuit: true) }
        Task {
            await ending?.value
            await closeSessions()
            answer.yield(.done)
            answer.finish()
        }
        return { try await Self.first(of: answers) }
    }

    /// Whether a command is still in line, or the queue has something to do. Not after a halt: then nothing starts any
    /// more, and `beginShutdown` waits for what still runs.
    func isWorking() async -> Bool {
        let (last, hosted) = state.withLock { ($0.last, $0.hosted) }
        await last?.value
        guard let hosted, let queue = try? await hosted.opening.value, isCurrent(hosted)
        else { return false }
        return await queue.isWorking
    }

    /// For the exit of the engine. From now on the next `hello` opens another queue. The task returns when nothing of
    /// this one can write any more.
    func beginShutdown() -> Task<Void, Never> {
        changeState { state in
            _ = end(&state, isQuit: false)
            return Task { [hosted = state.hosted] in if let hosted { await Self.stopped(hosted) } }
        }
    }

    /// Nil without a queue. A second call gets the end that is under way.
    private func end(_ state: inout State, isQuit: Bool) -> Task<Void, Never>? {
        guard let hosted = state.hosted else { return nil }
        if let ending = hosted.ending { return ending }
        hosted.timer?.cancel()
        let ending = append(to: &state) { [self] in
            guard let queue = try? await hosted.opening.value else { return }
            let removes = isQuit && self.state.withLock { $0.settings.completedTransfers } == .removeOnQuit
            if await !queue.endInOrder(removingCompleted: removes) {
                log.warning("The transfer queue did not end in order. The next opening recovers it.")
            }
            endWaits(with: Self.notOpen)
        }
        state.hosted?.ending = ending
        return ending
    }

    /// Returns when no task of a queue that is over can touch a file or the journal.
    private static func stopped(_ hosted: Hosted) async {
        await hosted.ending?.value
        // One that could not be opened has waited for that itself.
        await (try? hosted.opening.value)?.waitUntilStopped()
    }

    // MARK: The line

    /// `step` begins when everything that was appended before has finished.
    @discardableResult
    private func append(to state: inout State, _ step: @escaping @Sendable () async -> Void) -> Task<Void, Never> {
        let task = Task { [last = state.last] in
            await last?.value
            await step()
        }
        state.last = task
        return task
    }
}

extension JobState {
    /// The job goes on by itself, or as soon as a slot, a connection or a decision is there.
    fileprivate var isActive: Bool { !isTerminal && self != .paused }
}

extension JobSpec.Operation {
    /// The file systems that the operation names.
    fileprivate var fileSystems: Set<FileSystemID> {
        switch self {
        case .copy(let sources, let destination), .move(let sources, let destination):
            Set(sources.map(\.location.fileSystem) + [destination.fileSystem])
        case .delete(let targets), .trash(let targets), .setAttributes(let targets, _):
            Set(targets.map(\.fileSystem))
        case .renameBatch(let directory, _): [directory.fileSystem]
        case .makeDirectory(let location), .createFile(let location): [location.fileSystem]
        case .createSymlink(let links): Set(links.map(\.at.fileSystem))
        // It names only the plan. The queue has the sides.
        case .syncExecution: []
        case .fetchToCache(let source, _): [source.fileSystem]
        case .uploadEditedFile(_, let destination, _, _): [destination.fileSystem]
        }
    }
}
