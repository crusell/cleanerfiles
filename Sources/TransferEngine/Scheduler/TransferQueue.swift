import Diagnostics
import EngineProtocol
import Foundation
import VFS

/// An item of an operation that is not expanded, as its submitter knows it.
package struct PlannedItem: Sendable {
    package var kind: JobItem.Kind
    package var action: JobItem.Action
    package var source: Location?
    package var destination: Location?
    package var size: UInt64

    package init(
        kind: JobItem.Kind, action: JobItem.Action, source: Location? = nil, destination: Location? = nil,
        size: UInt64 = 0
    ) {
        self.kind = kind
        self.action = action
        self.source = source
        self.destination = destination
        self.size = size
    }
}

/// Owns the journal and runs the jobs (transfers.md sections 2 to 5).
///
/// Every change goes to the journal first and then to memory. If the journal refuses a change, or a change breaks the
/// state machine, the queue halts: it stops what runs, starts nothing more, and answers every command with the error.
package actor TransferQueue: ExpansionOwner {
    package let journal: Journal

    let sessions: any SessionProvider
    let clock: EngineClock
    let perform: PerformItem
    let speedLimit: SpeedLimit
    private let onJobChange: @Sendable (Job) -> Void
    private let log = Log(.transferEngine)

    var active: [JobID: ActiveJob] = [:]
    /// Those whose task has not returned yet.
    var runs: [Run.ID: Run] = [:]
    var lastRunID = 0
    var runOfItem: [JobItemID: Run.ID] = [:]
    var ledger: SlotLedger
    /// The items that write to a destination, over all jobs.
    var claims: [Location: Claim] = [:]
    /// Nil until the first job is submitted.
    private var lastPosition: Int?
    /// What halted the queue.
    private(set) var haltError: (any Error)?

    /// `onJobChange` is called on the actor after each saved change of a job's state, but not for a new job.
    package init(
        journal: sending Journal, sessions: any SessionProvider, settings: EngineSettings, clock: EngineClock,
        perform: @escaping PerformItem, onJobChange: @escaping @Sendable (Job) -> Void = { _ in }
    ) {
        self.journal = journal
        self.sessions = sessions
        self.clock = clock
        self.perform = perform
        self.onJobChange = onJobChange
        speedLimit = SpeedLimit(bytesPerSecond: settings.speedLimit, clock: clock)
        ledger = SlotLedger(runningItems: settings.runningItems)
    }

    // MARK: Commands

    /// Puts a job at the end of the queue. `items` is for an operation that is not expanded; expansion is then
    /// complete at once. If it throws, nothing has changed. A halt after the job was saved does not throw: the journal
    /// has the job, and the next command throws.
    @discardableResult
    package func submit(
        _ spec: JobSpec, id: JobID = UUID(), groupID: UUID? = nil, items planned: [PlannedItem]? = nil
    ) throws -> JobID {
        if let haltError { throw haltError }
        let last = try lastPosition ?? journal.jobs().map(\.job.queuePosition).max() ?? 0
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
            try journal.save(change.job, items: change.sortedItems, listed: listed)
        } catch {
            halt(error)
            return false
        }
        let before = record.job.job.state
        takeOver(change.job, change.sortedItems, listed: listed, by: record)
        if change.job.job.state != before { onJobChange(change.job.job) }
        dropIfEnded(record)
        return true
    }

    /// Brings memory up to date with what the journal holds now. `items` are in the order of their ids.
    private func takeOver(
        _ job: TransferJob, _ items: [TransferItem], listed: JobItemID?, by record: ActiveJob
    ) {
        record.job = job
        var pending = record.expansion?.pendingItems ?? 0
        var affected: [JobItemID] = []
        for item in items {
            let id = item.item.id
            let before = record.items.updateValue(item, forKey: id)
            if let before {
                if before.item.state == item.item.state { continue }
                record.ready.remove(id, in: Lane(before))
                if before.item.state == .pending { pending -= 1 }
            } else {
                record.add(item)
            }
            if item.item.state == .pending { pending += 1 }
            affected.append(id)
            if item.item.state == .awaitingChildren { affected += record.children[id] ?? [] }
            if item.item.state.isTerminal {
                if before != nil {
                    record.end(item)
                    if let run = runOfItem[id].flatMap({ runs[$0] }) { stop(run) }
                    if let parent = item.parentItemID { affected.append(parent) }
                }
                if !record.unlisted.contains(id) { record.items[id] = nil }
                releaseClaim(of: item, in: record)
            }
        }
        if let listed {
            record.order.listed(listed)
            record.unlisted.remove(listed)
            if record.items[listed]?.item.state.isTerminal == true { record.items[listed] = nil }
            affected.append(listed)
        }
        if let expansion = record.expansion, expansion.pendingItems != pending { expansion.pendingItems = pending }
        for id in affected { offer(id, of: record) }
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
        if record.job.job.state.isTerminal, record.runs.isEmpty, record.lister == nil {
            active[record.job.job.id] = nil
        }
    }

    func halt(_ error: any Error) {
        guard haltError == nil else { return }
        haltError = error
        let isOwn = error is TransitionError || error is JournalError || error is DatabaseError
        log.error("The transfer queue has halted: \(.public(isOwn ? "\(error)" : Self.typeName(of: error)))")
        for run in runs.values { stop(run) }
        for record in active.values { record.lister?.cancel() }
    }

    /// The text of an unknown error can come from a server.
    static func typeName(of error: any Error) -> String { String(reflecting: type(of: error)) }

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

    package func expansionSaved(_ job: TransferJob, items: [TransferItem], listed: JobItemID?) {
        guard let record = active[job.job.id] else { preconditionFailure("The lister has outlived its job") }
        takeOver(job, items, listed: listed, by: record)
        commit(record) { change in
            for item in items where item.isExpanded {
                if item.item.state == .failed {
                    try change.failChildren(of: item.item.id, with: item.item.lastError)
                } else if item.item.state == .pending, item.item.action == .delete {
                    // Has nothing to do before its children, and must not count as pending (transfers.md section 3).
                    try change.update(item.item.id) { $0.state = .running }
                    try change.update(item.item.id) { $0.state = .awaitingChildren }
                }
            }
        }
        schedule()
    }

    /// Does nothing if there is nothing to list now. While the task of a stopped lister has not returned, the next one
    /// starts when it does.
    func startLister(of record: ActiveJob) {
        let job = record.job.job
        guard haltError == nil, record.lister == nil, !record.listerWaits, let expansion = record.expansion,
            job.state != .paused, !job.state.isTerminal, !job.counters.expansionComplete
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
    /// lister has to wait for a connection.
    private func list(_ expansion: Expansion, of record: ActiveJob) async {
        while true {
            do {
                return try await expansion.run(on: self)
            } catch {
                if Task.isCancelled || record.job.job.state.isTerminal { return }
                if error is TransitionError || error is JournalError || error is DatabaseError {
                    return halt(error)
                }
                let known = error as? VFSError
                guard error is CancellationError || known?.isRetryable == true || known?.concernsConnection == true
                else { return failExpansion(of: record, with: error) }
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
        let error = Self.recorded(error)
        record.expansionFailed = true
        for directory in record.unlisted.sorted() {
            commit(record, listed: directory) { try $0.fail(directory, with: error) }
        }
        commit(record) { $0.job.finishExpansion() }
        schedule()
    }

    /// The error as an item keeps it.
    static func recorded(_ error: any Error) -> VFSError {
        if error is CancellationError { return .cancelled }
        return error as? VFSError ?? .other(domain: typeName(of: error), code: 0, message: "")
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
    /// Those whose task has not returned yet.
    var runs: [Run.ID: Run] = [:]

    init(_ job: TransferJob, expansion: Expansion?) {
        self.job = job
        self.expansion = expansion
        fileSystems = job.job.spec.operation.expandedFileSystems
    }

    /// Counts an item that is new in `items`.
    fileprivate func add(_ item: TransferItem) {
        order.add([item])
        if item.isExpanded { unlisted.insert(item.item.id) }
        guard !item.item.state.isTerminal else { return }
        liveItems += 1
        if let parent = item.parentItemID { children[parent, default: []].insert(item.item.id) }
    }

    /// `item` has become terminal. If it is a directory that failed, its children are still to be ended.
    fileprivate func end(_ item: TransferItem) {
        order.ended(item)
        liveItems -= 1
        if let parent = item.parentItemID {
            children[parent]?.remove(item.item.id)
            if children[parent]?.isEmpty == true { children[parent] = nil }
        }
    }
}

/// Changes to one job that are saved together. They are made to copies.
struct JobChange {
    var job: TransferJob
    private(set) var items: [JobItemID: TransferItem] = [:]
    private let record: ActiveJob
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

    /// Fails an item, and with it everything below it. Does nothing if the item has ended.
    mutating func fail(_ id: JobItemID, with error: VFSError?) throws(TransitionError) {
        guard let item = liveItem(id) else { return }
        // Such as `paused`: each state that does not lead to `failed` leads to `pending`.
        if !item.item.state.nextStates.contains(.failed) { try update(id) { $0.state = .pending } }
        try update(id) {
            $0.state = .failed
            $0.lastError = error
        }
        try failChildren(of: id, with: error)
    }

    mutating func failChildren(of id: JobItemID, with error: VFSError?) throws(TransitionError) {
        for child in record.children[id] ?? [] {
            // A batch saves what it has done only when it ends.
            let result = record.runs.values.lazy.compactMap { $0.results[child] }.first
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

extension JobSpec.Operation {
    fileprivate var expandedFileSystems: Set<FileSystemID> {
        switch self {
        case .copy(let sources, let directory), .move(let sources, let directory):
            Set(sources.map(\.location.fileSystem) + [directory.fileSystem])
        case .delete(let targets), .trash(let targets): Set(targets.map(\.fileSystem))
        case .renameBatch, .makeDirectory, .createFile, .createSymlink, .setAttributes, .syncExecution,
            .fetchToCache, .uploadEditedFile:
            []
        }
    }
}

extension VFSError {
    /// While a file system is not connected, such an error says nothing about the item or the directory.
    var canMeanLostConnection: Bool { (isRetryable || concernsConnection) && self != .cancelled }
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
