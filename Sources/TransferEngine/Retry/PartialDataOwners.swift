import EngineProtocol
import VFS

/// The items without a claim, of all jobs, that have something at their destination which their next run would go on
/// with, delete, trust or replace: those that failed, and those of jobs of an earlier queue that this one has not
/// loaded. The queue has to know when another item writes there.
struct PartialDataOwners {
    private var keys: [JobItemID: [ClaimKey]] = [:]
    /// By each location where the item has written.
    private var owners: [ClaimKey: Set<JobItemID>] = [:]
    /// By each folder above those.
    private var below: [ClaimKey: Set<JobItemID>] = [:]

    var isEmpty: Bool { keys.isEmpty }

    /// Does nothing for an item to which it does not matter who writes there.
    mutating func add(_ item: TransferItem) {
        let id = item.item.id
        guard item.dependsOnDestination, keys[id] == nil else { return }
        let own = item.claimKeys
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
        tempName != nil || isDirectPartial || step != .none && step != .madeFolder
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
    /// is an orphaned file, which the next item with that name asks about.
    mutating func forgetPartialData() {
        tempName = nil
        isDirectPartial = false
        step = .none
        var details = ItemDetails(self)
        details.conflict = item.conflict.flatMap { conflict in
            item.state == .needsDecision
                ? JobItem.ItemConflict(kind: conflict.kind, decision: nil, isAboutOldFile: conflict.isAboutOldFile)
                : nil
        }
        apply(details)
    }
}

extension TransferQueue {
    /// Reads what an earlier engine has left, once. Call before the first claim.
    func loadPartialData() throws {
        guard partialData == nil else { return }
        var owners = PartialDataOwners()
        for item in try journal.itemsWithPartialData() { owners.add(item) }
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
            for id in former { partialData?.remove(id) }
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
    /// that has only a decision gets no claim, like any item that the user has just answered for.
    func claimPartialData(of items: [TransferItem], in record: ActiveJob) throws {
        for item in items { partialData?.remove(item.item.id) }
        for item in items where item.reliesOnDestination { _ = claimDestination(of: item.item.id, in: record) }
        if let haltError { throw haltError }
    }
}
