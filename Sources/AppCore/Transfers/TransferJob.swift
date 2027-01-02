import EngineProtocol
import VFS

/// A row of the transfer queue, as the engine last described it.
public struct TransferJob: Identifiable, Equatable, Sendable {
    /// State, counters and summary are those of the newest event or reply.
    public internal(set) var job: Job
    /// Only while the job is running.
    public internal(set) var progress: JobProgress?
    /// Of the open question that came last.
    public internal(set) var question: ConflictKind?

    init(_ job: Job) {
        self.job = job
    }

    public var id: JobID { job.id }

    /// Nil while nothing is known. By bytes, or by items for a job that copies none.
    public var fractionDone: Double? {
        if job.state == .completed { return 1 }
        let (bytes, items) = amounts
        return bytes.fraction ?? items.fraction
    }

    public var totalsAreEstimates: Bool { progress?.totalsAreEstimates ?? job.counters.totalsAreEstimates }

    /// Queued, running or waiting for its connection.
    public var isActive: Bool {
        switch job.state {
        case .queued, .running, .waitingForConnection: true
        case .paused, .completed, .completedWithErrors, .failed, .cancelled: false
        }
    }

    public var canPause: Bool { !job.state.isTerminal && job.state != .paused }

    public var needsDecision: Bool { job.counters.pendingDecisions > 0 && !job.state.isTerminal }

    /// Whether a source, target or destination is at or below this folder. What is in an archive is where the archive
    /// is. A sync uses its two folders.
    public func uses(_ folder: Location) -> Bool {
        switch job.spec.operation {
        case .copy(let sources, let destination), .move(let sources, let destination):
            destination.isWithin(folder) || sources.contains { $0.location.isWithin(folder) }
        case .delete(let targets), .trash(let targets), .setAttributes(let targets, _):
            targets.contains { $0.isWithin(folder) }
        case .renameBatch(let location, _), .makeDirectory(let location), .createFile(let location),
            .fetchToCache(let location, _), .uploadEditedFile(_, let location, _, _):
            location.isWithin(folder)
        case .createSymlink(let links): links.contains { $0.at.isWithin(folder) }
        case .syncExecution: job.syncFolders?.contains { $0.isWithin(folder) } ?? false
        }
    }

    fileprivate var amounts: (bytes: Amount, items: Amount) {
        let counters = job.counters
        let others = counters.itemsFailed + counters.itemsSkipped
        return (
            Amount(
                done: progress?.bytesDone ?? counters.bytesDone, total: progress?.bytesTotal ?? counters.bytesTotal),
            Amount(
                done: UInt64(clamping: (progress?.itemsDone ?? counters.itemsDone) + others),
                total: UInt64(clamping: progress?.itemsTotal ?? counters.itemsTotal))
        )
    }
}

extension Location {
    func isWithin(_ folder: Location) -> Bool {
        if fileSystem == folder.fileSystem, path.components.starts(with: folder.path.components) { return true }
        if case .archive(let container) = fileSystem { return container.isWithin(folder) }
        return false
    }

    /// Every location that this one `isWithin`, to look them up in a set.
    var enclosing: some Sequence<Location> {
        sequence(first: self) { location in
            if let parent = location.path.parent { return Location(fileSystem: location.fileSystem, path: parent) }
            if case .archive(let container) = location.fileSystem { return container }
            return nil
        }
    }
}

public enum TransferFilter: CaseIterable, Sendable {
    case all
    /// `TransferJob.isActive`; a paused job is only in `all`.
    case active
    /// Ended with at least one failure.
    case failed
    /// Completed without a failure, or cancelled.
    case done
}

/// Added up over the active jobs.
public struct TransferTotals: Equatable, Sendable {
    public var activeJobs = 0
    public var fraction: Double?
    public var bytesPerSecond: Double?
    public var secondsLeft: Double?
    public var areEstimates = false
    /// A failed job or an open question.
    public var needsAttention = false
}

public enum TransferChange: Equatable, Sendable {
    /// Rows were added, removed or moved.
    case structure
    /// These rows have new values, the order is the same.
    case jobs(Set<JobID>)
    /// The loaded items of this job.
    case items(JobID)
    /// There is a new problem.
    case problem
}

public enum TransferProblem: Equatable, Sendable {
    case journalReplaced(oldJournal: String)
    case journalUnavailable(VFSError)
    case cacheUnavailable(VFSError)
    case engineStopped
    /// `listJobs` failed; the rows are what was known before.
    case listUnavailable(VFSError)

    /// Why the queue has halted.
    var journalError: VFSError? { if case .journalUnavailable(let error) = self { error } else { nil } }
    var isJournalUnavailable: Bool { journalError != nil }

    /// There is at most one of each kind.
    func isSameKind(as other: TransferProblem) -> Bool {
        switch (self, other) {
        case (.journalReplaced, .journalReplaced), (.journalUnavailable, .journalUnavailable),
            (.cacheUnavailable, .cacheUnavailable), (.engineStopped, .engineStopped),
            (.listUnavailable, .listUnavailable):
            true
        default: false
        }
    }
}

// MARK: - What the model adds up

/// How much of something is done. The sums wrap, so that what was added can always be taken out again.
private struct Amount: Equatable {
    var done: UInt64 = 0
    var total: UInt64 = 0

    var fraction: Double? { total == 0 ? nil : min(1, Double(done) / Double(total)) }
    var left: UInt64 { total > done ? total - done : 0 }

    static func + (one: Amount, other: Amount) -> Amount {
        Amount(done: one.done &+ other.done, total: one.total &+ other.total)
    }

    static func - (one: Amount, other: Amount) -> Amount {
        Amount(done: one.done &- other.done, total: one.total &- other.total)
    }
}

/// The part of one active job in the totals, or the sum of many. Whole numbers only, so that a sum that is kept up to
/// date for hours equals one that is made anew.
struct TransferSums: Equatable {
    private var jobs = 0
    private var estimates = 0
    private var bytes = Amount()
    private var items = Amount()
    /// Jobs that report a speed.
    private var measured = 0
    private var speed: UInt64 = 0
    /// Bytes per second over the longer time from which the engine tells the time left, so that the time left of a
    /// single job is the one of its row.
    private var averageSpeed: UInt64 = 0

    init() {}

    init(_ job: TransferJob) {
        guard job.isActive else { return }
        jobs = 1
        estimates = job.totalsAreEstimates ? 1 : 0
        (bytes, items) = job.amounts
        if let speed = job.progress?.bytesPerSecond {
            measured = 1
            self.speed = Self.whole(speed)
        }
        if let seconds = job.progress?.secondsLeft, seconds > 0 {
            averageSpeed = Self.whole(Double(bytes.left) / seconds)
        }
    }

    static func += (sum: inout TransferSums, part: TransferSums) {
        sum.jobs += part.jobs
        sum.estimates += part.estimates
        sum.bytes = sum.bytes + part.bytes
        sum.items = sum.items + part.items
        sum.measured += part.measured
        sum.speed &+= part.speed
        sum.averageSpeed &+= part.averageSpeed
    }

    static func -= (sum: inout TransferSums, part: TransferSums) {
        sum.jobs -= part.jobs
        sum.estimates -= part.estimates
        sum.bytes = sum.bytes - part.bytes
        sum.items = sum.items - part.items
        sum.measured -= part.measured
        sum.speed &-= part.speed
        sum.averageSpeed &-= part.averageSpeed
    }

    func totals(needsAttention: Bool) -> TransferTotals {
        TransferTotals(
            activeJobs: jobs, fraction: bytes.fraction ?? items.fraction,
            bytesPerSecond: measured == 0 ? nil : Double(speed),
            secondsLeft: estimates > 0 || averageSpeed == 0 ? nil : Double(bytes.left) / Double(averageSpeed),
            areEstimates: estimates > 0, needsAttention: needsAttention)
    }

    /// The number comes from another process. The limit leaves room for the sum of many.
    private static func whole(_ value: Double) -> UInt64 {
        value > 0 ? UInt64(min(value, 1e15).rounded()) : 0
    }
}

/// The jobs of each kind in queue order. Only a job that changes its kind costs anything.
struct TransferLists {
    private(set) var needsDecision: [JobID] = []
    private(set) var active: [JobID] = []
    private(set) var failed: [JobID] = []
    private(set) var done: [JobID] = []
    private var positions: [JobID: Int] = [:]

    init() {}

    init(_ jobs: [TransferJob]) {
        for (index, job) in jobs.enumerated() {
            positions[job.id] = index
            let kinds = Kinds(job)
            if kinds.needsDecision { needsDecision.append(job.id) }
            if kinds.active { active.append(job.id) }
            if kinds.failed { failed.append(job.id) }
            if kinds.done { done.append(job.id) }
        }
    }

    struct Kinds: Equatable {
        let needsDecision, active, failed, done: Bool

        init(_ job: TransferJob) {
            needsDecision = job.needsDecision
            active = job.isActive
            failed = job.job.state == .failed || job.job.state == .completedWithErrors
            done = job.job.state == .completed || job.job.state == .cancelled
        }
    }

    mutating func move(_ id: JobID, from old: Kinds, to new: Kinds) {
        guard let position = positions[id] else { return }
        let positions = positions
        func update(_ list: inout [JobID], _ wasIn: Bool, _ isIn: Bool) {
            guard wasIn != isIn else { return }
            let index = Self.index(of: position, in: list, positions)
            if isIn { list.insert(id, at: index) } else { list.remove(at: index) }
        }
        update(&needsDecision, old.needsDecision, new.needsDecision)
        update(&active, old.active, new.active)
        update(&failed, old.failed, new.failed)
        update(&done, old.done, new.done)
    }

    private static func index(of position: Int, in list: [JobID], _ positions: [JobID: Int]) -> Int {
        var (low, high) = (0, list.count)
        while low < high {
            let middle = (low + high) / 2
            if positions[list[middle], default: 0] < position { low = middle + 1 } else { high = middle }
        }
        return low
    }
}
