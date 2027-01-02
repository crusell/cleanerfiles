import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// A value that tests wait on. A waiting test whose task is cancelled goes on, so that a time limit can end it.
final class Watched<Value: Sendable>: Sendable {
    private struct Waiter {
        let id: UUID
        let isEnough: @Sendable (Value) -> Bool
        let continuation: CheckedContinuation<Void, Never>
    }

    private struct State {
        var value: Value
        var waiters: [Waiter] = []
    }

    private let state: Mutex<State>

    init(_ value: Value) {
        state = Mutex(State(value: value))
    }

    var value: Value { state.withLock { $0.value } }

    func update(_ change: (inout Value) -> Void) {
        let due = state.withLock { state in
            change(&state.value)
            let due = state.waiters.filter { $0.isEnough(state.value) }
            state.waiters.removeAll { waiter in due.contains { $0.id == waiter.id } }
            return due
        }
        for waiter in due { waiter.continuation.resume() }
    }

    func wait(until isEnough: @escaping @Sendable (Value) -> Bool) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let goesOn = state.withLock { state in
                    if Task.isCancelled || isEnough(state.value) { return true }
                    state.waiters.append(Waiter(id: id, isEnough: isEnough, continuation: continuation))
                    return false
                }
                if goesOn { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0) }
            }
            waiter?.continuation.resume()
        }
    }
}

extension ManualClock {
    /// `date` starts at the reference date and passes with the same time.
    var engineClock: EngineClock {
        EngineClock(
            now: { self.now.offset },
            sleep: { try await self.sleep(for: $0) },
            date: { Date(timeIntervalSinceReferenceDate: self.now.offset / .seconds(1)) })
    }
}

/// The pool. A file system that was not set up is connected; `.local` has no limit and a connection has 4 slots.
final class FakeSessions: SessionProvider {
    struct Usage: Sendable, Equatable {
        var open = 0
        var most = 0
        var total = 0
        /// Of `total`, those that `openSecondTransferSession` has opened.
        var seconds = 0
    }

    private struct State: Sendable {
        var statuses: [FileSystemID: SessionStatus] = [:]
        var fileSystems: [FileSystemID: any FileSystem] = [:]
        var openErrors: [FileSystemID: [any Error]] = [:]
        var secondErrors: [FileSystemID: [any Error]] = [:]
        var usage: [FileSystemID: Usage] = [:]
    }

    private let state = Mutex(State())
    private let beforeBrowse: @Sendable (FileSystemID) async throws -> Void
    private let beforeOpen: @Sendable (FileSystemID) async -> Void
    private let onClose: @Sendable (FakeSessions, FileSystemID) async -> Void
    private let makeSession: @Sendable (any FileSystem) -> any FileSystem

    /// `beforeBrowse` runs each time a session for listings and single entries is asked for, `beforeOpen` before a
    /// transfer session opens and `onClose` when it closes. `makeSession` makes the file system of each transfer session.
    init(
        _ fileSystems: [any FileSystem] = [],
        beforeBrowse: @escaping @Sendable (FileSystemID) async throws -> Void = { _ in },
        beforeOpen: @escaping @Sendable (FileSystemID) async -> Void = { _ in },
        onClose: @escaping @Sendable (FakeSessions, FileSystemID) async -> Void = { _, _ in },
        makeSession: @escaping @Sendable (any FileSystem) -> any FileSystem = { $0 }
    ) {
        self.makeSession = makeSession
        self.beforeBrowse = beforeBrowse
        self.beforeOpen = beforeOpen
        self.onClose = onClose
        state.withLock { state in
            for fileSystem in fileSystems { state.fileSystems[fileSystem.id] = fileSystem }
        }
    }

    /// The queue is not told.
    func setStatus(
        of fileSystem: FileSystemID, isConnected: Bool = true, slots: Int? = 4, canResume: Bool = true,
        canRemoveMany: Bool = false, doesOneThingAtATime: Bool = false
    ) {
        state.withLock {
            $0.statuses[fileSystem] = SessionStatus(
                isConnected: isConnected, transferSlots: slots, canResumeRead: canResume, canResumeWrite: canResume,
                canRemoveMany: canRemoveMany, doesOneThingAtATime: doesOneThingAtATime)
        }
    }

    /// The next call of `openTransferSession` for `fileSystem` throws `error`.
    func failOpening(of fileSystem: FileSystemID, with error: any Error) {
        state.withLock { $0.openErrors[fileSystem, default: []].append(error) }
    }

    /// The next call of `openSecondTransferSession` for `fileSystem` throws `error`.
    func failSecondOpening(of fileSystem: FileSystemID, with error: any Error) {
        state.withLock { $0.secondErrors[fileSystem, default: []].append(error) }
    }

    /// Of transfer sessions.
    func usage(of fileSystem: FileSystemID) -> Usage {
        state.withLock { $0.usage[fileSystem] ?? Usage() }
    }

    func status(of fileSystem: FileSystemID) -> SessionStatus {
        state.withLock { $0.statuses[fileSystem] }
            ?? SessionStatus(
                isConnected: true, transferSlots: fileSystem == .local ? nil : 4, canResumeRead: true,
                canResumeWrite: true, canRemoveMany: false)
    }

    func browseSession(_ fileSystem: FileSystemID) async throws -> any FileSystem {
        try await beforeBrowse(fileSystem)
        return self.fileSystem(fileSystem)
    }

    func openTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        await beforeOpen(fileSystem)
        try state.withLock { state in
            if let error = state.openErrors[fileSystem]?.popLast() { throw error }
            var usage = state.usage[fileSystem] ?? Usage()
            usage.open += 1
            usage.total += 1
            usage.most = max(usage.most, usage.open)
            state.usage[fileSystem] = usage
        }
        return TransferSession(fileSystem: makeSession(self.fileSystem(fileSystem))) {
            self.state.withLock { $0.usage[fileSystem]?.open -= 1 }
            await self.onClose(self, fileSystem)
        }
    }

    func openSecondTransferSession(_ fileSystem: FileSystemID) async throws -> TransferSession {
        if let error = state.withLock({ $0.secondErrors[fileSystem]?.popLast() }) { throw error }
        let session = try await openTransferSession(fileSystem)
        state.withLock { $0.usage[fileSystem]?.seconds += 1 }
        return session
    }

    private func fileSystem(_ id: FileSystemID) -> any FileSystem {
        state.withLock { state in
            if let known = state.fileSystems[id] { return known }
            let new = InMemoryFileSystem(id: id)
            state.fileSystems[id] = new
            return new
        }
    }
}

/// Performs nothing, but records what it is asked and can hold an item until the test decides.
final class FakePerformer: ItemPerformer {
    enum OnCancel: Sendable {
        case throwsCancellationError, throwsVFSCancelled
        /// Goes on until the test releases or fails the item.
        case ignores
    }

    struct Performance: Sendable {
        var item: TransferItem
        var phase: ItemWork.Phase
        var id: JobItemID { item.item.id }
        var name: String { item.name }
    }

    struct Removal: Sendable {
        var items: [TransferItem]
        var fileSystem: FileSystemID
    }

    enum Event: Sendable {
        case started(Performance)
        case ended(Performance)
    }

    struct State: Sendable {
        /// In the order in which they happened.
        var events: [Event] = []
        var inFlight = 0
        var most = 0
        /// The items whose task was cancelled while they were held, with the stop that was requested then.
        var cancelled: [JobItemID: RunControl.Stop?] = [:]
        /// The calls of `removeMany`, as they began.
        var removals: [Removal] = []
        /// The calls of `discard`, as they began, with one item each.
        var discards: [Removal] = []
        /// Of `cancelled`, those that have not started again since.
        fileprivate var interrupted: Set<JobItemID> = []
        fileprivate var holds: Bool
        fileprivate var decisions: [JobItemID: Result<Void, any Error>] = [:]

        var starts: [Performance] {
            events.compactMap { if case .started(let performance) = $0 { performance } else { nil } }
        }
    }

    private let state: Watched<State>
    private let onCancel: OnCancel
    private let holdsInPlace: Bool
    /// Guards `callbacks`, and is signalled when a thread of `copyInPlace` has to look again.
    private let thread = NSCondition()
    nonisolated(unsafe) private var callbacks: [JobItemID: Int] = [:]
    private let script: @Sendable (ItemWork) async throws -> Void
    private let details: @Sendable (ItemWork) -> ItemDetails
    private let onRemoveMany: @Sendable ([TransferItem]) async throws -> [JobItemID: VFSError]
    private let onDiscard: @Sendable (TransferItem) async throws -> Void
    private let filter = Mutex<EntryFilter?>(nil)

    /// `script` runs when an item starts, before it is held; what it throws is the result of the item.
    /// `holdsInPlace` is for items between local places: they run on a thread of their own that calls
    /// `holdWhilePaused` when the test says so, as `copyfile` calls its progress callback.
    /// `details` are the result of an item that succeeds. `removeMany` and `discard` run in the calls of those names,
    /// which nothing else holds.
    init(
        holds: Bool = false, holdsInPlace: Bool = false, onCancel: OnCancel = .throwsCancellationError,
        script: @escaping @Sendable (ItemWork) async throws -> Void = { _ in },
        details: @escaping @Sendable (ItemWork) -> ItemDetails = { ItemDetails($0.item) },
        removeMany: @escaping @Sendable ([TransferItem]) async throws -> [JobItemID: VFSError] = { _ in [:] },
        discard: @escaping @Sendable (TransferItem) async throws -> Void = { _ in }
    ) {
        state = Watched(State(holds: holds))
        self.holdsInPlace = holdsInPlace
        self.onCancel = onCancel
        self.script = script
        self.details = details
        onRemoveMany = removeMany
        onDiscard = discard
    }

    var now: State { state.value }

    /// The answer of `exclusions(of:)`. Without one this performer does not know sync.
    var excludes: EntryFilter? {
        get { filter.withLock { $0 } }
        set { filter.withLock { $0 = newValue } }
    }

    func exclusions(of sync: SyncSpec) -> EntryFilter? { excludes }

    func wait(until isEnough: @escaping @Sendable (State) -> Bool) async {
        await state.wait(until: isEnough)
    }

    /// Returns when `count` items have started in all; an item counts again for its finish, and when it is repeated.
    func started(_ count: Int) async {
        await state.wait { $0.starts.count >= count }
    }

    /// Returns when the task of the item has been cancelled.
    func cancelled(_ id: JobItemID) async {
        await state.wait { $0.cancelled[id] != nil }
    }

    /// Lets one item end, now or as soon as it starts.
    func release(_ id: JobItemID) {
        state.update { $0.decisions[id] = .success(()) }
        thread.withLock { thread.broadcast() }
    }

    func fail(_ id: JobItemID, with error: any Error) {
        state.update { $0.decisions[id] = .failure(error) }
        thread.withLock { thread.broadcast() }
    }

    /// From now on no item is held.
    func releaseAll() {
        state.update { $0.holds = false }
        thread.withLock { thread.broadcast() }
    }

    /// Makes the thread of an item that can hold in place call `holdWhilePaused` once.
    func callBack(_ id: JobItemID) {
        thread.withLock {
            callbacks[id, default: 0] += 1
            thread.broadcast()
        }
    }

    func perform(_ work: ItemWork) async throws -> ItemDetails {
        try await run(work)
        return details(work)
    }

    func removeMany(_ items: [TransferItem], on fileSystem: any FileSystem) async throws -> [JobItemID: VFSError] {
        state.update { $0.removals.append(Removal(items: items, fileSystem: fileSystem.id)) }
        return try await onRemoveMany(items)
    }

    func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        state.update { $0.discards.append(Removal(items: [item], fileSystem: destination.id)) }
        try await onDiscard(item)
    }

    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack { TakenBack(.isGone) }

    private func run(_ work: ItemWork) async throws {
        let performance = Performance(item: work.item, phase: work.phase)
        let id = performance.id
        state.update {
            $0.events.append(.started(performance))
            $0.interrupted.remove(id)
            $0.inFlight += 1
            $0.most = max($0.most, $0.inFlight)
        }
        defer {
            state.update {
                $0.events.append(.ended(performance))
                $0.inFlight -= 1
                $0.decisions[id] = nil
            }
            thread.withLock { callbacks[id] = nil }
        }
        try await script(work)
        if holdsInPlace, work.item.item.source?.fileSystem == .local, work.item.item.destination?.fileSystem == .local {
            return try await runInPlace(work)
        }
        let ignoresCancel = onCancel == .ignores
        await withTaskCancellationHandler {
            // In a task of its own, whose wait the cancellation does not end.
            await Task { [state] in
                await state.wait {
                    !$0.holds || $0.decisions[id] != nil || (!ignoresCancel && $0.interrupted.contains(id))
                }
            }.value
        } onCancel: {
            wasCancelled(work)
        }
        if let decision = state.value.decisions[id] { return try decision.get() }
        guard Task.isCancelled else { return }
        switch onCancel {
        case .throwsCancellationError: throw CancellationError()
        case .throwsVFSCancelled: throw VFSError.cancelled
        case .ignores: return
        }
    }

    private func wasCancelled(_ work: ItemWork) {
        let id = work.item.item.id
        state.update {
            $0.cancelled[id] = .some(work.control.stop)
            $0.interrupted.insert(id)
        }
        thread.withLock { thread.broadcast() }
    }

    private func runInPlace(_ work: ItemWork) async throws {
        let isFinished = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { continuation.resume(returning: self.copyInPlace(work)) }
            }
        } onCancel: {
            wasCancelled(work)
        }
        guard isFinished else { throw VFSError.cancelled }
        try state.value.decisions[work.item.item.id]?.get()
    }

    /// Blocks its thread. False if it was stopped.
    private func copyInPlace(_ work: ItemWork) -> Bool {
        let id = work.item.item.id
        while true {
            let isFinished: Bool? = thread.withLock {
                while true {
                    if let count = callbacks[id], count > 0 {
                        callbacks[id] = count - 1
                        return nil
                    }
                    let state = state.value
                    if state.interrupted.contains(id) { return false }
                    if !state.holds || state.decisions[id] != nil { return true }
                    thread.wait()
                }
            }
            if let isFinished { return isFinished }
            work.control.holdWhilePaused()
            if work.control.stop == .cancel { return false }
        }
    }
}

/// An event of the queue, with the time of the test's clock when it came.
struct Reported: Sendable {
    var at: Duration
    var event: EngineEvent
}

extension Watched<[Reported]> {
    var problems: [QueueProblem] {
        value.compactMap { if case .queueProblem(let problem) = $0.event { problem } else { nil } }
    }
}

/// A queue on a new journal, with its surroundings.
struct TestQueue: Sendable {
    let queue: TransferQueue
    let sessions: FakeSessions
    let performer: FakePerformer
    let time: ManualClock
    /// Every call of `onJobChange`.
    let changes: Watched<[Job]>
    /// Every call of `onConflict`.
    let conflicts: Watched<[Conflict]>
    /// How often the queue has written to the journal.
    let writes: Watched<Int>
    /// Every call of `onEvent`. Empty unless the queue `reportsEvents`.
    let events: Watched<[Reported]>

    /// Returns when the job has ended.
    @discardableResult
    func end(of id: JobID, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Job {
        await changes.wait { $0.contains { $0.id == id && $0.state.isTerminal } }
        return try #require(
            changes.value.last { $0.id == id && $0.state.isTerminal }, "the job has not ended",
            sourceLocation: sourceLocation)
    }

    /// The job when it has ended because of `command`, perhaps not for the first time, with nothing left in memory.
    @discardableResult
    func end(
        of id: JobID, after command: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> Job {
        let isEnd: @Sendable (Job) -> Bool = { $0.id == id && $0.state.isTerminal }
        let earlier = changes.value.count(where: isEnd)
        try await command()
        await changes.wait { $0.count(where: isEnd) > earlier }
        #expect(await queue.wait { $0.isEmpty }, sourceLocation: sourceLocation)
        try #require(
            changes.value.count(where: isEnd) == earlier + 1, "the job has not ended once",
            sourceLocation: sourceLocation)
        return try #require(changes.value.last(where: isEnd), sourceLocation: sourceLocation)
    }

    /// The job when it has ended once more after Retry.
    func retry(_ id: JobID, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Job {
        try await end(of: id, after: { try await queue.retryFailed(id) }, sourceLocation: sourceLocation)
    }

    /// Returns when the journal's items of a job satisfy `isEnough`, which is asked again after each write.
    @discardableResult
    func items(
        of job: JobID, until isEnough: ([TransferItem]) -> Bool
    ) async throws -> [TransferItem] {
        while true {
            let written = writes.value
            let items = try await queue.items(of: job)
            if isEnough(items) { return items }
            await writes.wait { $0 > written }
            try Task.checkCancellation()
        }
    }

    /// Returns when the journal has the only item of a job in `state`.
    @discardableResult
    func item(
        of job: JobID, in state: JobItem.State, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws -> TransferItem {
        let items = try await items(of: job) { $0.count == 1 && $0[0].item.state == state }
        return try #require(items.first, sourceLocation: sourceLocation)
    }

    /// What the journal says.
    func state(of job: JobID) async throws -> JobState? {
        try await queue.jobs().first { $0.id == job }?.state
    }

    /// Returns when the queue has asked `count` questions in all.
    @discardableResult
    func conflicts(_ count: Int, sourceLocation: SourceLocation = #_sourceLocation) async throws -> [Conflict] {
        await conflicts.wait { $0.count >= count }
        try #require(conflicts.value.count >= count, "not enough questions", sourceLocation: sourceLocation)
        return conflicts.value
    }

    func answer(_ conflict: Conflict, _ decision: ConflictDecision, applyToAll: Bool = false) async throws {
        try await queue.resolveConflict(
            ConflictResolution(
                jobID: conflict.jobID, itemID: conflict.itemID, decision: decision, applyToAll: applyToAll))
    }

    /// The state of a file system has changed, and the queue is told.
    func setConnected(_ isConnected: Bool, _ fileSystem: FileSystemID, slots: Int? = 4) async {
        sessions.setStatus(of: fileSystem, isConnected: isConnected, slots: slots)
        await queue.sessionsChanged()
    }

    /// Returns when something waits for its next attempt, and lets the delay after the first one pass.
    func passBackOff() async {
        await time.waitForSleeper()
        time.advance(by: .seconds(1))
    }

    /// Every `queueProblem` that was sent.
    var problems: [QueueProblem] { events.problems }

    /// Returns when `count` tasks that were told to pause are waiting for their second to pass, and lets it pass.
    func passPauseLimit(of count: Int = 1) async {
        await time.waitForSleepers(count)
        time.advance(by: .seconds(1))
    }
}

/// Runs `body` with a queue whose journal is deleted afterwards, unless the test has a `directory` for it. `recorded` are jobs that the journal has already.
/// Only with `reportsEvents` has the queue an `onEvent`, and with it a timer that samples the progress.
/// `itemPerformer` performs the items instead of `performer`. Without a `retry` of its own a test has no watchdog, which
/// would be one more sleeper for each run, and exact delays. With `restores` the queue goes on with what the journal has.
func withQueue(
    runningItems: Int = 4, speedLimit: UInt64? = nil, sessions: FakeSessions = FakeSessions(),
    performer: FakePerformer = FakePerformer(), itemPerformer: (any ItemPerformer)? = nil,
    retry: RetryPolicy = RetryPolicy(stallLimit: nil, jitter: { 1 }), directory known: URL? = nil,
    recorded: [TransferJob] = [], reportsEvents: Bool = false, restores: Bool = false,
    resumesInterruptedTransfers: Bool = true, _ body: (TestQueue) async throws -> Void
) async throws {
    let directory =
        known ?? FileManager.default.temporaryDirectory.appendingPathComponent("queue-\(UUID().uuidString)")
    defer { if known == nil { try? FileManager.default.removeItem(at: directory) } }
    let journal = try Journal(
        directory: directory, engineBuild: "1", systemBootedAt: .distantPast,
        resumesInterruptedTransfers: resumesInterruptedTransfers)
    for job in recorded { try journal.add(job) }
    var settings = EngineSettings()
    settings.runningItems = runningItems
    settings.speedLimit = speedLimit
    let time = ManualClock()
    let changes = Watched<[Job]>([])
    let conflicts = Watched<[Conflict]>([])
    let writes = Watched(0)
    journal.afterWrite = { writes.update { $0 += 1 } }
    let events = Watched<[Reported]>([])
    var onEvent: (@Sendable (EngineEvent) -> Void)?
    if reportsEvents {
        onEvent = { event in events.update { $0.append(Reported(at: time.now.offset, event: event)) } }
    }
    let queue = TransferQueue(
        journal: journal, sessions: sessions, settings: settings, clock: time.engineClock,
        performer: itemPerformer ?? performer, retry: retry,
        onJobChange: { job in changes.update { $0.append(job) } },
        onConflict: { conflict in conflicts.update { $0.append(conflict) } }, onEvent: onEvent)
    if restores { try await queue.restore() }
    try await body(
        TestQueue(
            queue: queue, sessions: sessions, performer: performer, time: time, changes: changes,
            conflicts: conflicts, writes: writes, events: events))
}

/// A queue that `TransferQueue.open` makes of the journal in `directory`. `writes` counts from after the opening.
func openQueue(
    in directory: URL, sessions: FakeSessions, performer: FakePerformer = FakePerformer(),
    itemPerformer: (any ItemPerformer)? = nil, runningItems: Int = 4, resumesInterruptedTransfers: Bool = true,
    engineBuild: String = "1", systemBootedAt: Date = .distantPast, time: ManualClock = ManualClock(),
    events: Watched<[Reported]> = Watched([]), openingHook: sending OpeningHook = { _, _ in }
) async throws -> TestQueue {
    var settings = EngineSettings()
    settings.runningItems = runningItems
    settings.resumesInterruptedTransfers = resumesInterruptedTransfers
    let changes = Watched<[Job]>([])
    let conflicts = Watched<[Conflict]>([])
    let writes = Watched(0)
    let queue = try await TransferQueue.open(
        directory: directory, engineBuild: engineBuild, systemBootedAt: systemBootedAt, sessions: sessions,
        settings: settings, clock: time.engineClock, performer: itemPerformer ?? performer,
        retry: RetryPolicy(stallLimit: nil, jitter: { 1 }), onJobChange: { job in changes.update { $0.append(job) } },
        onConflict: { conflict in conflicts.update { $0.append(conflict) } },
        onEvent: { event in events.update { $0.append(Reported(at: time.now.offset, event: event)) } },
        openingHook: openingHook)
    await queue.afterEachWrite { writes.update { $0 += 1 } }
    return TestQueue(
        queue: queue, sessions: sessions, performer: performer, time: time, changes: changes, conflicts: conflicts,
        writes: writes, events: events)
}

/// `first` leaves a job that has ended, or is paused without `endsAtRest`, and `second` goes on with it: with the same queue or, if the engine
/// `restarts`, with a new one on the same journal.
func withQueues(
    restarts: Bool, endsAtRest: Bool = true, runningItems: Int = 4, sessions: FakeSessions = FakeSessions(),
    performer: FakePerformer = FakePerformer(), itemPerformer: (any ItemPerformer)? = nil,
    first: (TestQueue) async throws -> JobID, second: (TestQueue, JobID) async throws -> Void
) async throws {
    try await withJournalDirectory { directory in
        var job: JobID?
        try await withQueue(
            runningItems: runningItems, sessions: sessions, performer: performer, itemPerformer: itemPerformer,
            directory: directory
        ) { test in
            let id = try await first(test)
            job = id
            if endsAtRest { #expect(await test.queue.wait { $0.isEmpty }) }
            if restarts { try await test.queue.shutDown() } else { try await second(test, id) }
        }
        guard restarts, let job else { return }
        try await withQueue(
            runningItems: runningItems, sessions: sessions, performer: performer, itemPerformer: itemPerformer,
            directory: directory, restores: true
        ) { test in try await second(test, job) }
    }
}

extension TransferQueue {
    /// The engine shuts down in order, so the next one does not doubt what it has written.
    /// Also after a halt, with which some tests end an engine.
    func shutDown() throws {
        journal.refusal = nil
        try journal.markCleanShutdown()
    }

    /// What the journal says, in the order of the ids.
    func items(of job: JobID) throws -> [TransferItem] {
        try journal.items(of: job)
    }

    /// In one step, before anything that Retry has started can do something.
    func retryAndCancel(_ job: JobID) throws {
        try retryFailed(job)
        try cancel(job)
    }

    func directoriesToList(of job: JobID) throws -> [JobItemID] {
        try journal.pendingDirectories(of: job).map(\.itemID)
    }

    func rememberedChoices(of job: JobID) throws -> [ConflictKind: ConflictDecision]? {
        try journal.jobs().first { $0.job.id == job }?.rememberedChoices
    }

    /// The names of the items of a job that the journal has in `state`.
    func names(_ state: JobItem.State, of job: JobID) throws -> [String] {
        try items(of: job).filter { $0.item.state == state }.map(\.name)
    }

    /// Called before each write to the journal. If it throws, nothing is written.
    func beforeEachWrite(_ hook: @escaping @Sendable () throws -> Void) {
        journal.beforeWrite = hook
    }

    func afterEachWrite(_ hook: @escaping @Sendable () -> Void) {
        journal.afterWrite = hook
    }

    /// Ends the queue as an engine that is lost does, so that another one can open the journal.
    func loseEngine() async {
        halt(DatabaseError(code: 13))
        await waitUntilStopped()
    }

    /// Nothing is left in memory of jobs that have ended.
    var isEmpty: Bool {
        active.isEmpty && runs.isEmpty && runOfItem.isEmpty && claims.isEmpty && retryTimer == nil && sampler == nil
    }

    /// Returns when `isTrue`, for what the queue does without a write to the journal. False if the test has taken too
    /// long.
    func wait(until isTrue: @Sendable (isolated TransferQueue) -> Bool) async -> Bool {
        while !isTrue(self), !Task.isCancelled { await Task.yield() }
        return isTrue(self)
    }

    /// The items of the runs that were asked to stop and have not ended yet, in the order in which the runs started.
    var stopping: [String] {
        runs.filter { $0.control.stop != nil }.sorted { $0.id < $1.id }.flatMap(\.items).map(\.name)
    }
}

/// What the suites of the scheduler make their jobs from.
protocol SchedulerFixtures {}

private let farID = FileSystemID.connection(UUID())
private let furtherID = FileSystemID.connection(UUID())

extension SchedulerFixtures {
    var far: FileSystemID { farID }
    var further: FileSystemID { furtherID }
    var diskFull: DatabaseError { DatabaseError(code: 13) }

    /// A file that runs alone, unless `size` says otherwise.
    func file(
        _ name: String, from source: FileSystemID = .local, to destination: FileSystemID = .local,
        as newName: String? = nil, size: UInt64 = 1 << 20
    ) throws -> PlannedItem {
        PlannedItem(
            kind: .file, action: .copy, source: try .at("from/\(name)", on: source),
            destination: try .at("to/\(newName ?? name)", on: destination), size: size)
    }

    func files(
        _ count: Int, _ prefix: String = "f", from source: FileSystemID = .local,
        to destination: FileSystemID = .local, size: UInt64 = 1 << 20
    ) throws -> [PlannedItem] {
        try (0..<count).map { try file("\(prefix)\($0)", from: source, to: destination, size: size) }
    }

    func spec(_ priority: JobPriorityClass = .user) throws -> JobSpec {
        switch priority {
        case .interactive: JobSpec(operation: .fetchToCache(source: try .at("from"), purpose: .preview))
        case .user: JobSpec(operation: .copy(sources: [], destinationDirectory: try .at("to")))
        case .sync: JobSpec(operation: .syncExecution(plan: UUID(), overrides: []))
        }
    }

    /// Expanded, from local paths to a connection.
    func copy(_ paths: String...) throws -> JobSpec {
        JobSpec(
            operation: .copy(
                sources: try paths.map { SourceRef(location: try .at($0)) },
                destinationDirectory: try .at("in", on: far)))
    }

    func memory(
        _ nodes: [TreeNode], id: FileSystemID = .local, listBatchSize: Int = 500
    ) async throws -> InMemoryFileSystem {
        let fileSystem = InMemoryFileSystem(id: id, listBatchSize: listBatchSize)
        try await TreeBuilder.build(nodes, in: .root, on: fileSystem)
        return fileSystem
    }

    func small(_ name: String) -> TreeNode {
        TreeNode(name, .file(size: 10, seed: 1))
    }
}

extension FileName {
    /// The temporary name that `savePart` gives to an item.
    static let part = FileName(raw: Data("part".utf8))
}

/// Names a temporary file, as a copy does before it writes. For the script of a `FakePerformer`.
@Sendable func savePart(_ work: ItemWork) async throws {
    guard work.phase == .start, work.item.item.kind != .directory else { return }
    var details = ItemDetails(work.item)
    details.tempName = .part
    try await work.save(details)
}

/// What is there and what comes, in the questions of a `FakePerformer`.
let incoming = Entry(name: FileName(raw: Data("incoming".utf8)), kind: .file, isHidden: false, backendSpecific: [:])
let existing = Entry(name: FileName(raw: Data("existing".utf8)), kind: .file, isHidden: false, backendSpecific: [:])

/// Throws what a performer does whose item finds its name taken: a question without an answer, and what follows from
/// the answer. Does nothing if the item goes on.
func findNameTaken(_ kind: ConflictKind = .fileExists, _ work: ItemWork) throws {
    let answer = work.item.item.conflict.flatMap { $0.kind == kind ? $0.decision : nil }
    switch answer ?? work.rememberedChoices[kind] {
    case nil: throw ConflictOutcome.ask(kind, source: incoming, destination: existing)
    case .skip: throw ConflictOutcome.skip(warning: nil)
    case .keepBoth where work.item.item.resultPath == nil:
        guard let path = work.item.item.destination?.path, let directory = path.parent, let name = path.components.last
        else { return }
        throw ConflictOutcome.rename(to: try directory.appending(name.numbered(2)))
    default: break
    }
}

extension TransferItem {
    /// The last component of the source, or of the destination without one.
    var name: String {
        (item.source ?? item.destination)?.path.components.last?.display ?? "/"
    }
}

extension Location {
    /// `path` has components separated by slashes.
    static func at(_ path: String, on fileSystem: FileSystemID = .local) throws -> Location {
        Location(
            fileSystem: fileSystem,
            path: try path.split(separator: "/").reduce(VFSPath.root) { try $0.appending(String($1)) })
    }
}
