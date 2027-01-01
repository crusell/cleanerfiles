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
    /// Whether each item that has ended is done.
    private var outcomes: [JobItemID: Bool] = [:]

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
        outcomes[item.item.id] = item.item.state.isTerminal ? item.item.state == .done : nil
    }

    /// Those that wait for the item.
    func waiters(of id: JobItemID) -> [JobItemID] { waiters[id] ?? [] }

    /// `live` are the items of the job that have not ended.
    func turn(of id: JobItemID, among live: [JobItemID: TransferItem]) -> RenameTurn {
        var turn = RenameTurn()
        turn.namesCollide = namesCollide
        turn.breaksCycle = breakers.contains(id)
        if let holder = holders[id] {
            if let isDone = outcomes[holder] {
                turn.holder = isDone ? .gone : .failed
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
    /// It is certain that the file has its temporary name, and so has left its old one.
    fileprivate var isParked: Bool {
        step == .renamedToTemp && !wasInterrupted && item.state != .running && !item.state.isTerminal
    }
}

extension TransferQueue {
    /// For a job from the journal. Does nothing for other operations.
    func loadRenames(of record: ActiveJob) throws {
        guard record.renames == nil, case .renameBatch = record.job.job.spec.operation else { return }
        record.renames = RenamePlan(try journal.items(of: record.job.job.id))
    }

    /// An item has thrown `error`, and fails with it. If its file has a temporary name, it gets the old one back. Where that
    /// is not possible, the item says so, and Retry goes on from there.
    func takeBack(after error: any Error, _ id: JobItemID, of run: Run, on fileSystem: (any FileSystem)?) async {
        guard run.control.stop == nil, !run.hasStalled, !VFSError.isInterruption(error), let fileSystem,
            let item = run.job.items[id], item.item.action == .rename, item.step == .renamedToTemp,
            // After an error the step stays, and Retry looks where the file is.
            let file = try? await performer.takeBack(item, [], on: fileSystem), file == .isBack
        else { return }
        var details = ItemDetails(item)
        details.forgetTemporaryName()
        // Without it the next run finds the file under its old name.
        try? save(details, of: id, in: run.job.job.job.id)
    }

    /// For a cancelled item, whose job has no run any more. The cycle is taken back as a whole, because the old name of the
    /// item can be taken by another one of it.
    func takeBackCancelled(
        _ item: TransferItem, of record: ActiveJob, on fileSystem: any FileSystem
    ) async throws -> ParkedFile {
        try loadRenames(of: record)
        let cycle = try (record.renames?.cycle(of: item.item.id) ?? []).compactMap { try journal.item($0) }
        return try await performer.takeBack(item, cycle, on: fileSystem)
    }
}
