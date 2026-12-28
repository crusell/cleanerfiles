import EngineProtocol
import Foundation

extension JobSpec {
    /// transfers.md section 2.1. The origin does not change the class.
    package var priorityClass: JobPriorityClass {
        switch operation {
        case .fetchToCache, .uploadEditedFile: .interactive
        case .syncExecution: .sync
        case .copy, .move, .delete, .trash, .renameBatch, .makeDirectory, .createFile, .createSymlink,
            .setAttributes:
            .user
        }
    }
}

/// A job as the engine holds it: what the app sees, plus what stays in the engine (transfers.md section 2.2).
/// It keeps the counters; the items themselves are held by the caller.
package struct TransferJob: Sendable, Equatable {
    package private(set) var job: Job
    package var rememberedChoices: [ConflictKind: ConflictDecision]

    /// A newly submitted job.
    package init(id: JobID, spec: JobSpec, queuePosition: Int, groupID: UUID?, createdAt: Date) {
        let counters = JobCounters(
            expansionComplete: false, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
            bytesDone: 0, pendingDecisions: 0)
        job = Job(
            id: id, spec: spec, priorityClass: spec.priorityClass, queuePosition: queuePosition, groupID: groupID,
            state: .queued, pauseReason: nil, counters: counters, createdAt: createdAt, startedAt: nil,
            finishedAt: nil, summary: nil)
        rememberedChoices = [:]
    }

    /// `pauseReason` is used only for a move to `paused`.
    package mutating func move(
        to state: JobState, at date: Date, pauseReason: JobPauseReason = .user
    ) throws(TransitionError) {
        try job.state.checkTransition(to: state)
        job.state = state
        job.pauseReason = state == .paused ? pauseReason : nil
        if state == .running, job.startedAt == nil { job.startedAt = date }
        job.finishedAt = state.isTerminal ? date : nil
    }

    /// An item that expansion has discovered. It can be `failed` already (transfers.md section 3, step 1).
    package mutating func add(_ item: TransferItem) {
        job.counters.itemsTotal += 1
        job.counters.bytesTotal += item.item.size
        job.counters.bytesDone += item.item.bytesDone
        count(item.item.state, by: 1)
    }

    package mutating func move(_ item: inout TransferItem, to state: JobItem.State) throws(TransitionError) {
        try item.item.state.checkTransition(to: state)
        count(item.item.state, by: -1)
        item.item.state = state
        count(state, by: 1)
    }

    package mutating func setBytesDone(_ bytes: UInt64, of item: inout TransferItem) {
        // Subtract first: the total includes the item's old bytes, so this cannot underflow.
        job.counters.bytesDone = job.counters.bytesDone - item.item.bytesDone + bytes
        item.item.bytesDone = bytes
    }

    package mutating func finishExpansion() {
        job.counters.expansionComplete = true
    }

    private mutating func count(_ state: JobItem.State, by change: Int) {
        switch state {
        case .done: job.counters.itemsDone += change
        case .failed: job.counters.itemsFailed += change
        case .skipped: job.counters.itemsSkipped += change
        case .needsDecision: job.counters.pendingDecisions += change
        case .pending, .running, .awaitingChildren, .verifying, .paused, .waitingForConnection, .retryWait,
            .cancelled:
            break
        }
    }
}
