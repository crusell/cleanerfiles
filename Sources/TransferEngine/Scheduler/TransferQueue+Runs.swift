import EngineProtocol
import Foundation
import VFS

/// One item, or a batch of small files, that performs in one task and one slot. Used only on the queue's actor.
final class Run {
    typealias ID = Int

    /// An attempt that ended with an interruption and counts.
    struct FailedAttempt {
        /// How many there are with this one.
        var number: Int
        /// When the next one may start. Nil if there is none.
        var deadline: Duration?
        /// The furthest byte that any of them got to.
        var reached: UInt64
    }

    struct Result {
        var state: JobItem.State
        /// Also of an item that goes on later, after an interruption. Nil leaves the last one as it is.
        var error: VFSError?
        var bytesDone: UInt64
        /// Nil if this was none.
        var attempt: FailedAttempt?
        /// Nil if the performer returned none. What it saved last then stays.
        var details: ItemDetails?
        /// A directory that cannot be renamed, which is copied and removed item by item instead, or one of a sync that
        /// was compared, which is copied item by item.
        var needsExpansion = false
        /// The name at the destination is taken.
        var conflict: ConflictOutcome?
        /// See `TransferItem.wasInterrupted`. Nil if the performer had not begun: then it stays as it is.
        var isInterrupted: Bool?
    }

    /// Increases in the order in which runs start.
    let id: ID
    let job: ActiveJob
    /// As they were when the run started. A run that was held has only its current one left.
    var items: [TransferItem]
    let phase: ItemWork.Phase
    let lane: Lane
    /// All items are files and links that one call of `removeMany` deletes.
    let removesMany: Bool
    /// The transfer slots that it holds on each of its connections. Two if it has a second session, which was decided
    /// when it started.
    let slots: Int
    let control: RunControl
    var task: Task<Void, Never>?
    /// Cancels `task` if the performer does not react to a pause.
    var pauseLimit: Task<Void, Never>?
    /// Cancels `task` when nothing has moved for too long.
    var watchdog: Task<Void, Never>?
    /// The watchdog has done that.
    var hasStalled = false
    /// Of the items that were performed. The journal gets them together when the run ends.
    var results: [JobItemID: Result] = [:]
    /// The items that have saved details. A copy does so before it goes on or starts over.
    var saved: Set<JobItemID> = []
    /// The item that `control` was last made ready for.
    var current: JobItemID?
    /// Of `control.streamedBytes`, what the meter of the job has.
    var measuredBytes: UInt64 = 0
    /// The performer blocks in the middle of its item, and the run has given its slots back.
    var isHeld = false

    init(
        id: ID, job: ActiveJob, items: [TransferItem], phase: ItemWork.Phase, lane: Lane, removesMany: Bool,
        slots: Int, control: RunControl
    ) {
        self.id = id
        self.job = job
        self.items = items
        self.phase = phase
        self.lane = lane
        self.removesMany = removesMany
        self.slots = slots
        self.control = control
    }

    var priority: JobPriorityClass { job.job.job.priorityClass }

    /// What it holds of the transfer slots of a connection with `limit`. Two count as one where there is only one.
    func slots(on fileSystem: FileSystemID, limit: Int) -> Int {
        lane.transferFileSystems.contains(fileSystem) ? SlotLedger.need(slots, limit: limit) : 0
    }
}

/// A name that only one item may write to at a time. Two spellings of one name count as one, although some file systems
/// tell them apart: there they only take turns.
struct ClaimKey: Hashable {
    private let fileSystem: FileSystemID
    private let path: [FoldedName]

    init(_ location: Location) {
        fileSystem = location.fileSystem
        path = location.path.components.map(FoldedName.init)
    }

    /// True also if both are one name.
    func holds(_ other: ClaimKey) -> Bool {
        fileSystem == other.fileSystem && other.path.starts(with: path)
    }

    /// Up to the root.
    var foldersAbove: [ClaimKey] {
        path.indices.map { ClaimKey(fileSystem: fileSystem, path: Array(path[..<$0])) }
    }

    private init(fileSystem: FileSystemID, path: [FoldedName]) {
        self.fileSystem = fileSystem
        self.path = path
    }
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
        guard haltError == nil, !isEnding else { return }
        setRetryTimer()
        for record in active.values { startCleanUp(of: record) }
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
        for record in active.values {
            let job = record.job.job
            // One that had started, and is back in the queue after a restart or a pause, waits like one that runs.
            guard job.state == .running || job.state == .queued && job.startedAt != nil,
                needsOnlyLostConnections(record)
            else { continue }
            commit(record) { change in
                try change.startJob(at: clock.date())
                try change.job.move(to: .waitingForConnection, at: clock.date())
            }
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
                    from: { isOpen($0, reserved: reserved) }, removesMany: canRemoveMany,
                    claim: { claimDestination(of: $0, in: record) })
                guard let taken else { break }
                if !taken.ids.isEmpty { guard start(taken, of: record) else { return false } }
            }
        }
        return true
    }

    private func isOpen(_ lane: Lane, reserved: [FileSystemID: Int]) -> Bool {
        isConnected(lane.fileSystems)
            && lane.transferFileSystems.allSatisfy { id in
                ledger.hasTransferSlots(
                    slots(for: lane), on: id, limit: sessions.status(of: id).transferSlots,
                    reserved: reserved[id, default: 0])
            }
    }

    /// The transfer slots that a run takes on each of its connections: two if it needs a second session.
    private func slots(for lane: Lane) -> Int {
        guard lane.copiesWithin, let id = lane.source else { return 1 }
        return sessions.status(of: id).doesOneThingAtATime ? 2 : 1
    }

    private func canRemoveMany(_ lane: Lane) -> Bool {
        lane.source.map { sessions.status(of: $0).canRemoveMany } ?? false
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
            if item.item.state == .pending, !record.mayStart(item) { continue }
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
            let limits = lane.transferFileSystems.reduce(into: [FileSystemID: Int]()) { limits, id in
                limits[id] = sessions.status(of: id).transferSlots
            }
            let needed = limits.mapValues { SlotLedger.need(slots(for: lane), limit: $0) }
            let free = limits.reduce(into: [FileSystemID: Int]()) { free, entry in
                let (id, limit) = entry
                let used = staying.reduce(0) { $0 + $1.slots(on: id, limit: limit) }
                free[id] = limit - reserved[id, default: 0] - used
            }
            // Below zero after the limit of a connection was lowered: one stop would not free a slot.
            guard free.values.allSatisfy({ $0 >= 0 }) else { continue }
            let missing = needed.merging(free, uniquingKeysWith: -).filter { $0.value > 0 }
            if !missing.isEmpty {
                let candidates = staying.filter { $0.priority != .interactive && canResume($0) }
                guard let stopped = runs(among: candidates, thatFree: missing, limits) else { continue }
                for run in stopped { pause(run) }
            }
            reserved.merge(needed, uniquingKeysWith: +)
        }
        return reserved
    }

    /// The first that frees all of `missing`, or else the first ones that do it together. Nil if they cannot.
    private func runs(
        among candidates: [Run], thatFree missing: [FileSystemID: Int], _ limits: [FileSystemID: Int]
    ) -> [Run]? {
        func freed(by run: Run, _ id: FileSystemID) -> Int { run.slots(on: id, limit: limits[id] ?? 0) }
        if let one = candidates.first(where: { run in missing.allSatisfy { freed(by: run, $0.key) >= $0.value } }) {
            return [one]
        }
        var chosen: [Run] = []
        for (id, count) in missing {
            var left = count
            for run in candidates where left > 0 && freed(by: run, id) > 0 {
                chosen.append(run)
                left -= freed(by: run, id)
            }
            if left > 0 { return nil }
        }
        return chosen
    }

    private func canResume(_ run: Run) -> Bool {
        guard let source = run.lane.source, let destination = run.lane.destination else { return false }
        return run.items.allSatisfy { $0.item.kind == .file && $0.item.action == .copy }
            && sessions.status(of: source).canResumeRead && sessions.status(of: destination).canResumeWrite
    }

    /// False if the queue has halted.
    private func start(_ batch: ReadyItems.Batch, of record: ActiveJob) -> Bool {
        let ids = batch.ids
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
        let control = RunControl(
            speedLimit: isLocal ? nil : speedLimit, now: clock.now, onHold: isLocal ? onHold : nil)
        let run = Run(
            id: id, job: record, items: items, phase: isFinish ? .finish : .start, lane: lane,
            removesMany: batch.removesMany, slots: slots(for: lane), control: control)
        ledger.take(run.priority, on: lane.transferFileSystems, slots: run.slots)
        record.runs.append(run)
        for id in ids { runOfItem[id] = run }
        run.task = Task { await self.work(on: run) }
        watch(run)
        startSampling()
        return true
    }

    // MARK: Running

    /// The task of a run.
    private func work(on run: Run) async {
        var fileSystems: [FileSystemID: any FileSystem] = [:]
        var opened: [TransferSession] = []
        do {
            for id in [run.lane.source, run.lane.destination].compactMap(\.self)
            where fileSystems[id] == nil && run.control.stop == nil {
                if run.lane.usesBrowseSession {
                    fileSystems[id] = try await sessions.browseSession(id)
                } else {
                    let session = try await sessions.openTransferSession(id)
                    opened.append(session)
                    fileSystems[id] = session.fileSystem
                }
            }
            var counterpart: (any FileSystem)?
            if let id = run.lane.counterpart, run.control.stop == nil {
                counterpart = try await sessions.browseSession(id)
            }
            let source = run.lane.source.flatMap { fileSystems[$0] }
            var destination = run.lane.destination.flatMap { fileSystems[$0] }
            if run.slots > 1, let id = run.lane.destination, run.control.stop == nil {
                let second = try await sessions.openSecondTransferSession(id)
                opened.append(second)
                destination = second.fileSystem
            }
            if let held = Self.heldPlace(of: run.job.job.job.spec) {
                destination = destination?.withAccessHeld(at: held)
            }
            if run.removesMany { await removeItems(of: run, on: source) }
            for item in run.items where !run.removesMany {
                // The other items have left a run that was held.
                if run.control.stop != nil || run.control.hasHeld { break }
                begin(item, in: run)
                let (id, job) = (item.item.id, item.item.jobID)
                let work = ItemWork(
                    item: item, phase: run.phase, spec: run.job.job.job.spec, source: source,
                    destination: destination, control: run.control,
                    save: { try await self.save($0, of: id, in: job) },
                    rememberedChoices: run.job.job.rememberedChoices,
                    collidesWithSibling: { try await self.collidesWithSibling(id, of: job, ignoringCase: $0) },
                    isBeingFilled: { try await self.isBeingFilled($0, besides: id) },
                    isMadeByOther: { try await self.isMade($0, besides: id) },
                    willReplaceFolder: { try await self.willReplaceFolder($0, by: id) },
                    isWrittenByOther: { try await self.isWritten(byOtherThan: id, of: job) },
                    hasSkippedChildren: run.phase == .finish && run.job.hasSkippedChildren(id),
                    hasFailedChildren: run.phase == .finish && run.job.hasFailedChildren(id),
                    quarantinesDownloads: quarantinesDownloads,
                    resumesAutomatically: resumesAutomatically || run.job.stoppedInOrder.contains(id),
                    hasTwoSessions: run.slots > 1,
                    renameTurn: run.job.renames?.turn(of: id, among: run.job.items) ?? RenameTurn(),
                    sync: run.job.job.sync, counterpart: counterpart)
                do {
                    let details = try await performer.perform(work)
                    record(nil, details, for: item, of: run)
                } catch {
                    await takeBack(after: error, id, of: run, on: source)
                    record(error, for: item, of: run)
                }
                // The session can be lost, even if the connection is there again by now. On a full disk the others
                // would fail too. And after a stall the task is cancelled.
                if run.results[item.item.id]?.endsRun == true || run.hasStalled { break }
            }
        } catch {
            // Ends one item, so that this does not go on for ever.
            begin(run.items[0], in: run)
            record(error, for: run.items[0], of: run, isPerformed: false)
        }
        for session in opened { await session.close() }
        ended(run)
    }

    /// The name under which a promised item arrives. A promise has one source.
    private static func heldPlace(of spec: JobSpec) -> VFSPath? {
        guard spec.destinationIsHeld == true, case .copy(let sources, let directory) = spec.operation,
            let name = sources.first?.finalName
        else { return nil }
        return try? directory.path.appending(name)
    }

    /// Performs a run that `removesMany`. After an earlier stop there may be no session, and nothing is done.
    private func removeItems(of run: Run, on fileSystem: (any FileSystem)?) async {
        guard run.control.stop == nil, let fileSystem else { return }
        let result: Result<[JobItemID: VFSError], any Error>
        do {
            result = .success(try await performer.removeMany(run.items, on: fileSystem))
        } catch {
            result = .failure(error)
        }
        for item in run.items {
            begin(item, in: run)
            switch result {
            case .success(let failed): record(failed[item.item.id], for: item, of: run)
            case .failure(let error): record(error, for: item, of: run)
            }
        }
    }

    private func begin(_ item: TransferItem, in run: Run) {
        measure(run)
        run.current = item.item.id
        run.measuredBytes = 0
        // After a restart of the engine only the journal says how far the item got.
        run.control.begin(
            bytesDone: item.item.bytesDone, reached: run.job.reached[item.item.id] ?? item.item.bytesDone)
    }

    /// The journal first, then memory. Throws if the item has ended or the queue has halted. Only of a cancelled item
    /// that is still to be cleaned up are the details saved all the same.
    func save(_ details: ItemDetails, of id: JobItemID, in job: JobID) throws {
        if let haltError { throw haltError }
        guard let record = active[job] else { throw CancellationError() }
        guard record.items[id]?.item.state.isTerminal == false else {
            saveLeftover(details, of: id, in: record)
            throw haltError ?? CancellationError()
        }
        try change(record) { $0.save(details, of: id) }
        runOfItem[id]?.saved.insert(id)
        if details.step == .continuing, let target = record.items[id]?.target {
            record.writers?[ClaimKey(target)] = id
        }
    }

    /// Judged now: a stop that is requested later says nothing about this item. `isPerformed` is false if there was no
    /// session for it.
    private func record(
        _ error: (any Error)?, _ details: ItemDetails? = nil, for item: TransferItem, of run: Run,
        isPerformed: Bool = true
    ) {
        var error = error
        if error is NeedsExpansion {
            let mayExpand = item.item.action == .moveByRename || item.item.action == .copy && item.expectation != nil
            if item.item.kind != .directory || !mayExpand || run.job.expansion == nil {
                error = VFSError.unsupported(operation: "rename")
            } else if run.control.stop == nil {  // after a stop the rename is tried again
                run.results[item.item.id] = Run.Result(
                    state: .pending, error: nil, bytesDone: run.control.bytesDone, needsExpansion: true,
                    isInterrupted: false)
                return
            }
        }
        if let conflict = error as? ConflictOutcome, run.phase == .start, run.control.stop == nil {
            run.results[item.item.id] = Run.Result(
                state: conflict.state, error: nil, bytesDone: run.control.bytesDone, conflict: conflict,
                isInterrupted: false)
            return
        }
        // Whatever the cancelled call says.
        if error != nil, run.hasStalled { error = VFSError.timedOut }
        let isFromArchive = if case .archive = run.lane.source { true } else { false }
        let outcome = Self.outcome(
            of: error, stop: run.control.stop, phase: run.phase, isExpanded: item.isExpanded,
            isConnected: isConnected(run.lane.fileSystems), isPerformed: isPerformed, isFromArchive: isFromArchive)
        var result = Run.Result(
            state: outcome.state, error: outcome.error, bytesDone: run.control.bytesDone, details: details)
        if isPerformed {
            result.isInterrupted =
                error.map { run.control.stop != nil || VFSError(recording: $0).isInterruption } ?? false
        }
        // It waits for the rest of its cycle.
        if item.item.action == .rename, details?.step == .renamedToTemp { result.state = Self.unperformed(run.phase) }
        if outcome.isAttempt { count(&result, for: item, of: run) }
        noteStop(of: item.item.id, in: run)
        run.results[item.item.id] = result
    }

    /// An item that did not get to its partial data in this run leaves it as it was, and so the reason too.
    private func noteStop(of id: JobItemID, in run: Run) {
        guard run.saved.contains(id) else { return }
        if run.control.stop == .pause, !run.hasStalled {
            run.job.stoppedInOrder.insert(id)
        } else {
            run.job.stoppedInOrder.remove(id)
        }
    }

    /// The state of an item that has to be performed again.
    static func unperformed(_ phase: ItemWork.Phase) -> JobItem.State {
        phase == .start ? .pending : .awaitingChildren
    }

    /// The task has done its work. Only now are its slots and destinations free.
    private func ended(_ run: Run) {
        run.pauseLimit?.cancel()
        run.watchdog?.cancel()
        measure(run)
        run.job.runs.removeAll { $0 === run }
        if !run.isHeld { ledger.release(run.priority, on: run.lane.transferFileSystems, slots: run.slots) }
        save(run, leaving: run.items)
        // A directory of the run can be to list.
        startLister(of: run.job)
        offerProgress(of: run.job)
        dropIfEnded(run.job)
        schedule()
        stopSamplingIfIdle()
    }

    /// Saves what became of the items of a run. It has nothing more to do with those that are `leaving`.
    private func save(_ run: Run, leaving: [TransferItem]) {
        for item in leaving { runOfItem[item.item.id] = nil }
        let isConnected = self.isConnected(run.lane.fileSystems)
        let findsDiskFull = run.results.values.contains { $0.findsDiskFull } && run.job.job.job.state != .paused
        // An item that ended while its task was stopping keeps the state it has.
        commit(run.job) { change in
            // First, so that the job does not end and the rest of the batch pauses too.
            if findsDiskFull, !change.job.job.state.isTerminal {
                try change.job.move(to: .paused, at: clock.date(), pauseReason: .destinationFull)
            }
            for item in run.items {
                let result =
                    run.results[item.item.id]
                    ?? Run.Result(state: Self.unperformed(run.phase), error: nil, bytesDone: item.item.bytesDone)
                try change.settle(item.item.id, result, isConnected: isConnected)
                guard result.needsExpansion else { continue }
                if item.item.action == .copy {
                    change.handOver(item.item.id)
                } else {
                    try change.copyInstead(item.item.id)
                }
            }
        }
        for item in leaving {
            settleLeftover(item.item.id, after: run)
            releaseClaim(of: item.item.id, in: run.job)
            // A directory whose finish was interrupted has not changed.
            offer(item.item.id, of: run.job)
        }
        if findsDiskFull { stopWork(of: run.job) }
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
        if isEnding || run.task?.isCancelled == true {
            // Nobody would resume it, or its second was over just before. The item cannot go on in a cancelled task.
            stop(run)
            return
        }
        run.pauseLimit?.cancel()
        run.isHeld = true
        ledger.release(run.priority, on: run.lane.transferFileSystems, slots: run.slots)
        run.results[current.item.id] = Run.Result(
            state: Self.unperformed(run.phase), error: nil, bytesDone: run.control.bytesDone, isInterrupted: true)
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
        ledger.take(run.priority, on: run.lane.transferFileSystems, slots: run.slots)
        run.isHeld = false
        run.control.resume()
        return true
    }

    // MARK: Destinations

    /// Two items never write to one destination, or to its temporary names, at the same time (transfers.md section
    /// 4.1). An item that starts again has its claims already. If this is false, the item is parked until the location
    /// that it lacks is free. False also if the queue has halted.
    func claimDestination(of id: JobItemID, in record: ActiveJob) -> Bool {
        let keys = record.items[id]?.claimKeys ?? []
        // All of them or none.
        if let taken = keys.first(where: { claims[$0].map { $0.owner != id } ?? false }) {
            claims[taken]?.parked[id] = record.job.job.id
            return false
        }
        // The finish of a directory writes nothing into it, and comes after each of its children that failed.
        if record.items[id]?.item.state != .awaitingChildren, !disownPartialData(at: keys) { return false }
        claim(keys, for: id, in: record)
        return true
    }

    /// None of `keys` belongs to another item.
    func claim(_ keys: [ClaimKey], for id: JobItemID, in record: ActiveJob) {
        for key in keys where claims[key] == nil {
            claims[key] = Claim(owner: id)
            record.claimed[id, default: []].append(key)
        }
    }

    /// Call when an item has ended, when a run has ended and when a clean-up has ended. The claim stays until all of
    /// them are true: a stopped task can still write to its temporary file, whose name comes from the destination, and
    /// what a cancelled item has left there is deleted only after that.
    ///
    /// A directory that waits for its children writes nothing, and claims its destination again to be finished. If it
    /// kept the claim, a second directory for the same destination could wait for it while its own children leave the
    /// lister no room to list the first.
    ///
    /// An item that waits for a decision, or that keep both has given another name, has not written anything either,
    /// unless its temporary file is still there.
    func releaseClaim(of id: JobItemID, in record: ActiveJob) {
        guard let keys = record.claimed[id], runOfItem[id] == nil, record.leftovers[id] == nil else { return }
        if let item = record.items[id], !item.item.state.isTerminal, item.item.state != .awaitingChildren {
            let mayGo = item.item.state == .needsDecision || item.claimKeys != keys
            // One with a temporary name waits for others of its batch, which can need what counts as the same name.
            guard item.holdsTemporaryName || mayGo && !item.hasPartialData && item.step == .none else { return }
        }
        dropClaim(of: id, in: record)
    }

    /// Also if the item has not ended. Does nothing without a claim.
    func dropClaim(of id: JobItemID, in record: ActiveJob) {
        guard let keys = record.claimed.removeValue(forKey: id) else { return }
        let freed = keys.compactMap { claims.removeValue(forKey: $0) }
        // In the order of their ids, which is the cheap way to insert them.
        for (parked, job) in freed.flatMap(\.parked).sorted(by: { $0.key < $1.key }) {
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
    mutating func settle(_ id: JobItemID, _ result: Run.Result, isConnected: Bool) throws {
        if let isInterrupted = result.isInterrupted { note(isInterrupted: isInterrupted, id) }
        if let conflict = result.conflict {
            try update(id) { $0.bytesDone = result.bytesDone }
            return try settle(id, conflict, isConnected: isConnected)
        }
        var state = result.state
        // The connection came back while the run was ending.
        if state == .waitingForConnection, isConnected { state = .pending }
        if state == .pending, job.job.state == .paused { state = .paused }
        if let details = result.details { save(details, of: id) }
        if state == .failed, let item = liveItem(id), item.holdsTemporaryName, !isNotFound(result.error) {
            var details = ItemDetails(item)
            details.warn(ItemWarning.keptTemporaryName)
            save(details, of: id)
        }
        if let attempt = result.attempt { count(attempt, of: id) }
        try update(id) {
            $0.bytesDone = result.bytesDone
            if state != .failed {
                $0.state = state
                if let error = result.error { $0.lastError = error }
            }
        }
        if state == .failed { try fail(id, with: result.error) }
    }
}

private func isNotFound(_ error: VFSError?) -> Bool { if case .notFound? = error { true } else { false } }

extension JobPriorityClass {
    fileprivate var rank: Int {
        switch self {
        case .interactive: 0
        case .user: 1
        case .sync: 2
        }
    }
}
