import EngineProtocol
import Foundation
import Synchronization
import VFS

/// `jobProgress` and `jobStateChanged` (transfers.md section 12). Without `onEvent` nothing here keeps or does
/// anything.
///
/// Progress is offered to the coalescer when the counters of a job change, when one of its runs ends, and every 100 ms
/// while it has runs. Only the coalescer limits the rate; where it would not send now, the job is marked, and the next
/// sample builds its progress anew.
extension TransferQueue {
    /// While a job runs, the directories that no state change has taken along are sent this often at most.
    private static let directoryInterval: Duration = .seconds(1)

    /// How many state changes this process has sent. Not one for each queue: after a halt or an orderly end the next
    /// queue of the process goes on with it.
    private static let sentStateChanges = Atomic<UInt64>(0)

    /// For `Job.revision`. A queue without `onEvent` sends no change that a job could be older than.
    var revision: UInt64 { onEvent == nil ? 0 : Self.sentStateChanges.load(ordering: .relaxed) }

    /// Call after every change of a job that the journal has.
    func report(_ record: ActiveJob) {
        guard onEvent != nil else { return }
        let job = record.job.job
        let (state, counters) = (record.progress.state, record.progress.counters)
        (record.progress.state, record.progress.counters) = (job.state, job.counters)
        // A job that has waited does not get its speed from before.
        if job.state == .running, state == .queued || state == .paused || state == .waitingForConnection {
            record.progress.meter = ThroughputMeter(startedAt: clock.now())
        }
        if job.state != state || job.counters.expansionComplete != counters.expansionComplete
            || job.counters.pendingDecisions != counters.pendingDecisions
        {
            sendStateChange(of: record)
        }
        if job.counters != counters { offerProgress(of: record) }
        if !record.progress.changedDirectories.isEmpty { startSampling() }
    }

    /// Nothing for a job that has ended: its last event has the final counters.
    func offerProgress(of record: ActiveJob) {
        guard onEvent != nil, haltError == nil, !record.job.job.state.isTerminal else { return }
        let now = clock.now()
        // The list of running items is only built when it can be sent.
        record.progress.isDue = !coalescer.canSend(record.job.job.id, at: now)
        if record.progress.isDue { return startSampling() }
        send(coalescer.offer(progress(of: record, at: now), at: now))
    }

    func sendStateChange(of record: ActiveJob) {
        let job = record.job.job
        let now = clock.now()
        let change = JobStateChange(
            jobID: job.id, state: job.state, pauseReason: job.pauseReason, counters: job.counters,
            changedDirectories: record.progress.changedDirectories.sorted {
                Self.sortKey($0).lexicographicallyPrecedes(Self.sortKey($1)) { $0.lexicographicallyPrecedes($1) }
            },
            summary: job.summary, rememberedChoices: record.job.rememberedChoices,
            revision: Self.sentStateChanges.wrappingAdd(1, ordering: .relaxed).newValue,
            showInQueue: job.spec.showInQueue)
        record.progress.changedDirectories = []
        record.progress.lastStateChange = now
        send(coalescer.stateChanged(change, at: now))
    }

    private func send(_ events: [EngineEvent]) {
        for event in events { onEvent?(event) }
    }

    private static func sortKey(_ location: Location) -> [Data] {
        let fileSystem: [Data] =
            switch location.fileSystem {
            case .local: [Data([0])]
            case .connection(let id): [Data([1]), Data(id.uuidString.utf8)]
            case .archive(let container): [Data([2])] + sortKey(container) + [Data()]
            }
        return fileSystem + location.path.components.map(\.raw)
    }

    // MARK: Progress

    /// The counters of the job, with what the running items have got to in place of what it counts of them.
    private func progress(of record: ActiveJob, at now: Duration) -> JobProgress {
        let counters = record.job.job.counters
        var bytesDone = counters.bytesDone
        var running: [JobProgress.RunningItem] = []
        for run in record.runs where !run.isHeld {
            // One item at a time performs, but `removeMany` has all of its items at once.
            var performs = true
            for started in run.items {
                let id = started.item.id
                // Nil if it has ended. Then the counters have what it has got to.
                guard let item = record.items[id]?.item, !item.state.isTerminal else { continue }
                var live = item.bytesDone
                if let result = run.results[id] {
                    live = result.state == .done && item.action != .copy ? item.size : result.bytesDone
                } else if performs {
                    if run.current == id { live = run.control.bytesDone }
                    performs = run.removesMany
                    if running.count < 5, let name = (started.target ?? item.source)?.path.components.last {
                        running.append(
                            JobProgress.RunningItem(
                                name: name, bytesDone: live, size: item.size,
                                state: run.control.isVerifying ? .verifying : .running))
                    }
                }
                bytesDone = bytesDone &- item.bytesDone &+ live
            }
        }
        let bytesLeft = counters.bytesTotal > bytesDone ? counters.bytesTotal - bytesDone : 0
        let meter = record.progress.meter
        return JobProgress(
            jobID: record.job.job.id, bytesDone: bytesDone, bytesTotal: counters.bytesTotal,
            itemsDone: counters.itemsDone, itemsTotal: counters.itemsTotal,
            totalsAreEstimates: counters.totalsAreEstimates, bytesPerSecond: meter?.bytesPerSecond(at: now),
            secondsLeft: meter?.secondsLeft(
                bytesLeft: bytesLeft, totalsAreEstimates: counters.totalsAreEstimates, at: now),
            runningItems: running)
    }

    /// Feeds the meter with what the run has streamed since the last time. Call also before the next item of a run
    /// begins, and when the run ends: what was streamed since the last sample would be lost.
    func measure(_ run: Run) {
        guard onEvent != nil else { return }
        let streamed = run.control.streamedBytes
        guard streamed > run.measuredBytes else { return }
        run.job.progress.meter?.add(streamed - run.measuredBytes, at: clock.now())
        run.measuredBytes = streamed
    }

    // MARK: Changed directories

    /// Notes what an item has changed, or may have changed. `before` is nil for an item that is new.
    func noteChangedDirectories(of item: TransferItem, after before: TransferItem?, in record: ActiveJob) {
        guard onEvent != nil else { return }
        let state = item.item.state
        let hasEnded =
            state != before?.item.state
            // One that was cancelled while it ran may have got somewhere.
            && (state == .done || state == .failed || state == .cancelled && before?.item.state == .running)
        // The step is saved before the folder is there.
        let hasMadeFolder =
            item.step == .madeFolder && state == .awaitingChildren && before?.item.state != .awaitingChildren
        guard hasEnded || hasMadeFolder else { return }
        if let target = item.target { record.progress.note(parentOf: target) }
        let changesSource =
            switch item.item.action {
            case .moveByRename, .removeSource, .delete, .trash, .rename, .setAttributes: true
            case .copy: item.removeSourceAfter
            case .makeDirectory, .createFile, .createSymlink: false
            }
        if hasEnded, changesSource, let source = item.item.source { record.progress.note(parentOf: source) }
    }

    // MARK: Sampling

    /// One task for all jobs. It ends when no job has a run and nothing is left to send.
    func startSampling() {
        guard onEvent != nil, sampler == nil, haltError == nil, hasSomethingToSample else { return }
        sampler = Task {
            while true {
                do { try await clock.sleep(EventCoalescer.interval) } catch { return }
                if Task.isCancelled { return }
                sample()
                if !hasSomethingToSample { break }
            }
            sampler = nil
        }
    }

    /// Call where the last run of the queue can have ended, so that no timer is left waiting.
    func stopSamplingIfIdle() {
        if haltError != nil || !hasSomethingToSample {
            sampler?.cancel()
            sampler = nil
        }
    }

    private var hasSomethingToSample: Bool {
        coalescer.nextDue != nil
            || active.values.contains { record in
                !record.progress.changedDirectories.isEmpty
                    || !record.job.job.state.isTerminal
                        && record.wantsProgress
            }
    }

    private func sample() {
        let now = clock.now()
        for record in active.values.sorted(by: { $0.job.job.queuePosition < $1.job.job.queuePosition }) {
            for run in record.runs { measure(run) }
            if record.wantsProgress { offerProgress(of: record) }
            if !record.progress.changedDirectories.isEmpty,
                record.progress.lastStateChange.map({ now - $0 >= Self.directoryInterval }) ?? true
            {
                sendStateChange(of: record)
            }
        }
        send(coalescer.due(at: now))
    }
}

extension ActiveJob {
    fileprivate var wantsProgress: Bool { progress.isDue || runs.contains { !$0.isHeld } }
}

/// What the queue keeps of a job for its events.
struct ReportedProgress {
    /// As they were when they were last looked at.
    var state: JobState
    var counters: JobCounters
    /// Since the last `jobStateChanged`.
    var changedDirectories: Set<Location> = []
    /// Nil before the first one.
    var lastStateChange: Duration?
    /// The progress has changed and could not be sent yet.
    var isDue = false
    /// Nil until the job goes to `running`.
    var meter: ThroughputMeter?

    init(_ job: Job) {
        state = job.state
        counters = job.counters
    }

    /// The root has no parent.
    mutating func note(parentOf location: Location) {
        guard let parent = location.path.parent else { return }
        changedDirectories.insert(Location(fileSystem: location.fileSystem, path: parent))
    }
}
