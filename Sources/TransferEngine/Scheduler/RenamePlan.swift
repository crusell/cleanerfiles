import EngineProtocol
import VFS

/// The order of the items of one batch rename (transfers.md section 20.3). An item whose new name another one holds waits
/// until that one has left it. Each cycle has one item that leaves its name first, for a temporary one.
///
/// Names are compared without regard to case and Unicode form, unless an item holds exactly the new name. Where the file
/// system tells such names apart, an item may wait for nothing, or go through a temporary name without need.
struct RenamePlan {
    /// The item that holds the new name of each item, if one does.
    private var holders: [JobItemID: JobItemID] = [:]
    private var waiters: [JobItemID: [JobItemID]] = [:]
    private var breakers: Set<JobItemID> = []
    /// Two new names differ only in case.
    private let namesCollide: Bool
    private var failed: Set<JobItemID> = []

    /// `items` are all those of the job that the journal still has. One that is missing was done long ago.
    init(_ items: [TransferItem]) {
        typealias Rename = (id: JobItemID, old: FileName, new: FileName)
        let renames = items.compactMap { item -> Rename? in
            guard let old = item.item.source?.path.components.last,
                let new = item.item.destination?.path.components.last
            else { return nil }
            return (item.item.id, old, new)
        }
        let byName = Dictionary(renames.map { ($0.old, $0.id) }) { first, _ in first }
        let byFoldedName = Dictionary(grouping: renames) { FoldedName($0.old) }
        for rename in renames {
            var holder = byName[rename.new]
            if holder == nil, let similar = byFoldedName[FoldedName(rename.new)],
                !similar.contains(where: { $0.id == rename.id })
            {
                holder = (similar.first { $0.old.isEquivalent(to: rename.new) } ?? similar.first)?.id
            }
            guard let holder, holder != rename.id else { continue }
            holders[rename.id] = holder
            waiters[holder, default: []].append(rename.id)
        }
        namesCollide = Set(renames.map { FoldedName($0.new) }).count < renames.count
        for item in items { note(item) }
        findCycles(among: renames.map(\.id))
    }

    private mutating func findCycles(among ids: [JobItemID]) {
        var visited: Set<JobItemID> = []
        for start in ids {
            var path: [JobItemID] = []
            var next: JobItemID? = start
            while let id = next, visited.insert(id).inserted {
                path.append(id)
                next = holders[id]
            }
            // Otherwise it ends at a free name, or at an item of an earlier path.
            if let id = next, let first = path.firstIndex(of: id), let breaker = path[first...].min() {
                breakers.insert(breaker)
            }
        }
    }

    /// Call when the state of an item has changed.
    mutating func note(_ item: TransferItem) {
        if item.item.state.isTerminal, item.item.state != .done {
            failed.insert(item.item.id)
        } else {
            failed.remove(item.item.id)
        }
    }

    /// Those that wait for the item.
    func waiters(of id: JobItemID) -> [JobItemID] { waiters[id] ?? [] }

    /// `live` are the items of the job that have not ended.
    func turn(of id: JobItemID, among live: [JobItemID: TransferItem]) -> RenameTurn {
        var turn = RenameTurn()
        turn.namesCollide = namesCollide
        turn.breaksCycle = breakers.contains(id)
        if let holder = holders[id] {
            if failed.contains(holder) {
                turn.holder = .failed
            } else if let item = live[holder], !item.isParked {
                turn.holder = .waiting
            }
        }
        return turn
    }

    func mayStart(_ item: TransferItem, among live: [JobItemID: TransferItem]) -> Bool {
        let turn = turn(of: item.item.id, among: live)
        return turn.holder != .waiting || turn.breaksCycle && !item.isParked
    }

    /// The others of the cycle that `breaker` breaks, from the one that holds its new name on.
    func cycle(of breaker: JobItemID) -> [JobItemID] {
        guard breakers.contains(breaker) else { return [] }
        return Array(sequence(first: breaker) { holders[$0].flatMap { $0 == breaker ? nil : $0 } }.dropFirst())
    }
}

extension TransferItem {
    /// The file of a batch rename has its temporary name, or can have it.
    var holdsTemporaryName: Bool { item.action == .rename && step == .renamedToTemp }

    /// It is certain that the file has its temporary name, and so has left its old one.
    fileprivate var isParked: Bool {
        holdsTemporaryName && !wasInterrupted && item.state != .running && !item.state.isTerminal
    }
}

extension TransferQueue {
    /// An item has thrown `error`, and fails with it. If its file has a temporary name, it gets the old one back. Where that
    /// is not possible, the item says so, and Retry goes on from there.
    func takeBack(after error: any Error, _ id: JobItemID, of run: Run, on fileSystem: (any FileSystem)?) async {
        guard run.control.stop == nil, !run.hasStalled, !VFSError.isInterruption(error), let fileSystem,
            let item = run.job.items[id], item.holdsTemporaryName,
            // After an error the step stays, and Retry looks where the file is.
            let result = try? await performer.takeBack(item, [], on: fileSystem), result.file == .isBack
        else { return }
        var details = ItemDetails(item)
        details.forgetTemporaryName()
        // Without it the next run finds the file under its old name.
        try? save(details, of: id, in: run.job.job.job.id)
    }

    /// For an item that was cancelled, or that failed and is removed. No run of its job is left. After a cancel the cycle is
    /// taken back as a whole, because the old name of the item can be taken by another one of it.
    func takeBackEnded(
        _ item: TransferItem, of record: ActiveJob, on fileSystem: any FileSystem
    ) async throws -> ParkedFile {
        let others = record.renames?.cycle(of: item.item.id) ?? []
        let cycle = item.item.state == .cancelled ? try others.compactMap { try journal.item($0) } : []
        let result = try await performer.takeBack(item, cycle, on: fileSystem)
        keepDone(cycle.filter { !result.cycle.contains($0.item.id) }, of: record)
        return result.file
    }

    /// The file of the item has its new name after all, although the job was cancelled: its cycle is complete.
    func keepCycle(of id: JobItemID, in record: ActiveJob) {
        guard haltError == nil, let others = record.renames?.cycle(of: id), !others.isEmpty else { return }
        do {
            keepDone(try others.compactMap { try journal.item($0) }, of: record)
        } catch {
            halt(error)
        }
    }

    /// Items that `JobChange.takeBackCycles` has made `cancelled`, and that keep their new names.
    private func keepDone(_ items: [TransferItem], of record: ActiveJob) {
        // Only one that was done says how.
        var renamed = items.filter { $0.item.state == .cancelled && $0.item.wasServerSide }
        guard haltError == nil, !renamed.isEmpty else { return }
        var job = record.job
        for index in renamed.indices { job.correct(&renamed[index], to: .done) }
        do {
            try journal.save(job, items: renamed)
        } catch {
            return halt(error)
        }
        record.job = job
        sendStateChange(of: record)
    }
}

extension JobChange {
    /// For a job that is being cancelled. The clean-up gives the items of a cycle whose first file has its temporary name
    /// their old names back. They count as cancelled from now on, so that nobody takes them for renamed.
    mutating func takeBackCycles(journal: Journal) throws {
        guard let renames = record.renames else { return }
        for (id, item) in record.items where (items[id] ?? item).holdsTemporaryName {
            for other in renames.cycle(of: id) {
                guard let item = try items[other] ?? journal.item(other), item.item.state == .done else { continue }
                takeBackDone(item)
            }
        }
    }
}
