import EngineProtocol
import VFS

/// Retry failed items (transfers.md section 13).
extension TransferQueue {
    /// Puts a job that ended with failures back at its old place in the queue. Only its failed items are performed
    /// again, with all their attempts, and what the lister could not list is listed. Does nothing for any other job.
    /// Throws `unsupported` for a sync that the performer does not know.
    package func retryFailed(_ id: JobID) throws {
        if let haltError { throw haltError }
        guard var job = try journal.job(id) else { throw JournalError.unknownJob(id) }
        guard job.job.state == .failed || job.job.state == .completedWithErrors else { return }
        if let sync = job.sync, !knows(sync) { throw VFSError.syncUnknown }
        if job.job.spec.destinationIsHeld == true {
            job.releaseDestination()
            try journal.replaceSpec(of: job.job)
            active[id]?.job.releaseDestination()
        }

        let ended = try journal.itemsOfSummary(of: id)

        // Its lister may not have returned yet. Then nothing of the job may be made twice.
        let record = try active[id] ?? makeRecord(of: job)
        active[id] = record
        record.tally = OutcomeTally(ended)
        // Also if there was nothing to do.
        defer { dropIfEnded(record) }
        var failed = ended.filter { $0.item.state == .failed }
        // The lister does not look at the items that a sync is submitted with, so it has refused none of them.
        if job.sync == nil { failed = Self.retriable(failed) }
        // Those of the lister that it could not look at. Not even their kind is known.
        let isListed = job.sync == nil && Expansion.sourceCount(of: job.job.spec.operation) > 0
        let unseen = failed.filter { isListed && $0.parentItemID == nil && $0.sourceSnapshot == nil }
        let unseenIDs = Set(unseen.map(\.item.id))
        failed.removeAll { unseenIDs.contains($0.item.id) }
        try bringBack(failed, to: record) { change in
            try change.job.move(to: .queued, at: clock.date())
            for item in unseen { change.lookAgain(at: item) }
            // Only then can a source have no item. What the items say would not do: old ones that are done can be gone.
            if change.job.expansionFailure != nil {
                change.job.expansionFailure = nil
                change.reopenExpansion()
            }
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
