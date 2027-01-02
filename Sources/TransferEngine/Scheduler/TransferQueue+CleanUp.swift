import EngineProtocol
import VFS

/// Deletes what cancelled items have left at their destinations, with and without a run (transfers.md section 5).
///
/// The performer never deletes because of a cancel. Until `ItemPerformer.discard` has returned, the destination of the
/// item stays claimed and its job stays in `active`. `TransferItem.owesCleanUp` tells from the row of a cancelled item
/// that its clean-up is owed. One that an earlier engine has left is claimed only when its turn has come: until then
/// it counts in `partialData`, and anybody who writes there makes it void.
extension TransferQueue {
    /// Does nothing if there is nothing to clean up now. `schedule` calls this after every event, so what waits for a
    /// run or a connection is not missed.
    func startCleanUp(of record: ActiveJob) {
        guard !isEnding, record.cleanUp == nil, nextLeftover(of: record) != nil else { return }
        // Only the end of the queue cancels this task, and it takes no slot.
        record.cleanUp = Task {
            while !self.isEnding, self.nextLeftover(of: record) != nil {
                // All in one pass: a search for each of thousands would take quadratic time.
                for id in record.leftovers.keys.sorted() where !self.isEnding {
                    guard let item = record.leftovers[id], self.mayCleanUp(item, of: record),
                        record.claimed[id] != nil || self.claimLeftover(item, of: record)
                    else { continue }
                    record.beingCleanedUp = item
                    await self.discard(item, of: record)
                    record.beingCleanedUp = nil
                }
            }
            record.cleanUp = nil
            if record.isOfEarlierQueue { self.unclaimLeftovers(of: record) }
            self.dropIfEnded(record)
        }
    }

    /// The connection was lost. Until it is back, others may have the places.
    private func unclaimLeftovers(of record: ActiveJob) {
        let waiting = record.leftovers.values.filter { record.claimed[$0.item.id] != nil }
        guard haltError == nil, !waiting.isEmpty else { return }
        for item in waiting {
            dropClaim(of: item.item.id, in: record)
            partialData?.add(item)
        }
        schedule()
    }

    /// For an item that is cancelled now, and that was as `before`. What a directory has at its destination stays there,
    /// but a marker folder of an earlier engine goes: only the start of the next run would have removed it. A run that
    /// is stopped removes its own.
    func mayLeavePartialData(_ item: TransferItem, before: TransferItem?, of record: ActiveJob) -> Bool {
        (item.isCopyOfOneEntry || item.item.action == .rename)
            && (runOfItem[item.item.id] != nil || item.hasPartialData)
            || record.isFromJournal && before?.wasInterrupted == true && item.owesCleanUp
    }

    /// It has its claim. Nil also after a halt.
    private func nextLeftover(of record: ActiveJob) -> TransferItem? {
        // Then `mayCleanUp` is false for all of them, and this is asked after every event.
        if record.renames != nil, !record.runs.isEmpty { return nil }
        // One without a claim either gets it or is no leftover any more.
        while let item = record.leftovers.values.filter({ mayCleanUp($0, of: record) })
            .min(by: { $0.item.id < $1.item.id })
        {
            if record.claimed[item.item.id] != nil || claimLeftover(item, of: record) { return item }
        }
        return nil
    }

    private func mayCleanUp(_ item: TransferItem, of record: ActiveJob) -> Bool {
        haltError == nil && runOfItem[item.item.id] == nil && isConnected(item.destinations)
            // Another item of its cycle can still be running.
            && (item.item.action != .rename || record.runs.isEmpty)
    }

    /// If somebody else has a claim or data at one of the places, nothing there is provably the item's own. Then this is
    /// false, and the clean-up is void. False also if the queue has halted.
    func claimLeftover(_ item: TransferItem, of record: ActiveJob) -> Bool {
        // It writes only to names that it finds free.
        if item.item.action == .rename { return true }
        let (id, keys) = (item.item.id, item.claimKeys)
        partialData?.remove(id)
        if keys.allSatisfy({ claims[$0] == nil }), partialData?.touched(by: keys).isEmpty != false {
            claim(keys, for: id, in: record)
            return true
        }
        // It halts the queue if it fails.
        try? forgetPartialData(of: [(id, record)])
        return false
    }

    /// If the connection is lost, the item stays a leftover.
    private func discard(_ item: TransferItem, of record: ActiveJob) async {
        guard let destination = item.target else { return release(item, of: record) }
        do {
            let fileSystem = try await sessions.browseSession(destination.fileSystem)
            guard haltError == nil else { return }
            if item.item.action != .rename {
                try await performer.discard(item, on: fileSystem)
            } else if try await takeBackEnded(item, of: record, on: fileSystem) == .stays {
                return leaveParked(item, of: record)
            }
        } catch {
            if haltError != nil { return }
            if (error as? VFSError)?.canMeanLostConnection == true, !isConnected(item.destinations) { return }
            if item.item.action == .rename { return leaveParked(item, of: record) }
            let path = "/" + destination.path.components.map(\.display).joined(separator: "/")
            log.warning("Could not delete the partial data for \(.path(path)): \(.public(Self.name(of: error)))")
            release(item, of: record)
            // It is still owed.
            partialData?.add(item)
            return schedule()
        }
        settle(item, of: record)
        // Others may wait for the destination.
        schedule()
    }

    /// The file keeps its temporary name. It is still owed, and the next start of the queue tries again.
    private func leaveParked(_ item: TransferItem, of record: ActiveJob) {
        log.warning("A file of a batch rename keeps its temporary name")
        var item = item
        var details = ItemDetails(item)
        details.warn(ItemWarning.keptTemporaryName)
        item.apply(details)
        if saveEnded(item, of: record) { release(item, of: record) }
        schedule()
    }

    /// `run` has nothing more to do with the item.
    func settleLeftover(_ id: JobItemID, after run: Run) {
        guard let item = run.job.leftovers[id] else { return }
        // Without a result it was not performed in this run, but perhaps in an earlier one. One that has found its name
        // taken has said what is left. A marker folder can be left without anything else.
        let result = run.results[id].flatMap { $0.conflict == nil ? $0 : nil }
        // A rename leaves nothing but the temporary name.
        let isNothingLeft =
            item.item.action == .rename && !item.hasPartialData
            || result.map { $0.state == .done } ?? !(item.hasPartialData || item.wasInterrupted)
        if item.item.action == .rename, result?.state == .done { keepCycle(of: id, in: run.job) }
        if isNothingLeft { settle(item, of: run.job) }
    }

    /// Nothing of the item is left. The journal first, then memory.
    private func settle(_ item: TransferItem, of record: ActiveJob) {
        var clean = item
        if item.item.action == .rename {
            var details = ItemDetails(item)
            details.forgetTemporaryName()
            clean.apply(details)
        }
        clean.tempName = nil
        clean.step = .none
        clean.isDirectPartial = false
        clean.uploadID = nil
        clean.distrustsPartialData = false
        clean.wasInterrupted = false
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
    package var hasPartialData: Bool { tempName != nil || step == .replacing || isDirectPartial }

    /// Of an item that was cancelled, or that failed and is removed. An interrupted one can have left a marker folder,
    /// also one that is a directory itself.
    var owesCleanUp: Bool {
        if item.action == .rename { return holdsTemporaryName }
        guard item.destination != nil, item.action == .copy || item.action == .moveByRename else { return false }
        return wasInterrupted || isCopyOfOneEntry && hasPartialData
    }

    /// Where the clean-up deletes something, or puts something back. If there is only a temporary file, it does not
    /// matter to it who has the final name. Whoever writes a file there needs the temporary name too.
    var cleanUpKeys: [ClaimKey] {
        guard let tempName, step == .none, !isDirectPartial, let target,
            let path = try? target.path.parent?.appending(tempName)
        else { return claimKeys }
        return [ClaimKey(Location(fileSystem: target.fileSystem, path: path))]
    }

    fileprivate var destinations: Set<FileSystemID> { Set([item.destination?.fileSystem].compactMap(\.self)) }
}
