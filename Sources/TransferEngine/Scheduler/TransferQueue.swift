import Diagnostics
import EngineProtocol
import Foundation
import VFS

/// Owns the journal and runs the jobs (transfers.md sections 2 to 5).
///
/// Every change goes to the journal first and then to memory. If the journal refuses a change, or a change breaks the
/// state machine, the queue halts: it stops what runs, starts nothing more, and answers every command with the error.
package actor TransferQueue: ExpansionOwner {
    package let journal: Journal

    let sessions: any SessionProvider
    let clock: EngineClock
    let performer: any ItemPerformer
    let retry: RetryPolicy
    let speedLimit: SpeedLimit
    /// The setting. A fetch to the cache does not ask it.
    var quarantinesDownloads: Bool
    /// The setting.
    var resumesAutomatically: Bool
    private let onJobChange: @Sendable (Job) -> Void
    private let onConflict: @Sendable (Conflict) -> Void
    let onEvent: (@Sendable (EngineEvent) -> Void)?
    var coalescer = EventCoalescer()
    /// Samples the progress (`TransferQueue+Progress.swift`). Nil while there is nothing to sample, and always without
    /// `onEvent`.
    var sampler: Task<Void, Never>?
    let log = Log(.transferEngine)

    var active: [JobID: ActiveJob] = [:]
    var lastRunID = 0
    var runOfItem: [JobItemID: Run] = [:]
    var ledger: SlotLedger
    /// The items that write to a destination, over all jobs.
    var claims: [ClaimKey: Claim] = [:]
    /// The items without a claim whose data at the destination is still their own. Nil until it is needed for the first time.
    var partialData: PartialDataOwners?
    /// Sleeps until the earliest of all `ActiveJob.deadlines`. Nil if there is none.
    var retryTimer: (deadline: Duration, task: Task<Void, Never>)?
    /// Nil until the first job is submitted.
    private var lastPosition: Int?
    /// What halted the queue.
    private(set) var haltError: (any Error)?
    /// Set while `open` restores the jobs: it can still replace a journal with a row that cannot be read, so `halt` does
    /// not report that one.
    var replacesUnreadableJournal = false
    /// Set from the first call of `endInOrder` on.
    var ending: Task<Bool, Never>?

    /// Those whose task has not returned yet.
    var runs: [Run] { active.values.flatMap(\.runs) }

    /// `onJobChange` is called on the actor after each saved change of a job's state, but not for a new job.
    /// `onConflict` is called on the actor when the journal has an item that waits for a decision of the user.
    /// `onEvent` is called on the actor with `jobProgress` and `jobStateChanged` (transfers.md section 12).
    package init(
        journal: sending Journal, sessions: any SessionProvider, settings: EngineSettings, clock: EngineClock,
        performer: any ItemPerformer, retry: RetryPolicy = RetryPolicy(),
        onJobChange: @escaping @Sendable (Job) -> Void = { _ in },
        onConflict: @escaping @Sendable (Conflict) -> Void = { _ in },
        onEvent: (@Sendable (EngineEvent) -> Void)? = nil
    ) {
        self.journal = journal
        self.sessions = sessions
        self.clock = clock
        self.performer = performer
        self.retry = retry
        self.onJobChange = onJobChange
        self.onConflict = onConflict
        self.onEvent = onEvent
        speedLimit = SpeedLimit(bytesPerSecond: settings.speedLimit, clock: clock)
        ledger = SlotLedger(runningItems: settings.runningItems)
        quarantinesDownloads = settings.quarantinesDownloads
        resumesAutomatically = settings.resumesInterruptedTransfers
    }

    // MARK: Commands

    /// Puts a job at the end of the queue. `items` is for an operation that is not expanded; expansion is then
    /// complete at once. An operation on single entries makes its own. If this throws, nothing has changed. A halt
    /// after the job was saved does not throw: the journal has the job, and the next command throws.
    ///
    /// With `sync` the items are those of a confirmed sync (transfers.md section 18.6): a folder among them that has an
    /// expectation can be handed to the lister, and the deletions wait for everything else. Throws `unsupported` if the
    /// performer does not know sync, if an item of a sync that can still run has no expectation, and if an item of another job
    /// has one.
    @discardableResult
    package func submit(
        _ spec: JobSpec, id: JobID = UUID(), groupID: UUID? = nil, items planned: [PlannedItem]? = nil,
        sync: SyncSpec? = nil
    ) throws -> JobID {
        if let haltError { throw haltError }
        if let sync {
            guard let planned, knows(sync),
                // It would be carried out without a second look. One with a `skipReason` has ended already.
                planned.allSatisfy({ $0.expectation != nil || $0.skipReason != nil })
            else { throw VFSError.syncUnknown }
        } else if planned?.contains(where: { $0.expectation != nil }) == true {
            throw VFSError.syncUnknown
        }
        let planned = try planned ?? spec.operation.plannedItems
        let last = try lastPosition ?? journal.lastQueuePosition() ?? 0
        var job = TransferJob(
            id: id, spec: spec, queuePosition: last + 1, groupID: groupID, createdAt: clock.date(), sync: sync)
        var items: [TransferItem] = []
        if let planned {
            items = planned.map { TransferItem($0, id: journal.makeItemID(), of: id) }
            // It would wait for ever for a listing.
            if items.contains(where: { $0.isExpanded && !$0.item.state.isTerminal }) {
                throw VFSError.unsupported(operation: "submit")
            }
            for item in items { job.add(item) }
            job.finishExpansion()
        }
        try journal.add(job, items: items)

        lastPosition = last + 1
        let record = ActiveJob(job, expansion: planned == nil || sync != nil ? makeExpansion(of: job) : nil)
        if case .renameBatch = spec.operation { record.renames = RenamePlan(items) }
        active[id] = record
        takeOver(job, items, by: record)
        // Ends a job without items.
        commit(record) { _ in }
        startLister(of: record)
        schedule()
        return id
    }

    /// Without the exclusions nothing of a sync may be listed, copied or deleted.
    func knows(_ sync: SyncSpec) -> Bool { performer.exclusions(of: sync) != nil }

    private func makeExpansion(of job: TransferJob, markerMayRemain: Bool = false) -> Expansion {
        Expansion(
            job: job.job.id, markerMayRemain: markerMayRemain,
            excludes: job.sync.flatMap { performer.exclusions(of: $0) },
            fileSystem: { [sessions] in try await sessions.browseSession($0) })
    }

    /// For a job of the journal that is not in memory. With `owing` it had ended, and only these items are cleaned up.
    func makeRecord(of job: TransferJob, owing items: [TransferItem]? = nil) throws -> ActiveJob {
        let record = items.map { ActiveJob(job, owing: $0) } ?? makeUnfinishedRecord(of: job)
        if case .renameBatch = job.job.spec.operation {
            record.renames = RenamePlan(try journal.items(of: job.job.id))
        }
        return record
    }

    private func makeUnfinishedRecord(of job: TransferJob) -> ActiveJob {
        let isExpanded = !Expansion.fileSystems(of: job).isEmpty
        // A lister that came to its end has left no marker, and that of a sync makes none.
        let markerMayRemain =
            job.sync == nil && (!job.job.counters.expansionComplete || job.expansionFailure != nil)
        let record = ActiveJob(
            job, expansion: isExpanded ? makeExpansion(of: job, markerMayRemain: markerMayRemain) : nil)
        record.writers = nil
        return record
    }

    /// Every job in the journal, in queue order. Works also when the queue has halted, but not after `endInOrder`.
    /// Without an `await`, so that every change sent so far is in the jobs and has at most their revision.
    package func jobs() throws -> [Job] {
        if let haltError = haltError as? QueueHasShutDown { throw haltError }
        var jobs = try journal.jobs().map(\.job)
        let revision = revision
        for index in jobs.indices { jobs[index].revision = revision }
        return jobs
    }

    /// The jobs that have not ended, from memory and in no order.
    package var unendedJobs: [Job] { active.values.map(\.job.job).filter { !$0.state.isTerminal } }

    /// The sides of every sync job that has not ended.
    package var unendedSyncs: [JobID: SyncSpec] {
        active.compactMapValues { $0.job.job.state.isTerminal ? nil : $0.job.sync }
    }

    /// Items of the job in discovery order, 200 to a page, the first page is 0. Throws `JournalError.unknownJob`. Works
    /// when `jobs` does.
    package func items(of id: JobID, page: Int) throws -> JobItemPage {
        if let haltError = haltError as? QueueHasShutDown { throw haltError }
        guard try journal.contains(id) else { throw JournalError.unknownJob(id) }
        let size = 200
        // The page comes from another process.
        let (offset, overflows) = page.multipliedReportingOverflow(by: size)
        guard page >= 0, !overflows else { return JobItemPage(items: [], hasMore: false) }
        let items = try journal.items(of: id, offset: offset, limit: size + 1)
        return JobItemPage(items: items.prefix(size).map(\.item), hasMore: items.count > size)
    }

    // MARK: Changing

    /// Makes every change of a job after `submit`: the journal first, then memory. Ends the job if this was the last
    /// thing to do. False if the queue has halted; the change is then not made.
    @discardableResult
    func commit(
        _ record: ActiveJob, listed: [JobItemID] = [], _ body: (inout JobChange) throws -> Void
    ) -> Bool {
        guard haltError == nil else { return false }
        var change = JobChange(of: record)
        do {
            try body(&change)
            try change.endJobIfDone(at: clock.date())
            // The lister saves by itself, and only `takeOver` is left of that.
            if change.items.isEmpty, listed.isEmpty, change.job == record.job {
                report(record)
                return true
            }
            try journal.save(
                change.job, items: change.sortedItems, removed: change.removed, listed: listed,
                discovered: change.discovered)
        } catch {
            halt(error)
            return false
        }
        let before = record.job.job.state
        for directory in change.discovered { record.reopen(directory.itemID) }
        for item in change.formerItems { record.tally.remove(item) }
        if let error = change.expansionError { record.tally.addExpansionError(error) }
        for (id, attempt) in change.failedAttempts {
            record.deadlines[id] = attempt.deadline
            record.reached[id] = attempt.reached
        }
        let isAnswered = takeOver(change.job, change.sortedItems, listed: listed, by: record)
        if isAnswered || change.reopensExpansion {
            // The lister has something to do again, whatever else waits for the user.
            record.expansion?.waitsForDecision = false
            startLister(of: record)
        }
        report(record)
        if change.job.job.state != before { onJobChange(change.job.job) }
        for var conflict in change.raised where record.items[conflict.itemID]?.item.state == .needsDecision {
            conflict.remaining = (record.openConflicts[conflict.kind]?.count ?? 1) - 1
            onConflict(conflict)
        }
        dropIfEnded(record)
        return true
    }

    /// Brings memory up to date with what the journal holds now. `items` are in the order of their ids. True if one of
    /// them no longer waits for a decision.
    @discardableResult
    func takeOver(
        _ job: TransferJob, _ items: [TransferItem], listed: [JobItemID] = [], by record: ActiveJob
    ) -> Bool {
        let mayDelete = record.mayDelete
        record.job = job
        var affected: [JobItemID] = []
        var isAnswered = false
        for item in items {
            let id = item.item.id
            let before = record.items.updateValue(item, forKey: id)
            noteChangedDirectories(of: item, after: before, in: record)
            if let before, before.item.state == item.item.state { continue }
            // An ended directory can still be there for the lister, and come back.
            if let before, !before.item.state.isTerminal {
                record.ready.remove(id, in: Lane(before))
                if before.item.state == .pending, !before.isSyncDeletion { record.pendingItems -= 1 }
                if before.item.state == .needsDecision {
                    record.closeConflict(of: before)
                    isAnswered = true
                }
            } else {
                record.add(item)
            }
            if item.item.state == .pending, !item.isSyncDeletion { record.pendingItems += 1 }
            if item.item.state == .needsDecision { record.openConflict(of: item) }
            if item.item.state == .awaitingChildren { record.noteFolder(of: item) }
            affected.append(id)
            record.renames?.note(item)
            affected += record.renames?.waiters(of: id) ?? []
            if item.item.state == .awaitingChildren { affected += record.children[id] ?? [] }
            if item.item.state.isTerminal {
                record.noteOutcome(of: item)
                record.tally.add(item.item)
                if item.item.state == .cancelled, mayLeavePartialData(item, before: before, of: record) {
                    record.leftovers[id] = item
                } else if item.item.state == .failed || item.item.state == .cancelled {
                    partialData?.add(item)
                }
                if before != nil {
                    record.end(item)
                    if let run = runOfItem[id] { stop(run) }
                    if let parent = item.parentItemID { affected.append(parent) }
                }
                if !record.unlisted.contains(id) { record.items[id] = nil }
                releaseClaim(of: id, in: record)
            }
        }
        for directory in listed {
            record.order.listed(directory)
            record.unlisted.remove(directory)
            if record.items[directory]?.item.state.isTerminal == true { record.items[directory] = nil }
            affected.append(directory)
        }
        // Nothing joins below a folder that waits for a decision, so its descendants are counted once.
        for item in items where item.item.state == .needsDecision { record.holdDescendants(of: item.item.id) }
        let startable = record.pendingItems - record.heldItems
        if let expansion = record.expansion, expansion.pendingItems != startable { expansion.pendingItems = startable }
        if record.mayDelete, !mayDelete {
            affected += record.syncDeletions.sorted()
        } else if !record.mayDelete, mayDelete {
            // Something else has come back, such as what had found the disk full.
            for id in record.syncDeletions.sorted() {
                if let item = record.items[id] { record.ready.remove(id, in: Lane(item)) }
            }
        }
        for id in affected { offer(id, of: record) }
        return isAnswered
    }

    /// Makes the item ready if only a slot, a connection or its destination can still keep it waiting.
    func offer(_ id: JobItemID, of record: ActiveJob) {
        guard runOfItem[id] == nil, record.deadlines[id] == nil, let item = record.items[id] else { return }
        let isReady =
            switch item.item.state {
            case .pending: record.mayStart(item)
            case .awaitingChildren: record.order.mayFinish(id)
            case .running, .needsDecision, .verifying, .paused, .waitingForConnection, .retryWait, .done, .skipped,
                .failed, .cancelled:
                false
            }
        if isReady { record.ready.insert(item) }
    }

    /// The journal keeps the job.
    func dropIfEnded(_ record: ActiveJob) {
        let job = record.job.job
        guard job.state.isTerminal, record.runs.isEmpty, record.lister == nil, record.leftovers.isEmpty,
            record.cleanUp == nil, record.markerSweep == nil, !record.isBeingRemoved, !sweepMarker(of: record),
            active[job.id] === record
        else { return }
        active[job.id] = nil
        applyRetention(after: job.finishedAt)
    }

    func halt(_ error: any Error) {
        guard haltError == nil else { return }
        let text = Self.isOwn(error) ? "\(error)" : Self.typeName(of: error)
        log.error("The transfer queue has halted: \(.public(text))")
        stopEverything(with: error)
        if replacesUnreadableJournal, case JournalError.unreadable = error { return }
        // Whoever ends the queue learns it from the result of `endInOrder`.
        if !isEnding { onEvent?(.queueProblem(.journalUnavailable(Journal.problem(for: error)))) }
    }

    /// From now on every command throws `error`, nothing starts and nothing is saved.
    func stopEverything(with error: any Error) {
        haltError = error
        journal.refusal = error
        for run in runs { stop(run) }
        for record in active.values {
            record.lister?.cancel()
            record.cleanUp?.cancel()
            record.markerSweep?.cancel()
        }
        setRetryTimer()
        stopSamplingIfIdle()
    }

    /// The text of an unknown error can come from a server.
    static func typeName(of error: any Error) -> String { String(reflecting: type(of: error)) }

    /// The journal or the state machine refused something.
    private static func isOwn(_ error: any Error) -> Bool {
        error is TransitionError || error is JournalError || error is DatabaseError
    }

    // MARK: Expansion

    package func currentJob(_ id: JobID) -> TransferJob {
        guard let record = active[id] else { preconditionFailure("The lister asked for a job that has ended") }
        return record.job
    }

    package func currentItem(_ id: JobItemID) -> TransferItem {
        for record in active.values {
            if let item = record.items[id] { return item }
        }
        preconditionFailure("The lister asked for an item that is not a directory to list")
    }

    package func isUndecided(_ directory: JobItemID) -> Bool {
        guard let record = active.values.first(where: { $0.items[directory] != nil }) else { return false }
        var next: JobItemID? = directory
        while let id = next, let item = record.items[id] {
            if item.item.state == .needsDecision { return true }
            next = item.parentItemID
        }
        return false
    }

    package func expansionSaved(_ job: TransferJob, items: [TransferItem], listed: JobItemID?) {
        guard let record = active[job.job.id] else { preconditionFailure("The lister has outlived its job") }
        record.listerAttempts = 0
        takeOver(job, items, listed: [listed].compactMap(\.self), by: record)
        commit(record) { change in
            for item in items where item.isExpanded && item.item.state == .failed {
                try change.failChildren(of: item.item.id, with: item.item.lastError)
            }
        }
        schedule()
    }

    /// Does nothing if there is nothing to list now, or nothing before the user has answered. While the task of a
    /// stopped lister has not returned, the next one starts when it does.
    func startLister(of record: ActiveJob) {
        let job = record.job.job
        // A sweep would take the marker of this lister away.
        guard haltError == nil, !isEnding, record.lister == nil, record.markerSweep == nil, !record.listerWaits,
            let expansion = record.expansion, !expansion.waitsForDecision, job.state != .paused, !job.state.isTerminal,
            !job.counters.expansionComplete
        else { return }
        record.listerAttempts = 0
        record.lister = Task {
            await self.list(expansion, of: record)
            record.lister = nil
            self.startLister(of: record)
            self.dropIfEnded(record)
            self.schedule()
        }
    }

    /// Returns when everything is listed, when the rest cannot be, when the queue has stopped the task, or when the
    /// lister has to wait for a connection or for a decision of the user.
    private func list(_ expansion: Expansion, of record: ActiveJob) async {
        // Perhaps only the lister kept the job from waiting for a connection.
        expansion.onWait = { if record.runs.isEmpty { self.schedule() } }
        defer { expansion.onWait = {} }
        while true {
            do {
                if let deadline = record.listerDeadline {
                    do { try await clock.sleep(max(.zero, deadline - clock.now())) } catch { return }
                    record.listerDeadline = nil
                }
                return try await expansion.run(on: self)
            } catch {
                if Task.isCancelled || record.job.job.state.isTerminal { return }
                if Self.isOwn(error) { return halt(error) }
                let known = error as? VFSError
                guard error is CancellationError || known?.isInterruption == true else {
                    return failExpansion(of: record, with: error)
                }
                if known?.canMeanLostConnection == true, !isConnected(record.fileSystems) {
                    record.listerWaits = true
                    return
                }
                record.listerAttempts += 1
                guard let next = retry.delay(after: record.listerAttempts, known) else {
                    return failExpansion(of: record, with: error)
                }
                record.listerDeadline = clock.now() + next
            }
        }
    }

    /// What is not listed by now never will be.
    private func failExpansion(of record: ActiveJob, with error: any Error) {
        log.warning(
            """
            Job \(.public(record.job.job.id.uuidString)) could not list everything: \
            \(.public(Self.typeName(of: error)))
            """)
        let error = VFSError(recording: error)
        let unlisted = record.unlisted.sorted()
        commit(record, listed: unlisted) { change in
            for directory in unlisted { try change.fail(directory, with: error) }
            let isOnItem = unlisted.contains { change.items[$0]?.item.state == .failed }
            change.job.expansionFailure = ExpansionFailure(error: error, isOnItem: isOnItem)
            change.job.finishExpansion()
        }
        schedule()
    }
}

/// A job that has not ended, or that still has a task. Used only on the queue's actor.
final class ActiveJob {
    var job: TransferJob
    /// Those that are not terminal, and the ended directories that are not listed yet, for which the lister asks.
    var items: [JobItemID: TransferItem] = [:]
    /// How many of `items` are not terminal.
    private(set) var liveItems = 0
    /// Those of them that are deletions of a sync.
    private(set) var syncDeletions: Set<JobItemID> = []
    /// Those that are not terminal, by directory.
    private(set) var children: [JobItemID: Set<JobItemID>] = [:]
    /// The directories that the journal has as still to list.
    var unlisted: Set<JobItemID> = []
    var order = DirectoryOrder()
    /// Only of a batch rename.
    var renames: RenamePlan?
    /// When each item that waits for another attempt may start. Without an entry it need not wait.
    var deadlines: [JobItemID: Duration] = [:]
    /// The furthest byte that the failed attempts of an item got to, until it ends.
    var reached: [JobItemID: UInt64] = [:]
    /// The items that a pause or an interactive item stopped, and not a failure. They go on without a question. Only in
    /// memory: of a job from the journal nobody knows why its items stopped.
    var stoppedInOrder: Set<JobItemID> = []
    /// Under the policy `resume`: which item may have written to a final name last, if one has. Nil if that is not known,
    /// because the job is from the journal.
    var writers: [ClaimKey: JobItemID]? = [:]
    var ready = ReadyItems()
    /// How many of `items` are `pending`, without the deletions of a sync: the lister must not wait for those, because
    /// they wait for it.
    var pendingItems = 0
    /// The items that wait for a decision of the user.
    private(set) var openConflicts: [ConflictKind: Set<JobItemID>] = [:]
    /// How many pending items are below each directory that waits for a decision. They cannot start.
    private var held: [JobItemID: Int] = [:]
    /// The sum of `held`.
    private(set) var heldItems = 0
    /// What became of the children of the directories that have not ended.
    private var outcomes: [JobItemID: ChildOutcome] = [:]
    /// By the directory they are in; nil is for the top level. Only where a collision was asked about.
    var siblingNames: [JobItemID?: SiblingNames] = [:]
    /// The items that have not ended and whose `step` is `madeFolder`, by that folder. Not by its `ClaimKey`, which
    /// takes two names for one where a server may tell them apart: then the other folder can have been there before.
    private(set) var madeFolders: [Location: Set<JobItemID>] = [:]
    /// What each item has in `TransferQueue.claims`.
    var claimed: [JobItemID: [ClaimKey]] = [:]
    /// Nil if the items were submitted with the job.
    let expansion: Expansion?
    /// Those that the expansion uses.
    let fileSystems: Set<FileSystemID>
    /// Set until the task has returned.
    var lister: Task<Void, Never>?
    /// The lister has ended because one of `fileSystems` is not connected.
    var listerWaits = false
    /// How often the lister has failed since it last saved something.
    var listerAttempts = 0
    /// When the lister may ask again after a failure, also if it was stopped meanwhile.
    var listerDeadline: Duration?
    /// An earlier queue has asked the open questions. The journal does not have their entries.
    var hasLostQuestions = false
    /// Of all items that have ended, and of the error of the lister if no item has it.
    var tally = OutcomeTally()
    /// Those whose task has not returned yet, in the order in which they started.
    var runs: [Run] = []
    /// Any of the tasks that touch files or save something, as long as there is one.
    var task: Task<Void, Never>? { runs.first?.task ?? lister ?? cleanUp ?? markerSweep }
    /// Cancelled items that can have left partial data at their destination. It stays claimed, but for those that an
    /// earlier queue has cancelled.
    var leftovers: [JobItemID: TransferItem] = [:]
    /// Another run than those of this record can have been stopped with its engine, and have left a marker folder.
    var isFromJournal: Bool { writers == nil }
    /// The job had ended before this queue began, and is here only for its `leftovers`.
    var isOfEarlierQueue = false
    /// The one of `leftovers` that `cleanUp` is at.
    var beingCleanedUp: TransferItem?
    /// Set until the task has returned.
    var cleanUp: Task<Void, Never>?
    /// Removes the marker of the lister. Set until the task has returned.
    var markerSweep: Task<Void, Never>?
    /// The job had ended, and goes from the journal once `leftovers`, its failed items, are cleaned up.
    var isBeingRemoved = false
    /// For the events of the job.
    var progress: ReportedProgress

    init(_ job: TransferJob, expansion: Expansion?) {
        self.job = job
        progress = ReportedProgress(job.job)
        self.expansion = expansion
        fileSystems = Expansion.fileSystems(of: job)
    }

    /// A job that had ended, for the clean-up of `items`.
    convenience init(_ job: TransferJob, owing items: [TransferItem]) {
        self.init(job, expansion: nil)
        for item in items { leftovers[item.item.id] = item }
    }

    /// Nil also if the directory of the item has ended.
    func liveParent(of item: TransferItem) -> TransferItem? {
        item.parentItemID.flatMap { items[$0] }.flatMap { $0.item.state.isTerminal ? nil : $0 }
    }

    /// Everything of a sync but its deletions has ended, in whatever way, and nothing more can be found.
    fileprivate var mayDelete: Bool {
        job.job.counters.expansionComplete && liveItems == syncDeletions.count
    }

    /// Whether `item`, which is pending, has to wait for no other item.
    func mayStart(_ item: TransferItem) -> Bool {
        item.mayStart(under: liveParent(of: item)) && (mayDelete || !item.isSyncDeletion)
            && renames?.mayStart(item, among: items) != false
    }

    /// Counts an item that is new in `items`, or that comes back.
    fileprivate func add(_ item: TransferItem) {
        order.add([item])
        // One that is refused at once is never listed.
        guard !item.item.state.isTerminal else { return }
        if item.isExpanded { unlisted.insert(item.item.id) }
        liveItems += 1
        if item.isSyncDeletion { syncDeletions.insert(item.item.id) }
        if let parent = item.parentItemID { children[parent, default: []].insert(item.item.id) }
    }

    /// A directory that was no expanded one has become one, and is still to list.
    fileprivate func reopen(_ directory: JobItemID) {
        order.reopen(directory)
        unlisted.insert(directory)
    }

    /// `item` has become terminal. If it is a directory that failed, its children are still to be ended.
    fileprivate func end(_ item: TransferItem) {
        order.ended(item)
        outcomes[item.item.id] = nil
        siblingNames[item.item.id] = nil
        deadlines[item.item.id] = nil
        reached[item.item.id] = nil
        stoppedInOrder.remove(item.item.id)
        if job.job.spec.conflictPolicy == .resume, item.item.kind != .directory,
            [.done, .failed].contains(item.item.state), let target = item.target
        {
            writers?[ClaimKey(target)] = item.item.id
        }
        if item.item.kind == .directory, let folder = item.target {
            madeFolders[folder]?.remove(item.item.id)
            if madeFolders[folder]?.isEmpty == true { madeFolders[folder] = nil }
        }
        liveItems -= 1
        syncDeletions.remove(item.item.id)
        if let parent = item.parentItemID {
            children[parent]?.remove(item.item.id)
            if children[parent]?.isEmpty == true { children[parent] = nil }
        }
    }

    fileprivate func noteFolder(of item: TransferItem) {
        guard item.step == .madeFolder, let folder = item.target else { return }
        madeFolders[folder, default: []].insert(item.item.id)
    }

    // MARK: Conflicts

    fileprivate func openConflict(of item: TransferItem) {
        if let kind = item.item.conflict?.kind { openConflicts[kind, default: []].insert(item.item.id) }
    }

    /// `item` as it was while it waited.
    fileprivate func closeConflict(of item: TransferItem) {
        if let kind = item.item.conflict?.kind { openConflicts[kind]?.remove(item.item.id) }
        heldItems -= held.removeValue(forKey: item.item.id) ?? 0
    }

    fileprivate func holdDescendants(of id: JobItemID) {
        guard held[id] == nil, children[id] != nil else { return }
        var count = 0
        var rest = [id]
        while let next = rest.popLast() {
            for child in children[next] ?? [] {
                if items[child]?.item.state == .pending { count += 1 }
                rest.append(child)
            }
        }
        held[id] = count
        heldItems += count
    }

    // MARK: Children

    /// A failure counts for more.
    private enum ChildOutcome: Comparable { case skipped, failed }

    /// `item` is terminal, and new or still to be ended.
    fileprivate func noteOutcome(of item: TransferItem) {
        guard let parent = item.parentItemID, items[parent]?.item.state.isTerminal == false else { return }
        let own: ChildOutcome? =
            switch item.item.state {
            case .skipped: .skipped
            case .failed: .failed
            default: nil
            }
        // A directory hands on what became of its own children: it stayed for the same reason.
        outcomes[parent] = [own, outcomes[item.item.id], outcomes[parent]].compactMap(\.self).max()
    }

    /// Works out anew what became of the children, after some have come back. `unfinished` are the directories of all
    /// items that are skipped or failed now, `parent` is asked for that of a directory that has ended.
    func renewOutcomes(
        of unfinished: [(parent: JobItemID?, hasFailed: Bool)], parent: (JobItemID) throws -> JobItemID?
    ) rethrows {
        outcomes = [:]
        for item in unfinished {
            var next = item.parent
            while let directory = next, items[directory]?.item.state.isTerminal != false {
                next = try parent(directory)
            }
            guard let directory = next else { continue }
            outcomes[directory] = max(outcomes[directory] ?? .skipped, item.hasFailed ? .failed : .skipped)
        }
    }

    /// Some children of the directory, or of those below it, were skipped and none has failed.
    func hasSkippedChildren(_ directory: JobItemID) -> Bool {
        outcomes[directory] == .skipped
    }

    func hasFailedChildren(_ directory: JobItemID) -> Bool {
        outcomes[directory] == .failed
    }
}

/// Changes to one job that are saved together. They are made to copies.
struct JobChange {
    var job: TransferJob
    private(set) var items: [JobItemID: TransferItem] = [:]
    /// Directories that the lister does not know yet.
    private(set) var discovered: [PendingDirectory] = []
    /// The lister has something to do again.
    private(set) var reopensExpansion = false
    /// When the items that wait for another attempt may start, and how far they got.
    private(set) var failedAttempts: [JobItemID: (deadline: Duration?, reached: UInt64)] = [:]
    /// The items that had ended and that it brings back, removes or corrects, as they were.
    private(set) var formerItems: [JobItem] = []
    private(set) var removed: [JobItemID] = []
    /// The questions for the user. `remaining` is still to be counted.
    var raised: [Conflict] = []
    let record: ActiveJob
    /// How many live items this change ends, less those that it brings back.
    private var ended = 0

    init(of record: ActiveJob) {
        self.record = record
        job = record.job
    }

    var sortedItems: [TransferItem] { items.values.sorted { $0.item.id < $1.item.id } }

    /// The lister gives up with it in this change, and no item has it.
    var expansionError: VFSError? {
        guard let failure = job.expansionFailure, failure != record.job.expansionFailure else { return nil }
        return failure.isOnItem ? nil : failure.error
    }

    /// Nil if the item has ended.
    func liveItem(_ id: JobItemID) -> TransferItem? {
        guard let item = items[id] ?? record.items[id], !item.item.state.isTerminal else { return nil }
        return item
    }

    /// Does nothing if the item has ended.
    mutating func update(_ id: JobItemID, _ change: (inout JobItem) -> Void) throws(TransitionError) {
        guard var item = liveItem(id) else { return }
        try job.update(&item) {
            change(&$0)
            // What is removed or renamed streams nothing: all of it is done when the item is.
            if $0.state == .done, $0.action != .copy { $0.bytesDone = $0.size }
        }
        items[id] = item
        if item.item.state.isTerminal { ended += 1 }
    }

    /// Does nothing if the item has ended.
    mutating func save(_ details: ItemDetails, of id: JobItemID) {
        guard var item = liveItem(id) else { return }
        item.apply(details)
        items[id] = item
    }

    /// Does nothing if the item has ended.
    mutating func note(isInterrupted: Bool, _ id: JobItemID) {
        guard var item = liveItem(id), item.wasInterrupted != isInterrupted else { return }
        item.wasInterrupted = isInterrupted
        items[id] = item
    }

    /// The item of `run` that is being performed is about to be ended from outside, and its performer stopped.
    mutating func interrupt(_ run: Run) {
        guard let id = run.current, run.results[id] == nil else { return }
        note(isInterrupted: true, id)
    }

    /// Makes copy and remove of the rename of a directory, and leaves its content to the lister. Does nothing if the
    /// item has ended.
    mutating func copyInstead(_ id: JobItemID) throws(TransitionError) {
        try update(id) { $0.action = .copy }
        guard var item = liveItem(id), let source = item.item.source else { return }
        item.removeSourceAfter = true
        items[id] = item
        reopenExpansion()
        discovered.append(PendingDirectory(itemID: id, source: source, depth: 0))
    }

    /// Leaves the content of a folder of a sync to the lister, now that its performer has compared it. From now on it is
    /// copied like any other folder, and its source stays. Does nothing if the item has ended.
    mutating func handOver(_ id: JobItemID) {
        guard var item = liveItem(id), let source = item.item.source else { return }
        item.expectation = nil
        items[id] = item
        reopenExpansion()
        discovered.append(PendingDirectory(itemID: id, source: source, depth: 0))
    }

    /// The lister has something to do again.
    mutating func reopenExpansion() {
        job.reopenExpansion()
        reopensExpansion = true
    }

    /// Another attempt of an item has failed. Does nothing if the item has ended.
    mutating func count(_ attempt: Run.FailedAttempt, of id: JobItemID) {
        guard var item = liveItem(id) else { return }
        item.attempts = attempt.number
        items[id] = item
        failedAttempts[id] = (attempt.deadline, attempt.reached)
    }

    /// Brings a failed item back. A directory is listed again, because its listing can be what failed or what was left
    /// out; the children that are recorded are not added twice. `depth` is how many directories the item is in.
    mutating func retry(_ failed: TransferItem, depth: Int) throws(TransitionError) {
        var item = failed
        try job.retry(&item)
        items[item.item.id] = item
        formerItems.append(failed.item)
        ended -= 1
        guard item.isExpanded, let source = item.item.source else { return }
        reopenExpansion()
        guard !record.unlisted.contains(item.item.id) else { return }
        discovered.append(PendingDirectory(itemID: item.item.id, source: source, depth: depth))
    }

    /// See `takeBackCycles`. `done` has ended before, or in this change.
    mutating func takeBackDone(_ done: TransferItem) {
        var item = done
        job.correct(&item, to: .cancelled)
        // What ended in this change is not in the tally yet.
        if items.updateValue(item, forKey: item.item.id) == nil { formerItems.append(done.item) }
    }

    /// The lister looks at the source of a failed top-level item again and makes a new item of it.
    mutating func lookAgain(at failed: TransferItem) {
        job.remove(failed)
        formerItems.append(failed.item)
        removed.append(failed.item.id)
        reopenExpansion()
    }

    /// Fails an item, and with it everything below it. Does nothing if the item has ended.
    mutating func fail(_ id: JobItemID, with error: VFSError?) throws {
        guard var item = liveItem(id) else { return }
        try job.fail(&item, with: error)
        items[id] = item
        ended += 1
        try failChildren(of: id, with: error)
    }

    mutating func failChildren(of id: JobItemID, with error: VFSError?) throws {
        for child in record.children[id] ?? [] {
            // A batch saves what it has done only when it ends.
            let result = record.runs.lazy.compactMap { $0.results[child] }.first
            if let result, result.state.isTerminal {
                try settle(child, result, isConnected: true)
            } else {
                if let run = record.runs.first(where: { $0.current == child }) { interrupt(run) }
                try fail(child, with: error)
            }
        }
    }

    /// `ActiveJob.tally` as it is after this change.
    var tally: OutcomeTally {
        var tally = record.tally
        for item in formerItems { tally.remove(item) }
        for item in sortedItems { tally.add(item.item) }
        if let expansionError { tally.addExpansionError(expansionError) }
        return tally
    }

    /// transfers.md section 2.4.
    fileprivate mutating func endJobIfDone(at date: Date) throws(TransitionError) {
        let state = job.job.state
        let counters = job.job.counters
        guard state == .queued || state == .running, counters.expansionComplete, record.liveItems == ended,
            record.runs.isEmpty
        else { return }
        if state == .queued { try job.move(to: .running, at: date) }
        let hasFailure = counters.itemsFailed > 0 || job.expansionFailure != nil
        try job.move(
            to: !hasFailure ? .completed : counters.itemsDone == 0 ? .failed : .completedWithErrors, at: date,
            summary: tally.summary)
    }
}

extension VFSError {
    /// Says nothing about the file: a stop, or an error of the connection.
    package var isInterruption: Bool { isRetryable || concernsConnection }

    /// While a file system is not connected, such an error says nothing about the item or the directory.
    var canMeanLostConnection: Bool { isInterruption && self != .cancelled }
}

extension TransferItem {
    fileprivate init(_ planned: PlannedItem, id: JobItemID, of job: JobID) {
        self.init(
            item: JobItem(
                id: id, jobID: job, kind: planned.kind, action: planned.action, source: planned.source,
                destination: planned.destination, size: planned.size, bytesDone: 0,
                state: planned.skipReason == nil ? .pending : .skipped, lastError: nil, conflict: nil,
                resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
                warnings: [planned.skipReason].compactMap(\.self), previousAttributes: nil),
            expectation: planned.skipReason == nil ? planned.expectation : nil)
    }
}
