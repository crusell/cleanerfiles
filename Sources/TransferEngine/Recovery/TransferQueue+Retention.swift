import EngineProtocol
import Foundation

/// What goes from the journal when a job has ended: the job by a command, and old jobs and items by themselves
/// (transfers.md sections 5 and 14.2), and the marker folder that a lister may have left (section 3, step 1).
extension TransferQueue {
    // MARK: Limits

    /// Call when the queue starts, and when a job has left `active`, with the time of its end.
    func applyRetention(after finishedAt: Date? = nil) {
        guard haltError == nil, !isEnding else { return }
        do {
            let now = clock.date()
            let due = try journal.dueRetention(at: now, after: finishedAt)
            if due.oldItems {
                let ended = active.values.map(\.job.job).filter(\.state.isTerminal)
                try journal.removeOldItems(at: now, besides: ended.map(\.id))
            }
            guard due.jobs else { return }
            let jobs = try journal.jobsOverLimit().filter { active[$0] == nil }
            // It halts the queue itself if the journal refuses something.
            if !jobs.isEmpty { Task { try? await self.removeJobs(jobs) } }
        } catch {
            halt(error)
        }
    }

    // MARK: Removing jobs

    /// Removes jobs that have ended, with what their items have left at their destinations. That is best effort: what
    /// cannot be deleted now stays there. Leaves out jobs that have not ended, those that the queue still has something
    /// to do for, such as the clean-up after a cancel, and those that are gone already. Returns when they are gone.
    package func removeJobs(_ ids: [JobID]) async throws {
        if let haltError { throw haltError }
        var ended: [(job: TransferJob, left: [TransferItem])] = []
        for id in Set(ids) where active[id] == nil {
            guard let job = try journal.job(id), job.job.state.isTerminal else { continue }
            ended.append((job, try journal.items(of: id, in: [.failed, .cancelled])))
        }
        guard !ended.isEmpty else { return }
        try loadPartialData()
        let owing = ended.filter { $0.left.contains(where: \.owesCleanUp) }
        // Before anything changes, because it can throw.
        let records = try owing.map { job, left in
            let record = try makeRecord(of: job, owing: left.filter(\.owesCleanUp))
            record.isBeingRemoved = true
            return record
        }
        // From here to the first `await` in one step, so that nobody else gets a place that is still to be cleaned up.
        // An item does not stand in the way of another one of its job.
        for item in ended.flatMap(\.left) { partialData?.remove(item.item.id) }
        try removeRows(of: ended.filter { !$0.left.contains(where: \.owesCleanUp) }.map(\.job.job.id))
        for record in records { active[record.job.job.id] = record }
        for record in records {
            for (_, item) in record.leftovers.sorted(by: { $0.key < $1.key }) {
                // False if the place is somebody else's by now.
                if !claimLeftover(item, of: record), let haltError { throw haltError }
            }
            startCleanUp(of: record)
        }
        for (record, left) in zip(records, owing.map(\.left)) {
            while let task = record.cleanUp { await task.value }
            if let haltError { throw haltError }
            // The clean-up was cut short. The next queue still finds in the rows what is left.
            if isEnding, !record.leftovers.isEmpty { throw QueueHasShutDown() }
            // Those without a connection.
            for id in record.leftovers.keys { dropClaim(of: id, in: record) }
            record.leftovers = [:]
            for item in left { partialData?.remove(item.item.id) }
            try removeRows(of: [record.job.job.id])
            active[record.job.job.id] = nil
            schedule()
        }
    }

    /// Removes the jobs like `removeJobs`, and waits for those that have ended but are still being cleaned up. One whose
    /// clean-up waits for a connection is not waited for, and stays. After a halt this throws when the task that it waits
    /// for has returned, which one that ignores its cancellation may never do.
    package func removeJobsAfterCleanUp(_ ids: [JobID]) async throws {
        let ended = ids.filter { isLeftOut($0) }
        try await removeJobs(ids)
        for id in ended {
            // Each task takes itself away before it ends, and what comes after it has started by then.
            while isLeftOut(id), let task = active[id]?.task { await task.value }
            try await removeJobs([id])
            // Nothing is cleaned up any more. The next queue does that.
            if isEnding, isLeftOut(id) { throw QueueHasShutDown() }
        }
    }

    /// The job has ended, but something of it is still to be done, so `removeJobs` leaves it out.
    private func isLeftOut(_ id: JobID) -> Bool { active[id]?.job.job.state.isTerminal == true }

    /// Removes the jobs in state `completed` that ended before `limit` and that the queue has nothing left to do for.
    /// The others can have failed items, which Retry needs with their partial data.
    package func removeCompleted(endedBefore limit: Date) throws {
        if let haltError { throw haltError }
        try removeRows(of: journal.completedJobs(endedBefore: limit).filter { active[$0] == nil })
    }

    private func removeRows(of jobs: [JobID]) throws {
        guard !jobs.isEmpty else { return }
        do {
            try journal.remove(jobs)
        } catch {
            halt(error)
            throw error
        }
    }

    // MARK: The marker of the lister

    /// For a job that has ended and has no lister. If one was stopped before it was certain that its marker is gone, and
    /// the destination is connected, this starts to remove it and is true. The job stays in `active` for that, so that a
    /// lister after Retry does not lose its own.
    func sweepMarker(of record: ActiveJob) -> Bool {
        let job = record.job.job
        guard haltError == nil, let expansion = record.expansion, expansion.markerMayRemain,
            let directory = Expansion.destinationDirectory(of: job.spec.operation),
            isConnected([directory.fileSystem])
        else { return false }
        // Only once.
        expansion.markerMayRemain = false
        record.markerSweep = Task {
            if let fileSystem = try? await self.sessions.browseSession(directory.fileSystem), self.haltError == nil {
                await FolderMarker.removeLeftBehind(
                    FolderMarker.name(for: job.id), in: directory.path, on: fileSystem)
            }
            record.markerSweep = nil
            self.startLister(of: record)
            self.dropIfEnded(record)
            self.schedule()
        }
        return true
    }
}
