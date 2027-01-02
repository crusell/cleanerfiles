import EngineProtocol
import VFS

/// The commands of the user, the settings and the connections (transfers.md sections 5, 8 and 23.1).
///
/// A command that does not apply to the state of the job changes nothing. After a halt each of them throws its error.
extension TransferQueue {
    package func pause(_ id: JobID) throws {
        guard let record = try activeJob(id), record.job.job.state != .paused, !record.job.job.state.isTerminal
        else { return }
        try change(record) { try $0.job.move(to: .paused, at: clock.date()) }
        stopWork(of: record)
        // Others may use what the job was next to use.
        schedule()
    }

    /// What a paused job does not go on with. The runs keep their partial data.
    func stopWork(of record: ActiveJob) {
        record.lister?.cancel()
        record.listerWaits = false
        for run in record.runs { pause(run) }
    }

    /// Items whose run has not ended yet, or is held, stay with that run. Those that wait for another attempt go on
    /// waiting, and those that found the disk full are performed again (transfers.md section 8). Those that an earlier
    /// queue has asked about ask again.
    package func resume(_ id: JobID) throws {
        guard let record = try activeJob(id), record.job.job.state == .paused else { return }
        let started: Set<JobItem.State> = record.hasLostQuestions ? [.paused, .needsDecision] : [.paused]
        let full = try itemsThatFoundDiskFull(of: record)
        try bringBack(full, to: record) { change in
            try change.job.move(to: .queued, at: clock.date())
            for item in record.items.values where started.contains(item.item.state) {
                try change.update(item.item.id) { $0.state = .pending }
            }
            // It has started before, and waits for the user and not for a slot.
            if change.job.job.counters.pendingDecisions > 0 {
                try change.job.move(to: .running, at: clock.date())
            }
        }
        record.hasLostQuestions = false
        startLister(of: record)
        schedule()
    }

    /// The performers of running items only stop after this, and what the items have left at their destinations is
    /// deleted after that (`startCleanUp`). Until then those destinations stay claimed.
    package func cancel(_ id: JobID) throws {
        guard let record = try activeJob(id), !record.job.job.state.isTerminal else { return }
        // This also stops the runs, when the journal has it.
        try change(record) { change in
            for run in record.runs {
                for (item, result) in run.results { try change.settle(item, result, isConnected: true) }
                change.interrupt(run)
            }
            for item in record.items.keys { try change.update(item) { $0.state = .cancelled } }
            try change.takeBackCycles(journal: journal)
            try change.job.move(to: .cancelled, at: clock.date(), summary: change.tally.summary)
        }
        record.lister?.cancel()
        schedule()
    }

    /// Moves a queued job to the place before `other`, or to the last one, among the jobs of its class that have not
    /// ended. Running items go on.
    package func reorder(_ id: JobID, before other: JobID?) throws {
        let moved = try activeJob(id)
        let next = try other.flatMap { try activeJob($0) }
        guard let moved, moved.job.job.state == .queued, id != other else { return }
        let ofClass = active.values.filter {
            $0.job.job.priorityClass == moved.job.job.priorityClass && !$0.job.job.state.isTerminal
        }.sorted { $0.job.job.queuePosition < $1.job.job.queuePosition }

        var order = ofClass.filter { $0 !== moved }
        if other == nil {
            order.append(moved)
        } else {
            guard let index = order.firstIndex(where: { $0 === next }) else { return }
            order.insert(moved, at: index)
        }
        var changed: [(record: ActiveJob, job: TransferJob)] = []
        for (record, position) in zip(order, ofClass.map(\.job.job.queuePosition))
        where record.job.job.queuePosition != position {
            var job = record.job
            job.setQueuePosition(position)
            changed.append((record, job))
        }
        guard !changed.isEmpty else { return }
        do {
            try journal.reposition(changed.map(\.job))
        } catch {
            halt(error)
            throw error
        }
        for (record, job) in changed { record.job = job }
    }

    /// With fewer running items, those that run go on to their end.
    package func update(_ settings: EngineSettings) {
        ledger.runningItems = settings.runningItems
        speedLimit.set(settings.speedLimit)
        quarantinesDownloads = settings.quarantinesDownloads
        resumesAutomatically = settings.resumesInterruptedTransfers
        schedule()
    }

    /// The pool calls this after the status of a file system has changed.
    package func sessionsChanged() {
        for record in active.values where !record.job.job.state.isTerminal {
            let goesOn = record.job.job.state == .waitingForConnection && !needsOnlyLostConnections(record)
            commit(record) { change in
                if goesOn { try change.job.move(to: .running, at: clock.date()) }
                for item in record.items.values {
                    // A question goes with the connection, and comes again when the item starts again (ui.md section
                    // 9.2).
                    let isDue =
                        switch item.item.state {
                        case .waitingForConnection: isConnected(Lane(item).fileSystems)
                        case .needsDecision: !isConnected(Lane(item).fileSystems)
                        default: false
                        }
                    if isDue { try change.update(item.item.id) { $0.state = .pending } }
                }
            }
            if record.listerWaits, isConnected(record.fileSystems) {
                record.listerWaits = false
                startLister(of: record)
            }
        }
        schedule()
    }

    /// Nil if the job has ended and nothing of it is left to do.
    func activeJob(_ id: JobID) throws -> ActiveJob? {
        if let haltError { throw haltError }
        if let record = active[id] { return record }
        guard try journal.contains(id) else { throw JournalError.unknownJob(id) }
        return nil
    }

    /// Throws if the queue halts, or has halted before.
    func change(_ record: ActiveJob, _ body: (inout JobChange) throws -> Void) throws {
        if record.isBeingRemoved {
            // Only Retry changes a job that has ended, and what it would go on from is being deleted.
            var refused = JobChange(of: record)
            try body(&refused)
            if refused.job != record.job { throw JournalError.unknownJob(record.job.job.id) }
            return
        }
        if !commit(record, body), let haltError { throw haltError }
    }
}
