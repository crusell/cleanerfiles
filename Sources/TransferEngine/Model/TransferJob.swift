import EngineProtocol
import Foundation
import VFS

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

/// An item with the fields that only the engine's journal holds (transfers.md section 2.3).
package struct TransferItem: Sendable, Equatable {
    package enum Step: String, CaseIterable, Sendable {
        case none, replacing, copied, renamedToTemp
        /// The complete file is getting its final name from the sink, or for a move that copies from a rename, or has it
        /// already and is not verified yet.
        case published
        /// The item has made the folder at its destination, or shares one with the item that has, and gives it the
        /// date and permissions of its own source at the end. Saved before the folder is made, if the name was free.
        case madeFolder
        /// The item writes at the end of the file with its final name (policy `resume`), and `sourceSnapshot` is that of
        /// the version that it writes.
        case continuing
    }

    /// Changed only by `TransferJob.update`, which keeps the counters, and by `apply`.
    package fileprivate(set) var item: JobItem
    package var parentItemID: JobItemID?
    package var tempName: FileName?
    /// Nil if there is no source or it could not be read
    package var sourceSnapshot: Snapshot?
    package var step: Step
    package var attempts: Int
    package var removeSourceAfter: Bool
    /// The partial data belongs to the final name, either because the connection writes directly, or because this item
    /// started a resumable upload for it (transfers.md section 6.3).
    package var isDirectPartial: Bool
    /// Names the upload that the item itself started for its final name (`ByteSink.uploadID`). Only that one is ever
    /// continued or aborted. Nil unless `isDirectPartial` is true. It is never logged.
    package var uploadID: String?
    /// An earlier run ended without a known outcome: what it asked for last may have been done.
    package var wasInterrupted: Bool
    /// The length or the name of what is at the destination proves nothing: the engine or the Mac stopped before it was
    /// certain that all of it had been stored.
    package var distrustsPartialData: Bool
    /// Only of an item of a sync. Nil once the item is done, skipped or cancelled, and for a folder that was handed to
    /// the lister, whose children never have one.
    package var expectation: SyncExpectation?

    package init(
        item: JobItem, parentItemID: JobItemID? = nil, tempName: FileName? = nil, sourceSnapshot: Snapshot? = nil,
        step: Step = .none, attempts: Int = 0, removeSourceAfter: Bool = false, isDirectPartial: Bool = false,
        uploadID: String? = nil, wasInterrupted: Bool = false, distrustsPartialData: Bool = false,
        expectation: SyncExpectation? = nil
    ) {
        self.item = item
        self.parentItemID = parentItemID
        self.tempName = tempName
        self.sourceSnapshot = sourceSnapshot
        self.step = step
        self.attempts = attempts
        self.removeSourceAfter = removeSourceAfter
        self.isDirectPartial = isDirectPartial
        self.uploadID = uploadID
        self.wasInterrupted = wasInterrupted
        self.distrustsPartialData = distrustsPartialData
        self.expectation = expectation
    }

    /// Changes nothing that the counters or the state machine know of.
    package mutating func apply(_ details: ItemDetails) {
        tempName = details.tempName
        step = details.step
        sourceSnapshot = details.sourceSnapshot
        item.resultPath = details.resultPath
        item.resultSnapshot = details.resultSnapshot
        item.wasServerSide = details.wasServerSide
        item.previousAttributes = details.previousAttributes
        item.warnings = details.warnings
        isDirectPartial = details.isDirectPartial
        uploadID = details.uploadID
        distrustsPartialData = details.distrustsPartialData
        item.conflict = details.conflict
        item.verification = details.verification
        expectation = item.state.needsNoExpectation ? nil : details.expectation
    }
}

extension JobItem.State {
    /// Nothing is performed any more. A failed item can be retried, and is then looked at again.
    fileprivate var needsNoExpectation: Bool { isTerminal && self != .failed }
}

extension TransferItem {
    /// Where the item writes: the name that keep both chose, or else the destination.
    package var target: Location? {
        guard let destination = item.destination else { return nil }
        guard let path = item.resultPath else { return destination }
        return Location(fileSystem: destination.fileSystem, path: path)
    }
}

/// The error with which the lister gave up before everything was listed. The job must not end as completed.
package struct ExpansionFailure: Codable, Sendable, Equatable {
    package var error: VFSError
    /// An item carries the error already, so the summary must not add it again.
    package var isOnItem: Bool

    package init(error: VFSError, isOnItem: Bool) {
        self.error = error
        self.isOnItem = isOnItem
    }
}

/// A job as the engine holds it: what the app sees, plus what stays in the engine (transfers.md section 2.2).
/// It keeps the counters; the items themselves are held by the caller.
package struct TransferJob: Sendable, Equatable {
    package private(set) var job: Job
    package var rememberedChoices: [ConflictKind: ConflictDecision]
    package var expansionFailure: ExpansionFailure?
    /// What was compared, if the items are those of a confirmed sync. Everything that is special to a sync goes by this,
    /// not by the operation. Never changes.
    package var sync: SyncSpec?

    /// A newly submitted job.
    package init(
        id: JobID, spec: JobSpec, queuePosition: Int, groupID: UUID?, createdAt: Date, sync: SyncSpec? = nil
    ) {
        let counters = JobCounters(
            expansionComplete: false, itemsTotal: 0, itemsDone: 0, itemsFailed: 0, itemsSkipped: 0, bytesTotal: 0,
            bytesDone: 0, pendingDecisions: 0)
        job = Job(
            id: id, spec: spec, priorityClass: spec.priorityClass, queuePosition: queuePosition, groupID: groupID,
            state: .queued, pauseReason: nil, counters: counters, createdAt: createdAt, startedAt: nil,
            finishedAt: nil, summary: nil, syncFolders: Self.folders(of: sync))
        rememberedChoices = [:]
        self.sync = sync
    }

    /// The other app was told of the end, and holds the destination no more.
    package mutating func releaseDestination() { job.spec.destinationIsHeld = nil }

    /// A job as the journal recorded it, with the counters of its items.
    package init(
        journalled job: Job, rememberedChoices: [ConflictKind: ConflictDecision],
        expansionFailure: ExpansionFailure? = nil, sync: SyncSpec? = nil
    ) {
        self.job = job
        self.rememberedChoices = rememberedChoices
        self.expansionFailure = expansionFailure
        self.sync = sync
        // The journal has them in the spec of the sync only.
        self.job.syncFolders = Self.folders(of: sync)
    }

    private static func folders(of sync: SyncSpec?) -> [Location]? { sync.map { [$0.left, $0.right] } }

    /// `pauseReason` is used only for a move to `paused`, and `summary` only for a move to a terminal state.
    package mutating func move(
        to state: JobState, at date: Date, pauseReason: JobPauseReason = .user, summary: JobSummary? = nil
    ) throws(TransitionError) {
        try job.state.checkTransition(to: state)
        if state.isTerminal, state != .cancelled, job.counters.pendingDecisions > 0 { throw .undecidedItems }
        job.state = state
        job.pauseReason = state == .paused ? pauseReason : nil
        if state == .running, job.startedAt == nil { job.startedAt = date }
        job.finishedAt = state.isTerminal ? date : nil
        job.summary = state.isTerminal ? summary : nil
    }

    /// Where the job stands in the queue. `Journal.reposition` records it.
    package mutating func setQueuePosition(_ position: Int) {
        job.queuePosition = position
    }

    /// An item that expansion has discovered. It can be `failed` already (transfers.md section 3, step 1).
    package mutating func add(_ item: TransferItem) {
        job.counters.itemsTotal += 1
        count(item.item, by: 1)
    }

    /// Takes back `add`: the lister looks at the source of the item again.
    package mutating func remove(_ item: TransferItem) {
        job.counters.itemsTotal -= 1
        count(item.item, by: -1)
    }

    /// Makes `change` to an item that was added to this job. A new state must be a drawn transition; if it is not,
    /// nothing changes.
    package mutating func update(
        _ item: inout TransferItem, _ change: (inout JobItem) -> Void
    ) throws(TransitionError) {
        var changed = item.item
        change(&changed)
        if changed.state != item.item.state {
            try item.item.state.checkTransition(to: changed.state)
            if changed.state == .done { changed.lastError = nil }
        }
        count(item.item, by: -1)
        count(changed, by: 1)
        item.item = changed
        if changed.state.needsNoExpectation { item.expectation = nil }
    }

    /// Fails an item that has not ended.
    package mutating func fail(_ item: inout TransferItem, with error: VFSError?) throws(TransitionError) {
        // Such as `paused`: each state that does not lead to `failed` leads to `pending`.
        let next = item.item.state.nextStates
        if !next.contains(.failed), next.contains(.pending) { try update(&item) { $0.state = .pending } }
        try update(&item) {
            $0.state = .failed
            $0.lastError = error
        }
    }

    /// Retry: a failed item starts again with all its attempts. What it left behind stays on it.
    package mutating func retry(_ item: inout TransferItem) throws(TransitionError) {
        // Other states lead to `pending` too, and none of them is retried.
        guard item.item.state == .failed else { throw .item(from: item.item.state, to: .pending) }
        try update(&item) { $0.state = .pending }
        item.attempts = 0
    }

    /// For a renamed item whose job was cancelled: whether it keeps its new name is known only after the job has ended. No
    /// transition leads from one of these states to the other.
    package mutating func correct(_ item: inout TransferItem, to state: JobItem.State) {
        count(item.item, by: -1)
        item.item.state = state
        count(item.item, by: 1)
    }

    package mutating func finishExpansion() {
        job.counters.expansionComplete = true
    }

    /// A directory is to be listed after all: its rename becomes copy and remove.
    package mutating func reopenExpansion() {
        job.counters.expansionComplete = false
    }

    /// Adds the item's share of the counters, or with -1 takes it away.
    /// Byte sums wrap: a server can report sizes whose sum does not fit, and that must not stop the engine.
    private mutating func count(_ item: JobItem, by sign: Int) {
        if sign > 0 {
            job.counters.bytesTotal &+= item.size
            job.counters.bytesDone &+= item.bytesDone
        } else {
            job.counters.bytesTotal &-= item.size
            job.counters.bytesDone &-= item.bytesDone
        }
        switch item.state {
        case .done: job.counters.itemsDone += sign
        case .failed: job.counters.itemsFailed += sign
        case .skipped: job.counters.itemsSkipped += sign
        case .needsDecision: job.counters.pendingDecisions += sign
        case .pending, .running, .awaitingChildren, .verifying, .paused, .waitingForConnection, .retryWait,
            .cancelled:
            break
        }
    }
}
