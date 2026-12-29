import EngineProtocol

/// Limits `jobProgress` to 10 per second and job (transfers.md section 12). Job state changes pass at once.
package struct EventCoalescer: Sendable {
    package static let interval: Duration = .milliseconds(100)

    private struct Sent: Sendable {
        var at: Duration
        /// Nil after a Retry, of which only the time of the last send is known.
        var value: JobProgress?
    }

    private var live: [JobID: Sent] = [:]
    /// Apart from `live`, which only has jobs that are kept waiting.
    private var kept: [JobID: JobProgress] = [:]
    /// The time of the last send of jobs that ended less than `interval` after it.
    private var ended: [JobID: Duration] = [:]
    /// Nothing in `ended` can be forgotten before this.
    private var nextSweep: Duration?

    package init() {}

    /// The newest progress of a job. Returns what is to be sent now, if anything; else it is kept, and replaces an
    /// older one that was kept. Progress equal to the last one sent is not sent, and then drops an older one that was
    /// kept.
    package mutating func offer(_ progress: JobProgress, at now: Duration) -> [EngineEvent] {
        sweep(at: now)
        let id = progress.jobID
        if let time = ended.removeValue(forKey: id) { live[id] = Sent(at: time, value: nil) }
        if let last = live[id] {
            if last.value == progress {
                kept[id] = nil
                return []
            }
            if now - last.at < Self.interval {
                kept[id] = progress
                return []
            }
        }
        return [send(progress, at: now)]
    }

    /// Whether `offer` would send progress of the job now. So the caller need not build what would only be kept.
    package func canSend(_ id: JobID, at now: Duration) -> Bool { isAllowed(id, at: now) }

    /// What was kept and may be sent now. Jobs in a fixed order.
    package mutating func due(at now: Duration) -> [EngineEvent] {
        sweep(at: now)
        return kept.keys.filter { isAllowed($0, at: now) }.sorted().compactMap { id in
            kept[id].map { send($0, at: now) }
        }
    }

    /// When `due` has something next. Nil if nothing is kept.
    package var nextDue: Duration? {
        kept.keys.compactMap { live[$0].map { $0.at + Self.interval } }.min()
    }

    /// Always returns the change itself, as the last element. Kept progress of the job goes before it if the limit
    /// allows, else it is kept further, and dropped if the state is terminal: the change has the final counters.
    package mutating func stateChanged(_ change: JobStateChange, at now: Duration) -> [EngineEvent] {
        sweep(at: now)
        let id = change.jobID
        var events: [EngineEvent] = []
        if let progress = kept[id], isAllowed(id, at: now) { events.append(send(progress, at: now)) }
        if change.state.isTerminal {
            kept[id] = nil
            if let last = live.removeValue(forKey: id), last.at + Self.interval > now {
                ended[id] = last.at
                nextSweep = min(nextSweep ?? last.at + Self.interval, last.at + Self.interval)
            }
        }
        events.append(.jobStateChanged(change))
        return events
    }

    /// How many jobs it remembers something of.
    package var trackedJobs: Int { live.count + ended.count }

    private func isAllowed(_ id: JobID, at now: Duration) -> Bool {
        live[id].map { now - $0.at >= Self.interval } ?? true
    }

    private mutating func send(_ progress: JobProgress, at now: Duration) -> EngineEvent {
        live[progress.jobID] = Sent(at: now, value: progress)
        kept[progress.jobID] = nil
        return .jobProgress(progress)
    }

    private mutating func sweep(at now: Duration) {
        guard let due = nextSweep, now >= due else { return }
        ended = ended.filter { $0.value + Self.interval > now }
        nextSweep = ended.values.min().map { $0 + Self.interval }
    }
}
