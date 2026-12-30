import Diagnostics
import EngineProtocol
import Foundation
import Synchronization
import TransferEngine
import VFS

private let log = Log(.engineService)

/// Hosts the transfer queue for all sessions: opens it, passes the commands on in their order, sends its events, and
/// ends it (transfers.md sections 12, 14 and 16).
///
/// What a request does to the state here happens before `EngineSession.receive` returns, so the next request finds it.
/// Everything that can take time is in tasks. Lock order: `EngineSession` or `IdleExit`, then this. Nothing is called
/// back under the lock.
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
    }

    private static let notOpen = VFSError.other(
        domain: "EngineService", code: 1, message: "The transfer queue is not open.")
    private static let unknownJob = VFSError.other(
        domain: "EngineService", code: 2, message: "The job is no longer in the queue.")

    private let backends: BackendRegistry
    private let clock: EngineClock
    private let state = Mutex(State())

    init(backends: BackendRegistry, clock: EngineClock) {
        self.backends = backends
        self.clock = clock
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
            return try await TransferQueue.open(
                directory: directory,
                engineBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                systemBootedAt: SystemBoot.date(), sessions: JobSessions(backends: backends),
                settings: state.withLock { $0.settings }, clock: clock, performer: DataPath(),
                // The queue must not keep the host.
                onConflict: { [weak self] in self?.send(.conflictRaised($0)) },
                onEvent: { [weak self] event in
                    if case .queueProblem(.journalUnavailable) = event { self?.noteFailure(of: id) }
                    self?.send(event)
                })
        } catch {
            log.error("The transfer queue could not be opened: \(.public(String(reflecting: type(of: error))))")
            throw error
        }
    }

    /// The queue calls this on its actor, in order, and has coalesced already.
    private func send(_ event: EngineEvent) {
        for transport in state.withLock({ Array($0.transports.values) }) { transport.send(.event(event)) }
    }

    private func noteFailure(of id: Int) {
        let timer = state.withLock { state in
            guard state.hosted?.id == id else { return nil as Task<Void, Never>? }
            state.hosted?.hasFailed = true
            return state.hosted?.timer
        }
        timer?.cancel()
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
        enqueue { queue, answer in
            answer.yield(try await command(queue))
            answer.finish()
        }
    }

    /// Like the other commands, but those after it do not wait for the clean-ups, which can take long.
    func enqueueRemoval(of jobs: [JobID]) -> Work {
        enqueue { [clock] queue, answer in await Self.startRemoval(of: jobs, from: queue, clock, answer) }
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
    private static func startRemoval(
        of jobs: [JobID], from queue: isolated TransferQueue, _ clock: EngineClock, _ answer: Answer
    ) {
        Task.immediate {
            do {
                while true {
                    let mayGoOn = queue.isWorking
                    try await queue.removeJobs(jobs)
                    // It leaves out a job that was cancelled just now, until that has been cleaned up. If the queue had
                    // nothing to do, that waits for a connection.
                    guard mayGoOn, try jobs.contains(where: { try queue.journal.job($0)?.job.state.isTerminal == true })
                    else { break }
                    try await clock.sleep(.milliseconds(200))
                }
                answer.yield(.done)
                answer.finish()
            } catch {
                answer.finish(throwing: Self.vfsError(error))
            }
        }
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
    /// when the session has accepted the request.
    func shutDown() -> Work {
        let (answers, answer) = AsyncThrowingStream.makeStream(of: Reply.self)
        let ending = state.withLock { end(&$0, isQuit: true) }
        Task {
            await ending?.value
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
        guard let hosted, let queue = try? await hosted.opening.value,
            state.withLock({ $0.hosted?.id == hosted.id && $0.hosted?.isOver == false })
        else { return false }
        return await queue.isWorking
    }

    /// For the exit of the engine. From now on the next `hello` opens another queue. The task returns when nothing of
    /// this one can write any more.
    func beginShutdown() -> Task<Void, Never> {
        state.withLock { state in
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
