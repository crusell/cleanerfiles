import EngineProtocol
import Observation

/// Decides which window asks which conflict of the queue, and sends what the user chooses (ui.md section 9.2). It never
/// answers by itself. The questions are those of `TransferQueueModel`; `PromptQueue` decides when a window shows one.
///
/// The questions of a job go to the window of Resolve, else to the one that submitted the job, else to the frontmost one,
/// and then stay there while that window is open.
@MainActor @Observable public final class ConflictModel {
    /// A question is open and no main window is.
    public private(set) var needsAttention = false

    @ObservationIgnored private let transfers: TransferQueueModel
    @ObservationIgnored private let prompts: PromptQueue
    /// The window of each job with open questions that has one.
    @ObservationIgnored private var windows: [JobID: WindowID] = [:]
    /// Jobs whose questions wait for Resolve.
    @ObservationIgnored private var aside: Set<JobID> = []
    /// Jobs of Resolve with their windows, the latest first.
    @ObservationIgnored private var resolving: [(job: JobID, window: WindowID)] = []
    /// What the prompt queue was told last.
    @ObservationIgnored private var told: [(window: WindowID, conflict: Conflict)] = []

    public init(transfers: TransferQueueModel, prompts: PromptQueue) {
        self.transfers = transfers
        self.prompts = prompts
        transfers.observe(self) { [weak self] _ in self?.update() }
        prompts.onWindowsChange = { [weak self] in self?.update() }
    }

    /// How many other questions `applyToAll` would answer.
    public func remaining(besides conflict: Conflict) -> Int { transfers.remaining(besides: conflict) }

    public func job(of conflict: Conflict) -> Job? { transfers.job(conflict.jobID)?.job }

    public func answer(_ conflict: Conflict, with decision: ConflictDecision, applyToAll: Bool) {
        guard !prompts.isOver else { return }
        Task { await transfers.resolve(conflict, with: decision, applyToAll: applyToAll) }
    }

    /// Esc: nothing is answered. The questions of the job wait until `resolve`, or until a new session of the engine
    /// raises them again.
    public func putAside(_ job: JobID) {
        aside.insert(job)
        resolving.removeAll { $0.job == job }
        update()
    }

    /// Resolve… in a row: the questions of the job go to this window, before other conflicts.
    public func resolve(_ job: JobID, in window: WindowID) {
        aside.remove(job)
        resolving.removeAll { $0.job == job }
        resolving.insert((job, window), at: 0)
        update()
    }

    /// Works out all of it again from the jobs that ask and the open windows. It runs for each event of the engine, and a
    /// job can have thousands of questions, so it looks at one of each job: a window shows no more at a time.
    private func update() {
        // In an app that quits no window gets a question any more.
        guard !prompts.isOver else { return }
        let open = prompts.openWindows
        let asking = transfers.askingJobs

        // What was chosen for a job ends with its last question, so also with the session of the engine.
        aside.formIntersection(asking)
        resolving.removeAll { !asking.contains($0.job) }

        // The one that was told stays, also if an older one comes back because its answer has failed.
        let questions = asking.compactMap { job in
            transfers.openQuestion(of: job, preferring: told.first { $0.conflict.jobID == job }?.conflict.itemID)
        }.sorted { $0.number < $1.number }

        var next: [JobID: WindowID] = [:]
        var show: [(window: WindowID, conflict: Conflict)] = []
        for conflict in questions.map(\.conflict) {
            let job = conflict.jobID
            let chosen = resolving.first { $0.job == job }?.window
            var window = [chosen, windows[job]].compactMap(\.self).first(where: open.contains)
            if window == nil {
                if let origin = transfers.origin(of: job) {
                    window = open.contains(origin) ? origin : open.first
                } else if windows[job] != nil || !transfers.isSubmitting {
                    // Otherwise the submit that is under way can be the one of this job.
                    window = open.first
                }
            }
            guard let window else { continue }
            next[job] = window
            let state = transfers.job(job)?.job.state
            // The banner of its edit session asks, and the row of the job for when no pane shows it.
            let isAskedElsewhere = conflict.kind == .remoteChanged && chosen == nil
            if !isAskedElsewhere, !aside.contains(job), state != .paused, state != .waitingForConnection {
                show.append((window, conflict))
            }
        }
        windows = next

        let first = resolving.flatMap { resolved in show.filter { $0.conflict.jobID == resolved.job } }
        show = first + show.filter { shown in !resolving.contains { $0.job == shown.conflict.jobID } }
        // Progress of a job comes here too, so tell only what is new.
        if !show.elementsEqual(told, by: ==) {
            told = show
            prompts.setConflicts(show)
        }
        let needsAttention = !asking.isEmpty && open.isEmpty
        if needsAttention != self.needsAttention { self.needsAttention = needsAttention }
    }
}
