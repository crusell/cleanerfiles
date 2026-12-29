import EngineProtocol
import VFS

/// Attempts, back-off, the full disk and the stall watchdog (transfers.md section 8).
///
/// Interruptions are the errors that say nothing about the item. An attempt counts when it has failed with one, not
/// when it starts, and a stop never counts.
extension TransferQueue {
    // MARK: What an error means

    /// What becomes of an item whose performer has returned, or has thrown `error`. `isConnected` is for all the file
    /// systems of the item. `isPerformed` is false if there was no session for it.
    ///
    /// `isAttempt`: it has used one of its attempts, and fails if that was the last one.
    static func outcome(
        of error: (any Error)?, stop: RunControl.Stop?, phase: ItemWork.Phase, isExpanded: Bool,
        isConnected: Bool, isPerformed: Bool = true
    ) -> (state: JobItem.State, error: VFSError?, isAttempt: Bool) {
        guard let error else { return (phase == .start && isExpanded ? .awaitingChildren : .done, nil, false) }
        // Before the error, because each backend reports a cancelled task in its own way, some as a lost connection.
        if stop != nil { return (unperformed(phase), nil, false) }
        let known = VFSError(recording: error)
        guard known.canMeanLostConnection else { return (.failed, known, false) }
        // While the connection is reported as connected nobody will say that it is there again, so an error of the
        // connection must not wait for that.
        let isAttempt = isConnected || known.isRetryable && isPerformed
        // A directory that waits to be finished stays as it is.
        let state: JobItem.State =
            phase == .finish ? .awaitingChildren : isConnected ? .retryWait : .waitingForConnection
        return (state, known, isAttempt)
    }

    /// Counts the attempt that has just failed. The item fails if it was the last one.
    func count(_ result: inout Run.Result, for item: TransferItem, of run: Run) {
        let number = RetryPolicy.attempts(after: item.attempts, newBytes: run.control.newBytes)
        let delay = retry.delay(after: number)
        result.attempt = Run.FailedAttempt(
            number: number, deadline: delay.map { clock.now() + $0 }, reached: run.control.furthestByte)
        if delay == nil { result.state = .failed }
    }

    // MARK: Back-off

    /// One timer for all items that wait for another attempt. Call after every change of a deadline.
    func setRetryTimer() {
        let next = haltError == nil ? active.values.compactMap { $0.deadlines.values.min() }.min() : nil
        guard next != retryTimer?.deadline else { return }
        retryTimer?.task.cancel()
        retryTimer = next.map { deadline in
            let task = Task {
                do { try await clock.sleep(deadline - clock.now()) } catch { return }
                // Another one can have taken its place just now.
                if !Task.isCancelled { self.endDelays() }
            }
            return (deadline, task)
        }
    }

    /// A connection that is lost by now, or a pause of the job, keeps the items waiting all the same.
    private func endDelays() {
        retryTimer = nil
        let now = clock.now()
        for record in active.values {
            let due = record.deadlines.filter { $0.value <= now }.keys.sorted()
            guard !due.isEmpty else { continue }
            for id in due { record.deadlines[id] = nil }
            commit(record) { change in
                for id in due where record.items[id]?.item.state == .retryWait {
                    try change.update(id) { $0.state = .pending }
                }
            }
            // Those that were held back in another state.
            for id in due { offer(id, of: record) }
        }
        schedule()
    }

    // MARK: Stalls

    /// Cancels the task of the run when nothing has been read or written for `RetryPolicy.stallLimit`.
    func watch(_ run: Run) {
        guard let limit = retry.stallLimit else { return }
        run.watchdog = Task {
            while true {
                // A run that is not to be watched now is looked at again after the limit: it cannot reach it before.
                let left = run.control.idleSince.map { $0 + limit - clock.now() } ?? limit
                if left <= .zero { break }
                do { try await clock.sleep(left) } catch { return }
            }
            guard !Task.isCancelled, run.control.stop == nil else { return }
            run.hasStalled = true
            run.task?.cancel()
        }
    }

    // MARK: Failed items that are performed again

    func itemsThatFoundDiskFull(of record: ActiveJob) throws -> [TransferItem] {
        guard record.job.job.counters.itemsFailed > 0 else { return [] }
        return try journal.items(of: record.job.job.id, in: [.failed]).filter {
            $0.item.lastError?.meansDiskFull == true
        }
    }

    /// Makes failed items of a job in `active` pending again, in one write with `body`. `failed` is as the journal has
    /// them, in the order of their ids. An item that failed because its directory did must come with that directory.
    func bringBack(
        _ failed: [TransferItem], to record: ActiveJob, and body: (inout JobChange) throws -> Void
    ) throws {
        guard !failed.isEmpty else { return try change(record, body) }
        let failed = try withOwnPartialData(failed)
        let job = record.job.job.id
        var parents: [JobItemID: JobItemID?] = [:]
        func parent(of id: JobItemID) throws -> JobItemID? {
            if let item = record.items[id] { return item.parentItemID }
            if let known = parents[id] { return known }
            let parent = try journal.item(id)?.parentItemID
            parents[id] = .some(parent)
            return parent
        }
        var depths: [Int] = []
        for item in failed {
            var depth = 0
            var next = item.parentItemID
            while let directory = next {
                depth += 1
                next = try parent(of: directory)
            }
            depths.append(depth)
        }
        try change(record) { change in
            for (item, depth) in zip(failed, depths) { try change.retry(item, depth: depth) }
            try body(&change)
        }
        try claimPartialData(of: failed, in: record)
        for item in failed {
            // It was perhaps ready to be finished, without this child.
            guard let parent = record.liveParent(of: item), !record.order.mayFinish(parent.item.id) else { continue }
            if parent.item.state == .awaitingChildren { record.ready.remove(parent.item.id, in: Lane(parent)) }
        }
        // Nothing that asks for the outcomes has run since the change.
        do {
            try record.renewOutcomes(of: journal.parentsOfUnfinished(of: job), parent: parent(of:))
        } catch {
            halt(error)
            throw error
        }
    }

    // MARK: A paused job of an earlier queue

    /// Nil if the journal has no such job. The jobs that were not paused are for `M2-T18`.
    func loadPausedJob(_ id: JobID) throws -> ActiveJob? {
        guard let job = try journal.job(id), job.job.state == .paused else { return nil }
        // Before the items are read: they have lost what another item of this queue has written over.
        try loadPartialData()
        let live = try journal.items(of: id, in: Set(JobItem.State.allCases.filter { !$0.isTerminal }))
        let unlisted = Set(try journal.pendingDirectories(of: id).map(\.itemID))
        // For these the lister asks.
        let ended = try unlisted.subtracting(live.map(\.item.id)).compactMap { try journal.item($0) }
        let unfinished = try journal.parentsOfUnfinished(of: id)

        let operation = job.job.spec.operation
        let isExpanded = !Expansion.fileSystems(of: operation).isEmpty
        let record = ActiveJob(job, expansion: isExpanded ? makeExpansion(of: id) : nil)
        record.unlisted = unlisted
        var tally = OutcomeTally()
        for item in try journal.itemsOfSummary(of: id) { tally.add(item.item) }
        // The error of the lister is not known any more, but the job must not end as completed.
        record.expansionFailed =
            try job.job.counters.expansionComplete
            && journal.topLevelItemCount(of: id) < Expansion.sourceCount(of: operation)
        // What was left of their delays is not known.
        for item in live where item.item.state == .retryWait { record.deadlines[item.item.id] = clock.now() }
        takeOver(job, (live + ended).sorted { $0.item.id < $1.item.id }, by: record)
        for item in live where item.isExpanded && !unlisted.contains(item.item.id) {
            record.unlisted.remove(item.item.id)
            record.order.listed(item.item.id)
            offer(item.item.id, of: record)
        }
        record.tally = tally
        try record.renewOutcomes(of: unfinished) { try journal.item($0)?.parentItemID }
        active[id] = record
        // Their partial data is at their destinations, or on its way to be put in place.
        try claimPartialData(of: live, in: record)
        return record
    }
}

extension Run.Result {
    var findsDiskFull: Bool { state == .failed && error?.meansDiskFull == true }

    /// The rest of the batch is not performed.
    var endsRun: Bool { findsDiskFull || error?.canMeanLostConnection == true }
}

extension VFSError {
    var meansDiskFull: Bool { self == .insufficientSpace || self == .quotaExceeded }
}
