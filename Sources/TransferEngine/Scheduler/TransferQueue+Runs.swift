import EngineProtocol
import Foundation
import VFS

/// One item, or a batch of small files, that performs in one task and one slot. Used only on the queue's actor.
final class Run {
    typealias ID = Int

    struct Result {
        var state: JobItem.State
        var error: VFSError?
        var bytesDone: UInt64
    }

    /// Increases in the order in which runs start.
    let id: ID
    let job: ActiveJob
    /// As they were when the run started. A run that was held has only its current one left.
    var items: [TransferItem]
    let phase: ItemWork.Phase
    let lane: Lane
    let control: RunControl
    var task: Task<Void, Never>?
    /// Cancels `task` if the performer does not react to a pause.
    var pauseLimit: Task<Void, Never>?
    /// Of the items that were performed. The journal gets them together when the run ends.
    var results: [JobItemID: Result] = [:]
    /// The performer blocks in the middle of its item, and the run has given its slots back.
    var isHeld = false

    init(id: ID, job: ActiveJob, items: [TransferItem], phase: ItemWork.Phase, lane: Lane, control: RunControl) {
        self.id = id
        self.job = job
        self.items = items
        self.phase = phase
        self.lane = lane
        self.control = control
    }

    var priority: JobPriorityClass { job.job.job.priorityClass }
}

/// Who writes to a destination.
struct Claim {
    let owner: JobItemID
    /// Items that wait until the destination is free, with their jobs.
    var parked: [JobItemID: JobID] = [:]
}

extension TransferQueue {
    // MARK: Starting

    /// Starts everything that can start now (transfers.md section 4.2). Called after every event.
    func schedule() {
        guard haltError == nil else { return }
        let waiting = active.values.filter {
            let state = $0.job.job.state
            return state != .paused && !state.isTerminal && (!$0.ready.isEmpty || !$0.runs.isEmpty)
        }.sorted {
            let (a, b) = ($0.job.job, $1.job.job)
            return (a.priorityClass.rank, a.queuePosition) < (b.priorityClass.rank, b.queuePosition)
        }
        let interactive = waiting.prefix { $0.job.job.priorityClass == .interactive }
        guard startItems(of: interactive) else { return }
        let reserved = makeWay(for: interactive)
        guard startItems(of: waiting.dropFirst(interactive.count), reserved: reserved) else { return }
        for record in active.values where record.job.job.state == .running && needsOnlyLostConnections(record) {
            commit(record) { try $0.job.move(to: .waitingForConnection, at: clock.date()) }
        }
    }

    /// Leaves `reserved` transfer slots free. False if the queue has halted.
    private func startItems(of records: ArraySlice<ActiveJob>, reserved: [FileSystemID: Int] = [:]) -> Bool {
        for record in records {
            let priority = record.job.job.priorityClass
            for run in record.runs where run.isHeld && ledger.hasGlobalSlot(for: priority) {
                guard goOn(run) else { return false }
            }
            while ledger.hasGlobalSlot(for: priority) {
                let taken = record.ready.take(
                    from: { isOpen($0, reserved: reserved) }, claim: { claimDestination(of: $0, in: record) })
                guard let taken else { break }
                if !taken.isEmpty { guard start(taken, of: record) else { return false } }
            }
        }
        return true
    }

    private func isOpen(_ lane: Lane, reserved: [FileSystemID: Int]) -> Bool {
        lane.fileSystems.allSatisfy { id in
            let status = sessions.status(of: id)
            let limit = status.transferSlots.map { $0 - reserved[id, default: 0] }
            return status.isConnected && ledger.hasTransferSlot(on: id, limit: limit)
        }
    }

    func isConnected(_ fileSystems: Set<FileSystemID>) -> Bool {
        fileSystems.allSatisfy { sessions.status(of: $0).isConnected }
    }

    /// Everything that the job has left to do needs a connection that is not there (transfers.md section 2.4).
    func needsOnlyLostConnections(_ record: ActiveJob) -> Bool {
        guard record.runs.isEmpty, record.lister == nil || record.expansion?.isWaitingForRoom == true,
            !record.ready.lanes.contains(where: { isConnected($0.fileSystems) }),
            !record.listerWaits || !isConnected(record.fileSystems)
        else { return false }
        var isWaiting = record.listerWaits
        for item in record.items.values where !item.item.state.isTerminal {
            // These wait for the user, or for other items.
            if item.item.state == .needsDecision { continue }
            if item.item.state == .awaitingChildren, !record.order.mayFinish(item.item.id) { continue }
            if isConnected(Lane(item).fileSystems) { return false }
            isWaiting = true
        }
        return isWaiting
    }

    /// Stops runs of lower classes for interactive items that lack only a transfer slot (transfers.md section 4.2).
    ///
    /// Returns the slots, free now or soon, that only those items may take. Without this, an item that needs two could
    /// lose the first while it waits for the second, and would stop runs again and again.
    private func makeWay(for records: ArraySlice<ActiveJob>) -> [FileSystemID: Int] {
        guard ledger.hasGlobalSlot(for: .interactive) else { return [:] }
        var reserved: [FileSystemID: Int] = [:]
        // For one item of each lane. When that one has started, this looks at the next.
        for lane in records.flatMap(\.ready.lanes) where isConnected(lane.fileSystems) {
            // Without those that make way already.
            let staying = runs.filter { !$0.isHeld && $0.control.stop == nil }.sorted { $0.id > $1.id }
            let free = lane.fileSystems.reduce(into: [FileSystemID: Int]()) { free, id in
                guard let slots = sessions.status(of: id).transferSlots else { return }
                free[id] = slots - reserved[id, default: 0] - staying.count { $0.lane.fileSystems.contains(id) }
            }
            // Below zero after the limit of a connection was lowered: one stop would not free a slot.
            guard free.values.allSatisfy({ $0 >= 0 }) else { continue }
            let full = Set(free.filter { $0.value == 0 }.keys)
            if !full.isEmpty {
                let candidates = staying.filter { $0.priority != .interactive && canResume($0) }
                let stopped: [Run]
                if let one = candidates.first(where: { full.isSubset(of: $0.lane.fileSystems) }) {
                    stopped = [one]
                } else {
                    stopped = full.compactMap { id in candidates.first { $0.lane.fileSystems.contains(id) } }
                    guard stopped.count == full.count else { continue }
                }
                for run in stopped { pause(run) }
            }
            for id in free.keys { reserved[id, default: 0] += 1 }
        }
        return reserved
    }

    private func canResume(_ run: Run) -> Bool {
        guard let source = run.lane.source, let destination = run.lane.destination else { return false }
        return run.items.allSatisfy { $0.item.kind == .file && $0.item.action == .copy }
            && sessions.status(of: source).canResumeRead && sessions.status(of: destination).canResumeWrite
    }

    /// False if the queue has halted.
    private func start(_ ids: [JobItemID], of record: ActiveJob) -> Bool {
        let isFinish = record.items[ids[0]]?.item.state == .awaitingChildren
        let isSaved = commit(record) { change in
            try change.startJob(at: clock.date())
            // A directory stays `awaitingChildren` while it is finished.
            if !isFinish { for id in ids { try change.update(id) { $0.state = .running } } }
        }
        guard isSaved else { return false }

        let items = ids.compactMap { record.items[$0] }
        let lane = Lane(items[0])
        lastRunID += 1
        let id = lastRunID
        let isLocal = lane.fileSystems.allSatisfy { $0 == .local }
        let onHold: @Sendable () -> Void = { Task { await self.beganToHold(id) } }
        // A held run takes its slots back without asking for those of a connection, so only a local one may hold.
        let control = RunControl(speedLimit: isLocal ? nil : speedLimit, onHold: isLocal ? onHold : nil)
        let run = Run(
            id: id, job: record, items: items, phase: isFinish ? .finish : .start, lane: lane, control: control)
        ledger.take(run.priority, on: lane.fileSystems)
        record.runs.append(run)
        for id in ids { runOfItem[id] = run }
        run.task = Task { await self.work(on: run) }
        return true
    }

    // MARK: Running

    /// The task of a run.
    private func work(on run: Run) async {
        var opened: [FileSystemID: TransferSession] = [:]
        do {
            for fileSystem in [run.lane.source, run.lane.destination].compactMap(\.self)
            where opened[fileSystem] == nil && run.control.stop == nil {
                opened[fileSystem] = try await sessions.openTransferSession(fileSystem)
            }
            for item in run.items {
                // The other items have left a run that was held.
                if run.control.stop != nil || run.control.hasHeld { break }
                run.control.bytesDone = item.item.bytesDone
                let work = ItemWork(
                    item: item, phase: run.phase, source: run.lane.source.flatMap { opened[$0]?.fileSystem },
                    destination: run.lane.destination.flatMap { opened[$0]?.fileSystem }, control: run.control)
                do {
                    try await perform(work)
                    record(nil, for: item, of: run)
                } catch {
                    record(error, for: item, of: run)
                }
                // The session is lost, even if the connection is there again by now.
                if run.results[item.item.id]?.state == .waitingForConnection { break }
            }
        } catch {
            // Ends one item, so that this does not go on for ever.
            run.control.bytesDone = run.items[0].item.bytesDone
            record(error, for: run.items[0], of: run)
        }
        for session in opened.values { await session.close() }
        ended(run)
    }

    /// Judged now: a stop that is requested later says nothing about this item.
    private func record(_ error: (any Error)?, for item: TransferItem, of run: Run) {
        let outcome = Self.outcome(
            of: error, stop: run.control.stop, phase: run.phase, isExpanded: item.isExpanded,
            isConnected: isConnected(run.lane.fileSystems))
        run.results[item.item.id] = Run.Result(
            state: outcome.state, error: outcome.error, bytesDone: run.control.bytesDone)
    }

    /// The state of an item whose performer has returned, or has thrown `error`. `isConnected` is for all the file
    /// systems of the item.
    static func outcome(
        of error: (any Error)?, stop: RunControl.Stop?, phase: ItemWork.Phase, isExpanded: Bool,
        isConnected: Bool
    ) -> (state: JobItem.State, error: VFSError?) {
        guard let error else { return (phase == .start && isExpanded ? .awaitingChildren : .done, nil) }
        // Before the error, because each backend reports a cancelled task in its own way, some as a lost connection.
        if stop != nil { return (unperformed(phase), nil) }
        if !isConnected, (error as? VFSError)?.canMeanLostConnection == true {
            // A directory that waits to be finished stays as it is.
            return (phase == .start ? .waitingForConnection : unperformed(phase), nil)
        }
        return (.failed, VFSError(recording: error))
    }

    /// The state of an item that has to be performed again.
    private static func unperformed(_ phase: ItemWork.Phase) -> JobItem.State {
        phase == .start ? .pending : .awaitingChildren
    }

    /// The task has done its work. Only now are its slots and destinations free.
    private func ended(_ run: Run) {
        run.pauseLimit?.cancel()
        run.job.runs.removeAll { $0 === run }
        if !run.isHeld { ledger.release(run.priority, on: run.lane.fileSystems) }
        save(run, leaving: run.items)
        dropIfEnded(run.job)
        schedule()
    }

    /// Saves what became of the items of a run. It has nothing more to do with those that are `leaving`.
    private func save(_ run: Run, leaving: [TransferItem]) {
        for item in leaving { runOfItem[item.item.id] = nil }
        let isConnected = self.isConnected(run.lane.fileSystems)
        // An item that ended while its task was stopping keeps the state it has.
        commit(run.job) { change in
            for item in run.items {
                let result =
                    run.results[item.item.id]
                    ?? Run.Result(state: Self.unperformed(run.phase), error: nil, bytesDone: item.item.bytesDone)
                try change.settle(item.item.id, result, isConnected: isConnected)
            }
        }
        for item in leaving {
            releaseClaim(of: item, in: run.job)
            // A directory whose finish was interrupted has not changed.
            offer(item.item.id, of: run.job)
        }
    }

    // MARK: Stopping

    /// The run ends when its performer has reacted.
    func stop(_ run: Run) {
        // In this order: cancelling the task does not wake a performer that holds.
        run.control.request(.cancel)
        run.task?.cancel()
    }

    /// The run ends or holds at its next chunk boundary. If it does neither within 1 s, its task is cancelled.
    func pause(_ run: Run) {
        guard run.control.stop == nil else { return }
        run.control.request(.pause)
        run.pauseLimit = Task {
            do { try await clock.sleep(.seconds(1)) } catch { return }
            if !Task.isCancelled, !run.control.isHolding { run.task?.cancel() }
        }
    }

    /// The performer blocks in the middle of an item that could not continue after its task had ended (transfers.md
    /// section 5). The run keeps its task and the destination, but nothing that others could use meanwhile.
    private func beganToHold(_ id: Run.ID) {
        guard haltError == nil, let run = runs.first(where: { $0.id == id }), !run.isHeld, run.control.isHolding,
            let current = run.items.first(where: { run.results[$0.item.id] == nil })
        else { return }
        if run.task?.isCancelled == true {
            // Its second was over just before. The item cannot go on in a cancelled task.
            run.control.request(.cancel)
            return
        }
        run.pauseLimit?.cancel()
        run.isHeld = true
        ledger.release(run.priority, on: run.lane.fileSystems)
        run.results[current.item.id] = Run.Result(
            state: Self.unperformed(run.phase), error: nil, bytesDone: run.control.bytesDone)
        save(run, leaving: run.items.filter { $0.item.id != current.item.id })
        run.items = [current]
        run.results = [:]
        schedule()
    }

    /// Continues a held run. There must be a global slot. False if the queue has halted.
    private func goOn(_ run: Run) -> Bool {
        let isSaved = commit(run.job) { change in
            try change.startJob(at: clock.date())
            if run.phase == .start { try change.update(run.items[0].item.id) { $0.state = .running } }
        }
        guard isSaved else { return false }
        ledger.take(run.priority, on: run.lane.fileSystems)
        run.isHeld = false
        run.control.resume()
        return true
    }

    // MARK: Destinations

    /// Two items never write to one destination at the same time (transfers.md section 4.1). An item that starts again
    /// has its claim already. If this is false, the item is parked until the destination is free.
    private func claimDestination(of id: JobItemID, in record: ActiveJob) -> Bool {
        guard let destination = record.items[id]?.item.destination else { return true }
        guard let claim = claims[destination] else {
            claims[destination] = Claim(owner: id)
            return true
        }
        if claim.owner == id { return true }
        claims[destination]?.parked[id] = record.job.job.id
        return false
    }

    /// Call when an item has ended and when a run has ended. The claim stays until both are true, because a stopped
    /// task can still be deleting its temporary file, whose name comes from the destination.
    ///
    /// A directory that waits for its children writes nothing, and claims its destination again to be finished. If it
    /// kept the claim, a second directory for the same destination could wait for it while its own children leave the
    /// lister no room to list the first.
    func releaseClaim(of item: TransferItem, in record: ActiveJob) {
        let id = item.item.id
        guard let destination = item.item.destination, let claim = claims[destination], claim.owner == id,
            runOfItem[id] == nil
        else { return }
        if let state = record.items[id]?.item.state, !state.isTerminal, state != .awaitingChildren { return }
        claims[destination] = nil
        // In the order of their ids, which is the cheap way to insert them.
        for (parked, job) in claim.parked.sorted(by: { $0.key < $1.key }) {
            if let record = active[job] { offer(parked, of: record) }
        }
    }
}

extension JobChange {
    /// One of its items starts.
    fileprivate mutating func startJob(at date: Date) throws(TransitionError) {
        if job.job.state != .running { try job.move(to: .running, at: date) }
    }

    /// Takes over what a run has reported of an item. Does nothing if the item has ended.
    mutating func settle(_ id: JobItemID, _ result: Run.Result, isConnected: Bool) throws(TransitionError) {
        var state = result.state
        // The connection came back while the run was ending.
        if state == .waitingForConnection, isConnected { state = .pending }
        if state == .pending, job.job.state == .paused { state = .paused }
        try update(id) {
            $0.bytesDone = result.bytesDone
            if state != .failed { $0.state = state }
        }
        if state == .failed { try fail(id, with: result.error) }
    }
}

extension JobPriorityClass {
    fileprivate var rank: Int {
        switch self {
        case .interactive: 0
        case .user: 1
        case .sync: 2
        }
    }
}
