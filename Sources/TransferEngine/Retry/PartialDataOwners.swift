import EngineProtocol
import VFS

/// The items without a claim, of all jobs, that have something at their destination which their next run would go on
/// with, delete, trust or replace: those that failed, and the cancelled ones that are still owed a clean-up. The queue
/// has to know when another item writes there.
struct PartialDataOwners {
    private var keys: [JobItemID: [ClaimKey]] = [:]
    /// By each location where the item has written.
    private var owners: [ClaimKey: Set<JobItemID>] = [:]
    /// By each folder above those.
    private var below: [ClaimKey: Set<JobItemID>] = [:]

    var isEmpty: Bool { keys.isEmpty }

    /// Does nothing for an item to which it does not matter who writes there.
    mutating func add(_ item: TransferItem) {
        // Under the temporary name of a rename is the file itself, whoever writes to its new name.
        guard item.item.action != .rename else { return }
        let id = item.item.id
        let isCancelled = item.item.state == .cancelled
        guard isCancelled ? item.owesCleanUp : item.dependsOnDestination, keys[id] == nil else { return }
        let own = isCancelled ? item.cleanUpKeys : item.claimKeys
        keys[id] = own
        for key in own {
            owners[key, default: []].insert(id)
            for folder in key.foldersAbove { below[folder, default: []].insert(id) }
        }
    }

    mutating func remove(_ id: JobItemID) {
        for key in keys.removeValue(forKey: id) ?? [] {
            Self.remove(id, at: key, from: &owners)
            for folder in key.foldersAbove { Self.remove(id, at: folder, from: &below) }
        }
    }

    /// Those with data at one of `claimed`, in it or in what it is in.
    func touched(by claimed: [ClaimKey]) -> Set<JobItemID> {
        guard !isEmpty else { return [] }
        var result: Set<JobItemID> = []
        for key in claimed {
            result.formUnion(below[key] ?? [])
            for place in [key] + key.foldersAbove { result.formUnion(owners[place] ?? []) }
        }
        return result
    }

    private static func remove(
        _ id: JobItemID, at key: ClaimKey, from index: inout [ClaimKey: Set<JobItemID>]
    ) {
        index[key]?.remove(id)
        if index[key]?.isEmpty == true { index[key] = nil }
    }
}

extension TransferItem {
    /// The next run takes what is at the destination for its own: partial data, or the copy for which it removes the
    /// source. A folder that was made only gets its children.
    var reliesOnDestination: Bool {
        item.action != .rename && (tempName != nil || isDirectPartial || step != .none && step != .madeFolder)
    }

    /// Or the user has agreed that what is there is replaced or continued. That was not about what somebody else
    /// writes there later.
    var dependsOnDestination: Bool {
        if reliesOnDestination { return true }
        return item.conflict?.decisions.contains { decision in
            switch decision {
            case .replace, .replaceIfNewer, .replaceFolder, .startOver, .resume: true
            case .skip, .keepBoth, .merge, .stop: false
            }
        } == true
    }

    /// Somebody else writes where the item has partial data, so from now on it is not its own. What the user has decided
    /// was about what was there before, so that goes too, but a question that is open stays. The worst that can follow
    /// is an orphan: a file, which the next item with that name asks about, or an upload, which stays on the server.
    mutating func forgetPartialData() {
        tempName = nil
        isDirectPartial = false
        uploadID = nil
        distrustsPartialData = false
        step = .none
        var details = ItemDetails(self)
        details.conflict = item.conflict.flatMap { conflict in
            item.state == .needsDecision
                ? JobItem.ItemConflict(kind: conflict.kind, decision: nil, isAboutOldFile: conflict.isAboutOldFile)
                : nil
        }
        apply(details)
        // Nothing is performed again, so this only says that a clean-up is owed.
        if item.state == .cancelled { wasInterrupted = false }
    }
}

extension TransferQueue {
    /// Reads what an earlier engine has left, once. Call before the first claim.
    func loadPartialData() throws {
        guard partialData == nil else { return }
        var owners = PartialDataOwners()
        for item in try journal.itemsWithPartialData() + journal.itemsOwedCleanUp() { owners.add(item) }
        partialData = owners
    }

    /// Call before an item gets a claim on `keys`. Those without a claim that have data there, above or below lose it in
    /// the journal. False if the queue has halted; then nothing may be written there.
    func disownPartialData(at keys: [ClaimKey]) -> Bool {
        do {
            try loadPartialData()
            let former = partialData?.touched(by: keys).sorted() ?? []
            guard !former.isEmpty else { return true }
            try journal.forgetPartialData(of: former)
            for id in former {
                partialData?.remove(id)
                // A clean-up that waits for its turn or its connection has nothing to do any more.
                for record in active.values where record.leftovers[id] != nil {
                    record.leftovers[id] = nil
                    dropIfEnded(record)
                }
            }
            return true
        } catch {
            halt(error)
            return false
        }
    }

    /// `failed` without the data that can be somebody else's by now. For items that are to be performed again.
    func withOwnPartialData(_ failed: [TransferItem]) throws -> [TransferItem] {
        try loadPartialData()
        var owners = PartialDataOwners()
        return failed.map { item in
            guard item.dependsOnDestination else { return item }
            let keys = item.claimKeys
            // Any other claim has made the item forget its data already, so this is only a safeguard.
            let isFree = keys.allSatisfy { claims[$0].map { $0.owner == item.item.id } ?? true }
            if isFree, owners.touched(by: keys).isEmpty {
                owners.add(item)
                return item
            }
            var item = item
            item.forgetPartialData()
            return item
        }
    }

    /// Call in the step in which `items` have become pending again: from now on their claims protect their data. One
    /// that has only a decision gets no claim, like any item that the user has just answered for. One that finds its
    /// place taken loses its data: it cannot be told whose it is.
    func claimPartialData(of items: [TransferItem], in record: ActiveJob) throws {
        for item in items { partialData?.remove(item.item.id) }
        for item in items where item.reliesOnDestination {
            let hasClaim = claimDestination(of: item.item.id, in: record)
            if let haltError { throw haltError }
            if !hasClaim { try forgetPartialData(of: [(item.item.id, record)]) }
        }
    }

    /// Of items in memory, live or with a clean-up that is owed, none of which has a run. The journal first, then
    /// memory. Their claims go too.
    func forgetPartialData(of items: [(id: JobItemID, record: ActiveJob)]) throws {
        guard !items.isEmpty else { return }
        do {
            try journal.forgetPartialData(of: items.map(\.id))
        } catch {
            halt(error)
            throw error
        }
        for (id, record) in items {
            if record.leftovers.removeValue(forKey: id) == nil { record.items[id]?.forgetPartialData() }
            dropClaim(of: id, in: record)
            dropIfEnded(record)
        }
    }

    /// What `ItemWork.willReplaceFolder` does for the item `id`. Throws if another item writes there now: to wait for it
    /// could be a wait for ever. The others would take what comes into the new folder for their own, above all a move
    /// that only has to remove its source.
    func willReplaceFolder(_ folder: Location, by id: JobItemID) throws {
        if let haltError { throw haltError }
        let key = ClaimKey(folder)
        func isInside(_ item: TransferItem) -> Bool {
            item.item.id != id && item.target.map { key.holds(ClaimKey($0)) } == true
        }
        for record in active.values {
            let running = record.runs.flatMap(\.items).map { record.items[$0.item.id] ?? $0 }
            if (running + [record.beingCleanedUp].compactMap(\.self)).contains(where: isInside) {
                throw VFSError.replacedIsInUse
            }
        }
        var inside: [(id: JobItemID, record: ActiveJob)] = []
        for record in active.values {
            for item in record.items.values
            where !item.item.state.isTerminal && item.dependsOnDestination && isInside(item) {
                inside.append((item.item.id, record))
            }
            for item in record.leftovers.values where isInside(item) { inside.append((item.item.id, record)) }
        }
        try forgetPartialData(of: inside)
        if !disownPartialData(at: [key]), let haltError { throw haltError }
    }
}
