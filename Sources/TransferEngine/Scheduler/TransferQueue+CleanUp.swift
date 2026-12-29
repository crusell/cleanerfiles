import EngineProtocol
import VFS

/// Deletes what cancelled items have left at their destinations, with and without a run (transfers.md section 5).
///
/// The performer never deletes because of a cancel. Until `ItemPerformer.discard` has returned, the destination of the
/// item stays claimed and its job stays in `active`. A cancelled row with a `tempName` or with `isDirectPartial` means
/// that a clean-up is owed.
extension TransferQueue {
    /// Does nothing if there is nothing to clean up now. `schedule` calls this after every event, so what waits for a
    /// run or a connection is not missed.
    func startCleanUp(of record: ActiveJob) {
        guard record.cleanUp == nil, nextLeftover(of: record) != nil else { return }
        // Nobody cancels this task, and it takes no slot.
        record.cleanUp = Task {
            while let item = self.nextLeftover(of: record) { await self.discard(item, of: record) }
            record.cleanUp = nil
            self.dropIfEnded(record)
        }
    }

    /// For an item that is cancelled now. What a directory has at its destination stays there.
    func mayLeavePartialData(_ item: TransferItem) -> Bool {
        item.isCopyOfOneEntry && (runOfItem[item.item.id] != nil || item.hasPartialData)
    }

    /// Nil also after a halt.
    private func nextLeftover(of record: ActiveJob) -> TransferItem? {
        guard haltError == nil else { return nil }
        return record.leftovers.values.filter { runOfItem[$0.item.id] == nil && isConnected($0.destinations) }
            .min { $0.item.id < $1.item.id }
    }

    /// If the connection is lost, the item stays a leftover.
    private func discard(_ item: TransferItem, of record: ActiveJob) async {
        guard let destination = item.target else { return release(item, of: record) }
        do {
            let fileSystem = try await sessions.browseSession(destination.fileSystem)
            guard haltError == nil else { return }
            try await performer.discard(item, on: fileSystem)
        } catch {
            if (error as? VFSError)?.canMeanLostConnection == true, !isConnected(item.destinations) { return }
            let path = "/" + destination.path.components.map(\.display).joined(separator: "/")
            log.warning("Could not delete the partial data for \(.path(path)): \(.public(Self.name(of: error)))")
            release(item, of: record)
            return schedule()
        }
        settle(item, of: record)
        // Others may wait for the destination.
        schedule()
    }

    /// `run` has nothing more to do with the item.
    func settleLeftover(_ id: JobItemID, after run: Run) {
        guard let item = run.job.leftovers[id] else { return }
        // Without a result it was not performed in this run, but perhaps in an earlier one. One that has found its name
        // taken has said what is left.
        let result = run.results[id].flatMap { $0.conflict == nil ? $0 : nil }
        let isNothingLeft = result.map { $0.state == .done } ?? !item.hasPartialData
        if isNothingLeft { settle(item, of: run.job) }
    }

    /// Nothing of the item is left. The journal first, then memory.
    private func settle(_ item: TransferItem, of record: ActiveJob) {
        var clean = item
        clean.tempName = nil
        clean.step = .none
        clean.isDirectPartial = false
        if clean == item || saveEnded(clean, of: record) { release(item, of: record) }
    }

    /// The performer decided this after the cancel, and its run has not returned yet.
    func saveLeftover(_ details: ItemDetails, of id: JobItemID, in record: ActiveJob) {
        guard var item = record.leftovers[id] else { return }
        item.apply(details)
        if saveEnded(item, of: record) { record.leftovers[id] = item }
    }

    /// `JobChange` does not change an item that has ended. False if the queue has halted.
    private func saveEnded(_ item: TransferItem, of record: ActiveJob) -> Bool {
        guard haltError == nil else { return false }
        do {
            try journal.save(record.job, items: [item])
            return true
        } catch {
            halt(error)
            return false
        }
    }

    /// Without the associated values, which can hold names and the text of a server.
    private static func name(of error: any Error) -> String {
        guard let error = error as? VFSError else { return typeName(of: error) }
        return Mirror(reflecting: error).children.first?.label ?? "\(error)"
    }

    private func release(_ item: TransferItem, of record: ActiveJob) {
        record.leftovers[item.item.id] = nil
        releaseClaim(of: item.item.id, in: record)
    }
}

extension TransferItem {
    /// Something of it can be at the destination, also without a run.
    var hasPartialData: Bool { tempName != nil || step == .replacing || isDirectPartial }

    fileprivate var destinations: Set<FileSystemID> { Set([item.destination?.fileSystem].compactMap(\.self)) }
}
