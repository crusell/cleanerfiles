import Diagnostics
import EngineProtocol
import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

/// Stands in for the queue actor of M2-T12: it owns the journal, one job and its items, and runs the expansion.
actor ExpansionConsumer: ExpansionOwner {
    enum Mode {
        /// Items stay `pending`; the test changes them.
        case idle
        /// Every item that may start is worked off as soon as it arrives.
        case eager
        /// The same, but only when the lister waits and when expansion is complete.
        case whenListerWaits
    }

    /// One call of `expansionSaved`.
    struct HandOver {
        var job: TransferJob
        var items: [TransferItem]
        var listed: JobItemID?
        /// `pending` items after it, before any of them has started.
        var pending: Int
    }

    let journal: Journal
    private(set) var job: TransferJob
    private(set) var items: [JobItemID: TransferItem] = [:]
    private(set) var handOvers: [HandOver] = []
    /// The items that are `done`, in the order in which they ended.
    private(set) var finished: [TransferItem] = []

    private let expansion: Expansion
    private let mode: Mode
    private let onHandOver: @Sendable (isolated ExpansionConsumer, HandOver) -> Void
    private var order = DirectoryOrder()
    private var waits = 0
    private var hasEnded = false
    private var waiters: [Waiter<Void>] = []
    private var task: Task<Void, any Error>?

    /// Continues the job if the journal in `directory` has it already, in the mode `idle` only. `isKnown` false leaves it out of the journal.
    init(
        journalIn directory: URL, job: TransferJob, isKnown: Bool = true, mode: Mode = .idle,
        log: Log = Log(.transferEngine),
        fileSystem: @escaping @Sendable (FileSystemID) async throws -> any FileSystem,
        onHandOver: @escaping @Sendable (isolated ExpansionConsumer, HandOver) -> Void = { _, _ in }
    ) throws {
        let journal = try Journal(directory: directory, engineBuild: "1")
        if let recorded = try journal.jobs().first(where: { $0.job.id == job.job.id }) {
            self.job = recorded
            for item in try journal.items(of: job.job.id) { items[item.item.id] = item }
        } else {
            self.job = job
            if isKnown { try journal.add(job) }
        }
        self.journal = journal
        self.mode = mode
        self.onHandOver = onHandOver
        expansion = Expansion(
            job: job.job.id, pendingItems: items.values.count { $0.item.state == .pending }, log: log,
            fileSystem: fileSystem)
    }

    /// What `submit` does in the queue: it records a job that the consumer was made for with `isKnown` false.
    func submit(_ job: TransferJob) throws {
        self.job = job
        try journal.add(job)
    }

    // MARK: ExpansionOwner

    func currentJob(_ id: JobID) -> TransferJob { job }

    func currentItem(_ id: JobItemID) -> TransferItem {
        guard let item = items[id] else { preconditionFailure("The lister asked for an item that it never made") }
        return item
    }

    func isUndecided(_ directory: JobItemID) -> Bool {
        var next: JobItemID? = directory
        while let item = next.flatMap({ items[$0] }) {
            if item.item.state == .needsDecision { return true }
            next = item.parentItemID
        }
        return false
    }

    func expansionSaved(_ job: TransferJob, items changed: [TransferItem], listed: JobItemID?) {
        self.job = job
        var pending = expansion.pendingItems
        for item in changed {
            if let before = items.updateValue(item, forKey: item.item.id) {
                if before.item.state == .pending { pending -= 1 }
                if item.item.state.isTerminal, !before.item.state.isTerminal { order.ended(item) }
            } else {
                order.add([item])
            }
            if item.item.state == .pending { pending += 1 }
        }
        if let listed { order.listed(listed) }
        expansion.pendingItems = pending
        let handOver = HandOver(job: job, items: changed, listed: listed, pending: pending)
        handOvers.append(handOver)
        onHandOver(self, handOver)

        switch mode {
        case .idle: break
        case .eager: work(on: changed.map(\.item.id) + [listed].compactMap(\.self))
        case .whenListerWaits: if job.job.counters.expansionComplete { work(on: items.keys.sorted()) }
        }
    }

    // MARK: Running

    func run() async throws {
        hasEnded = false
        // Whoever awaits a wait that does not come must not hang.
        defer {
            hasEnded = true
            resumeWaiters()
        }
        expansion.onWait = {
            self.waits += 1
            if self.mode == .whenListerWaits { self.work(on: self.items.keys.sorted()) }
            self.resumeWaiters()
        }
        defer { expansion.onWait = {} }
        try await expansion.run(on: self)
    }

    /// Runs in a task that `cancel` cancels.
    func start() -> Task<Void, any Error> {
        let task = Task { try await run() }
        self.task = task
        return task
    }

    func cancel() {
        task?.cancel()
    }

    /// Returns when `onWait` has been called `count` times in all, or false if the run ended or
    /// the task was cancelled before that.
    func listerWaits(_ count: Int) async -> Bool {
        while waits < count, !hasEnded, !Task.isCancelled {
            await cancellableWait(cancelled: ()) { waiters.append($0) }
        }
        return waits >= count
    }

    private func resumeWaiters() {
        let resumed = waiters
        waiters = []
        for waiter in resumed { waiter.resume() }
    }

    // MARK: Work on items

    var pendingItems: Int { expansion.pendingItems }

    var waitsForDecision: Bool { expansion.waitsForDecision }

    /// Pretends that items ended or started, without changing them.
    func setPendingItems(_ count: Int) {
        expansion.pendingItems = count
    }

    /// Moves an item through `states`, in the journal too.
    func move(_ id: JobItemID, through states: [JobItem.State]) throws {
        var item = currentItem(id)
        for state in states { try change(&item, to: state) }
        try journal.save(job, items: [item])
    }

    /// Changes what a decision changes: the conflict, the result path or the action.
    func update(_ id: JobItemID, removeSourceAfter: Bool? = nil, _ change: (inout JobItem) -> Void) throws {
        var item = currentItem(id)
        try job.update(&item, change)
        if let removeSourceAfter { item.removeSourceAfter = removeSourceAfter }
        items[id] = item
        try journal.save(job, items: [item])
    }

    /// What the queue does with a directory whose rename became copy and remove: its children are still to be listed.
    func copyInstead(_ id: JobItemID) throws {
        var item = currentItem(id)
        try change(&item, to: .running)
        try job.update(&item) {
            $0.action = .copy
            $0.state = .awaitingChildren
        }
        item.removeSourceAfter = true
        items[id] = item
        order.add([item])
        guard let source = item.item.source else { preconditionFailure("A directory to move has a source") }
        try journal.save(job, items: [item], discovered: [PendingDirectory(itemID: id, source: source, depth: 0)])
    }

    private func change(_ item: inout TransferItem, to state: JobItem.State) throws {
        let before = item.item.state
        try job.update(&item) { $0.state = state }
        items[item.item.id] = item
        if before == .pending { expansion.pendingItems -= 1 }
        if state == .pending { expansion.pendingItems += 1 }
        if state.isTerminal, !before.isTerminal { order.ended(item) }
        if state == .done { finished.append(item) }
    }

    /// Starts those of `ids` that may start, and finishes the directories whose last child that was.
    private func work(on ids: [JobItemID]) {
        do {
            var changed: Set<JobItemID> = []
            for id in ids {
                var item = currentItem(id)
                if item.item.state == .pending, item.mayStart(under: item.parentItemID.map(currentItem)) {
                    try change(&item, to: .running)
                    try change(&item, to: item.isExpanded ? .awaitingChildren : .done)
                    changed.insert(id)
                }
                var next: JobItemID? = item.isExpanded ? id : item.parentItemID
                while let directory = next, items[directory]?.item.state == .awaitingChildren,
                    order.mayFinish(directory)
                {
                    var item = currentItem(directory)
                    try change(&item, to: .done)
                    changed.insert(directory)
                    next = item.parentItemID
                }
            }
            if !changed.isEmpty { try journal.save(job, items: changed.sorted().map(currentItem)) }
        } catch {
            preconditionFailure("The consumer broke its own rules: \(error)")
        }
    }
}

// MARK: - What the suites of the expansion share

let far = FileSystemID.connection(UUID())

func path(_ text: String) throws -> VFSPath { try Location.at(text).path }

func here(_ text: String) throws -> Location { try .at(text) }

func there(_ text: String) throws -> Location { try .at(text, on: far) }

func newJob(_ operation: JobSpec.Operation) -> TransferJob {
    TransferJob(
        id: JobID(), spec: JobSpec(operation: operation), queuePosition: 1, groupID: nil,
        createdAt: Date(timeIntervalSinceReferenceDate: 0))
}

func withJournalDirectory(_ body: (URL) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("expansion-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    try await body(directory)
}

func memory(
    _ nodes: [TreeNode], id: FileSystemID = .local, capabilities: Capabilities = .inMemoryDefault
) async throws -> InMemoryFileSystem {
    let fileSystem = InMemoryFileSystem(id: id, capabilities: capabilities)
    try await TreeBuilder.build(nodes, in: .root, on: fileSystem)
    return fileSystem
}

func provider(_ all: any FileSystem...) -> @Sendable (FileSystemID) async throws -> any FileSystem {
    { id in try #require(all.first { $0.id == id }) }
}

extension ExpansionConsumer {
    /// In the order of their ids.
    var all: [TransferItem] { items.values.sorted { $0.item.id < $1.item.id } }

    var sourcePaths: [VFSPath] { all.compactMap(\.item.source?.path) }

    func unlisted() throws -> [JobItemID] {
        try journal.pendingDirectories(of: job.job.id).map(\.itemID)
    }

    /// The journal, the owner's copy and the counters say the same.
    func checkAgreement(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let id = job.job.id
        #expect(try journal.jobs() == [job], sourceLocation: sourceLocation)
        #expect(try journal.items(of: id) == all, sourceLocation: sourceLocation)
        let counters = job.job.counters
        #expect(counters.itemsTotal == items.count, sourceLocation: sourceLocation)
        #expect(counters.itemsFailed == all.count { $0.item.state == .failed }, sourceLocation: sourceLocation)
        #expect(counters.itemsSkipped == all.count { $0.item.state == .skipped }, sourceLocation: sourceLocation)
        #expect(counters.itemsDone == all.count { $0.item.state == .done }, sourceLocation: sourceLocation)
        #expect(counters.bytesTotal == all.reduce(0) { $0 + $1.item.size }, sourceLocation: sourceLocation)
        #expect(pendingItems == all.count { $0.item.state == .pending }, sourceLocation: sourceLocation)
    }

    func checkComplete(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(job.job.counters.expansionComplete, sourceLocation: sourceLocation)
        #expect(try unlisted().isEmpty, sourceLocation: sourceLocation)
        try checkAgreement(sourceLocation: sourceLocation)
    }
}
