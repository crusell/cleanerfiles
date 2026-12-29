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
    let speedLimit: SpeedLimit
    /// The setting. A fetch to the cache does not ask it.
    var quarantinesDownloads: Bool
    private let onJobChange: @Sendable (Job) -> Void
    private let onConflict: @Sendable (Conflict) -> Void
    let log = Log(.transferEngine)

    var active: [JobID: ActiveJob] = [:]
    var lastRunID = 0
    var runOfItem: [JobItemID: Run] = [:]
    var ledger: SlotLedger
    /// The items that write to a destination, over all jobs.
    var claims: [ClaimKey: Claim] = [:]
    /// Nil until the first job is submitted.
    private var lastPosition: Int?
    /// What halted the queue.
    private(set) var haltError: (any Error)?

    /// Those whose task has not returned yet.
    var runs: [Run] { active.values.flatMap(\.runs) }

    /// `onJobChange` is called on the actor after each saved change of a job's state, but not for a new job.
    /// `onConflict` is called on the actor when the journal has an item that waits for a decision of the user.
    package init(
        journal: sending Journal, sessions: any SessionProvider, settings: EngineSettings, clock: EngineClock,
        performer: any ItemPerformer, onJobChange: @escaping @Sendable (Job) -> Void = { _ in },
        onConflict: @escaping @Sendable (Conflict) -> Void = { _ in }
    ) {
        self.journal = journal
        self.sessions = sessions
        self.clock = clock
        self.performer = performer
        self.onJobChange = onJobChange
        self.onConflict = onConflict
        speedLimit = SpeedLimit(bytesPerSecond: settings.speedLimit, clock: clock)
        ledger = SlotLedger(runningItems: settings.runningItems)
        quarantinesDownloads = settings.quarantinesDownloads
    }

    // MARK: Commands

    /// Puts a job at the end of the queue. `items` is for an operation that is not expanded; expansion is then
    /// complete at once. An operation on single entries makes its own. If this throws, nothing has changed. A halt
    /// after the job was saved does not throw: the journal has the job, and the next command throws.
    @discardableResult
    package func submit(
        _ spec: JobSpec, id: JobID = UUID(), groupID: UUID? = nil, items planned: [PlannedItem]? = nil
    ) throws -> JobID {
        if let haltError { throw haltError }
        let planned = try planned ?? spec.operation.plannedItems
        let last = try lastPosition ?? journal.lastQueuePosition() ?? 0
        var job = TransferJob(
            id: id, spec: spec, queuePosition: last + 1, groupID: groupID, createdAt: clock.date())
        var items: [TransferItem] = []
        if let planned {
            items = planned.map { TransferItem($0, id: journal.makeItemID(), of: id) }
            // It would wait for ever for a listing.
            if items.contains(where: \.isExpanded) { throw VFSError.unsupported(operation: "submit") }
            for item in items { job.add(item) }
            job.finishExpansion()
        }
        try journal.add(job, items: items)

        lastPosition = last + 1
        let expansion =
            planned == nil
            ? Expansion(job: id, fileSystem: { [sessions] in try await sessions.browseSession($0) }) : nil
        let record = ActiveJob(job, expansion: expansion)
        active[id] = record
        takeOver(job, items, listed: nil, by: record)
        // Ends a job without items.
        commit(record) { _ in }
        startLister(of: record)
        schedule()
        return id
    }

    /// Every job in the journal, in queue order. Works also when the queue has halted.
    package func jobs() throws -> [Job] {
        try journal.jobs().map(\.job)
    }

    // MARK: Changing

    /// Makes every change of a job after `submit`: the journal first, then memory. Ends the job if this was the last
    /// thing to do. False if the queue has halted; the change is then not made.
    @discardableResult
    func commit(
        _ record: ActiveJob, listed: JobItemID? = nil, _ body: (inout JobChange) throws -> Void
    ) -> Bool {
        guard haltError == nil else { return false }
        var change = JobChange(of: record)
        do {
            try body(&change)
            try change.endJobIfDone(at: clock.date())
            if change.items.isEmpty, listed == nil, change.job == record.job { return true }
            try journal.save(change.job, items: change.sortedItems, listed: listed, discovered: change.discovered)
        } catch {
            halt(error)
            return false
        }
        let before = record.job.job.state
        for directory in change.discovered { record.reopen(directory.itemID) }
        let isAnswered = takeOver(change.job, change.sortedItems, listed: listed, by: record)
        if isAnswered || !change.discovered.isEmpty {
            // The lister has something to do again, whatever else waits for the user.
            record.expansion?.waitsForDecision = false
            startLister(of: record)
        }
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
    private func takeOver(
        _ job: TransferJob, _ items: [TransferItem], listed: JobItemID?, by record: ActiveJob
    ) -> Bool {
        record.job = job
        var affected: [JobItemID] = []
        var isAnswered = false
        for item in items {
            let id = item.item.id
            let before = record.items.updateValue(item, forKey: id)
            if let before {
                if before.item.state == item.item.state { continue }
                record.ready.remove(id, in: Lane(before))
                if before.item.state == .pending { record.pendingItems -= 1 }
                if before.item.state == .needsDecision {
                    record.closeConflict(of: before)
                    isAnswered = true
                }
            } else {
                record.add(item)
            }
            if item.item.state == .pending { record.pendingItems += 1 }
            if item.item.state == .needsDecision { record.openConflict(of: item) }
            if item.item.state == .awaitingChildren { record.noteFolder(of: item) }
            affected.append(id)
            if item.item.state == .awaitingChildren { affected += record.children[id] ?? [] }
            if item.item.state.isTerminal {
                record.noteOutcome(of: item)
                if before != nil {
                    record.end(item)
                    if let run = runOfItem[id] { stop(run) }
                    if let parent = item.parentItemID { affected.append(parent) }
                }
                if !record.unlisted.contains(id) { record.items[id] = nil }
                if item.item.state == .cancelled, mayLeavePartialData(item) { record.leftovers[id] = item }
                releaseClaim(of: id, in: record)
            }
        }
        if let listed {
            record.order.listed(listed)
            record.unlisted.remove(listed)
            if record.items[listed]?.item.state.isTerminal == true { record.items[listed] = nil }
            affected.append(listed)
        }
        // Nothing joins below a folder that waits for a decision, so its descendants are counted once.
        for item in items where item.item.state == .needsDecision { record.holdDescendants(of: item.item.id) }
        let startable = record.pendingItems - record.heldItems
        if let expansion = record.expansion, expansion.pendingItems != startable { expansion.pendingItems = startable }
        for id in affected { offer(id, of: record) }
        return isAnswered
    }

    /// Makes the item ready if only a slot, a connection or its destination can still keep it waiting.
    func offer(_ id: JobItemID, of record: ActiveJob) {
        guard runOfItem[id] == nil, let item = record.items[id] else { return }
        let isReady =
            switch item.item.state {
            case .pending: item.mayStart(under: item.parentItemID.flatMap { record.items[$0] })
            case .awaitingChildren: record.order.mayFinish(id)
            case .running, .needsDecision, .verifying, .paused, .waitingForConnection, .retryWait, .done, .skipped,
                .failed, .cancelled:
                false
            }
        if isReady { record.ready.insert(item) }
    }

    /// The journal keeps the job.
    func dropIfEnded(_ record: ActiveJob) {
        if record.job.job.state.isTerminal, record.runs.isEmpty, record.lister == nil, record.leftovers.isEmpty,
            record.cleanUp == nil
        {
            active[record.job.job.id] = nil
        }
    }

    func halt(_ error: any Error) {
        guard haltError == nil else { return }
        haltError = error
        let text = Self.isOwn(error) ? "\(error)" : Self.typeName(of: error)
        log.error("The transfer queue has halted: \(.public(text))")
        for run in runs { stop(run) }
        for record in active.values { record.lister?.cancel() }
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
        takeOver(job, items, listed: listed, by: record)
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
        guard haltError == nil, record.lister == nil, !record.listerWaits, let expansion = record.expansion,
            !expansion.waitsForDecision, job.state != .paused, !job.state.isTerminal, !job.counters.expansionComplete
        else { return }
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
            }
            do { try await clock.sleep(.seconds(1)) } catch { return }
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
        record.expansionFailed = true
        for directory in record.unlisted.sorted() {
            commit(record, listed: directory) { try $0.fail(directory, with: error) }
        }
        commit(record) { $0.job.finishExpansion() }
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
    /// Those that are not terminal, by directory.
    private(set) var children: [JobItemID: Set<JobItemID>] = [:]
    /// The directories that the journal has as still to list.
    var unlisted: Set<JobItemID> = []
    var order = DirectoryOrder()
    var ready = ReadyItems()
    /// How many of `items` are `pending`.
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
    /// Sources or directories are missing from the items, so the job must not end as completed.
    var expansionFailed = false
    /// Those whose task has not returned yet, in the order in which they started.
    var runs: [Run] = []
    /// Cancelled items that can have left partial data at their destination, which stays claimed.
    var leftovers: [JobItemID: TransferItem] = [:]
    /// Set until the task has returned.
    var cleanUp: Task<Void, Never>?

    init(_ job: TransferJob, expansion: Expansion?) {
        self.job = job
        self.expansion = expansion
        fileSystems = Expansion.fileSystems(of: job.job.spec.operation)
    }

    /// Counts an item that is new in `items`.
    fileprivate func add(_ item: TransferItem) {
        order.add([item])
        // One that is refused at once is never listed.
        guard !item.item.state.isTerminal else { return }
        if item.isExpanded { unlisted.insert(item.item.id) }
        liveItems += 1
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
        if item.item.kind == .directory, let folder = item.target {
            madeFolders[folder]?.remove(item.item.id)
            if madeFolders[folder]?.isEmpty == true { madeFolders[folder] = nil }
        }
        liveItems -= 1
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
    /// The questions for the user. `remaining` is still to be counted.
    var raised: [Conflict] = []
    let record: ActiveJob
    /// How many live items this change ends.
    private var ended = 0

    init(of record: ActiveJob) {
        self.record = record
        job = record.job
    }

    var sortedItems: [TransferItem] { items.values.sorted { $0.item.id < $1.item.id } }

    /// Nil if the item has ended.
    func liveItem(_ id: JobItemID) -> TransferItem? {
        guard let item = items[id] ?? record.items[id], !item.item.state.isTerminal else { return nil }
        return item
    }

    /// Does nothing if the item has ended.
    mutating func update(_ id: JobItemID, _ change: (inout JobItem) -> Void) throws(TransitionError) {
        guard var item = liveItem(id) else { return }
        try job.update(&item, change)
        items[id] = item
        if item.item.state.isTerminal { ended += 1 }
    }

    /// Does nothing if the item has ended.
    mutating func save(_ details: ItemDetails, of id: JobItemID) {
        guard var item = liveItem(id) else { return }
        item.apply(details)
        items[id] = item
    }

    /// Makes copy and remove of the rename of a directory, and leaves its content to the lister. Does nothing if the
    /// item has ended.
    mutating func copyInstead(_ id: JobItemID) throws(TransitionError) {
        try update(id) { $0.action = .copy }
        guard var item = liveItem(id), let source = item.item.source else { return }
        item.removeSourceAfter = true
        items[id] = item
        job.reopenExpansion()
        discovered.append(PendingDirectory(itemID: id, source: source, depth: 0))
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
                try fail(child, with: error)
            }
        }
    }

    /// transfers.md section 2.4.
    fileprivate mutating func endJobIfDone(at date: Date) throws(TransitionError) {
        let state = job.job.state
        let counters = job.job.counters
        guard state == .queued || state == .running, counters.expansionComplete, record.liveItems == ended,
            record.runs.isEmpty
        else { return }
        if state == .queued { try job.move(to: .running, at: date) }
        let hasFailure = counters.itemsFailed > 0 || record.expansionFailed
        try job.move(
            to: !hasFailure ? .completed : counters.itemsDone == 0 ? .failed : .completedWithErrors, at: date)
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
                destination: planned.destination, size: planned.size, bytesDone: 0, state: .pending, lastError: nil,
                conflict: nil, resultPath: nil, resultSnapshot: nil, wasServerSide: false, verification: .notRun,
                warnings: [], previousAttributes: nil))
    }
}
