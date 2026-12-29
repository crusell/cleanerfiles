import EngineProtocol
import VFS

/// Retry failed items (transfers.md section 13).
extension TransferQueue {
    /// Puts a job that ended with failures back at its old place in the queue. Only its failed items are performed
    /// again, with all their attempts, and what the lister could not list is listed. Does nothing for any other job.
    package func retryFailed(_ id: JobID) throws {
        if let haltError { throw haltError }
        guard let job = try journal.job(id) else { throw JournalError.unknownJob(id) }
        guard job.job.state == .failed || job.job.state == .completedWithErrors else { return }

        let operation = job.job.spec.operation
        let ended = try journal.itemsOfSummary(of: id)
        // The lister takes up the sources that have no item. It adds them in order, so the last ones are missing.
        let isMissingSources = try journal.topLevelItemCount(of: id) < Expansion.sourceCount(of: operation)
        var tally = OutcomeTally()
        for item in ended { tally.add(item.item) }

        // Its lister may not have returned yet. Then nothing of the job may be made twice.
        let isExpanded = !Expansion.fileSystems(of: operation).isEmpty
        let record = active[id] ?? ActiveJob(job, expansion: isExpanded ? makeExpansion(of: id) : nil)
        active[id] = record
        record.tally = tally
        record.expansionFailed = false
        // Also if there was nothing to do.
        defer { dropIfEnded(record) }
        let failed = Self.retriable(ended.filter { $0.item.state == .failed })
        try bringBack(failed, to: record) { change in
            try change.job.move(to: .queued, at: clock.date())
            if isMissingSources { change.reopenExpansion() }
        }
        schedule()
    }

    /// Without the folders that would be put into themselves, and what is in them. Only the lister finds that out, when
    /// it first looks at a source. Performed all the same, such a folder would be copied into its own copy, perhaps
    /// again and again. A folder whose name the server refused has the same error, and would be refused again.
    /// `failed` are in the order of their ids, so a folder comes before its children.
    private static func retriable(_ failed: [TransferItem]) -> [TransferItem] {
        var refused: Set<JobItemID> = []
        return failed.filter { item in
            var isRefused = item.parentItemID.map(refused.contains) ?? false
            if item.parentItemID == nil, item.item.kind == .directory, case .nameInvalid? = item.item.lastError {
                isRefused = true
            }
            if isRefused { refused.insert(item.item.id) }
            return !isRefused
        }
    }
}
