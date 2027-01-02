import EngineProtocol
import VFS

/// What an earlier engine has left goes on (transfers.md section 14.3). The opening of the journal has already made
/// everything pending that was running, and marked it.
extension TransferQueue {
    /// Loads what an earlier engine left. Call once, before any other command. If it throws, the queue has halted.
    package func restore() throws {
        if let haltError { throw haltError }
        do {
            try loadPartialData()
            let records = try loadUnfinishedJobs()
            // The order protects the data. First the items that go on from what is at their destination get their claims,
            // which makes void what is owed at the same places. Only then may anything be deleted or started.
            for record in records {
                for id in record.items.keys { partialData?.remove(id) }
            }
            for record in records {
                let live = record.items.values.filter { !$0.item.state.isTerminal && $0.reliesOnDestination }
                try claimPartialData(of: live.sorted { $0.item.id < $1.item.id }, in: record)
            }
            try loadOwedCleanUps()
            for record in records {
                if let sync = record.job.sync, !knows(sync) { try refuse(record) }
                // Also ends a job whose last item had ended.
                try change(record) { change in
                    // It has started before, and waits for the user and not for a slot.
                    if change.job.job.state == .queued, change.job.job.counters.pendingDecisions > 0 {
                        try change.job.move(to: .running, at: clock.date())
                    }
                }
            }
            for record in records { startLister(of: record) }
        } catch {
            halt(error)
            throw error
        }
        // Claims for the clean-ups before it starts an item.
        schedule()
        applyRetention()
        if let haltError { throw haltError }
    }

    /// For a sync whose exclusions the performer does not know: everything that is left of it fails, and nothing is
    /// listed or performed.
    private func refuse(_ record: ActiveJob) throws {
        commit(record, listed: record.unlisted.sorted()) { change in
            for id in record.items.keys.sorted() { try change.fail(id, with: .syncUnknown) }
            change.job.finishExpansion()
            // So that it ends too. Resumed, it would perform again what had found the disk full.
            if change.job.job.state == .paused { try change.job.move(to: .queued, at: clock.date()) }
        }
        if let haltError { throw haltError }
    }

    /// In queue order. They have no claims yet.
    private func loadUnfinishedJobs() throws -> [ActiveJob] {
        let unlisted = try journal.unlistedDirectories()
        let items = Dictionary(grouping: try journal.unfinishedItems(), by: \.item.jobID)
        let ended = Dictionary(grouping: try journal.itemsOfSummary(), by: \.item.jobID)
        return try journal.unfinishedJobs().map { job in
            let id = job.job.id
            let items = (items[id] ?? []).sorted { $0.item.id < $1.item.id }
            let record = try makeRecord(of: job)
            let expanded = items.filter(\.isExpanded).map(\.item.id)
            record.unlisted = unlisted.intersection(items.map(\.item.id))
            takeOver(job, items, listed: expanded.filter { !unlisted.contains($0) }, by: record)

            record.tally = OutcomeTally(ended[id] ?? [])
            if let failure = job.expansionFailure, !failure.isOnItem { record.tally.addExpansionError(failure.error) }
            if job.job.counters.itemsFailed + job.job.counters.itemsSkipped > 0 {
                var parents: [JobItemID: JobItemID?] = [:]
                try record.renewOutcomes(of: journal.parentsOfUnfinished(of: id)) { directory in
                    if let known = parents[directory] { return known }
                    let parent = try journal.parent(of: directory)
                    parents[directory] = .some(parent)
                    return parent
                }
            }
            record.hasLostQuestions = job.job.counters.pendingDecisions > 0
            active[id] = record
            return record
        }
    }

    /// Their jobs have ended, and are in memory only for this. Nobody has a claim for them yet.
    private func loadOwedCleanUps() throws {
        for (id, items) in Dictionary(grouping: try journal.itemsOwedCleanUp(), by: \.item.jobID)
        where active[id] == nil {
            guard let job = try journal.job(id) else { continue }
            let record = try makeRecord(of: job, owing: items)
            record.isOfEarlierQueue = true
            active[id] = record
        }
    }
}
