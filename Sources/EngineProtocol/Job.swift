import Foundation
import VFS

// What `listJobs`, `jobItems` and the job events carry (transfers.md sections 2.2, 2.3, 9, 12 and 13).

public enum JobPriorityClass: String, Codable, Sendable {
    case interactive, user, sync
}

public enum JobState: String, Codable, Sendable, CaseIterable {
    case queued, running, paused, waitingForConnection, completed, completedWithErrors, failed, cancelled

    /// The job has an outcome, although a failed one can still be retried.
    public var isTerminal: Bool {
        switch self {
        case .completed, .completedWithErrors, .failed, .cancelled: true
        case .queued, .running, .paused, .waitingForConnection: false
        }
    }
}

public enum JobPauseReason: String, Codable, Sendable {
    case user, destinationFull, restoredPaused
}

/// Counted over the items discovered so far.
public struct JobCounters: Codable, Sendable, Equatable {
    public var expansionComplete: Bool
    public var itemsTotal: Int
    public var itemsDone: Int
    public var itemsFailed: Int
    public var itemsSkipped: Int
    public var bytesTotal: UInt64
    public var bytesDone: UInt64
    public var pendingDecisions: Int

    public var totalsAreEstimates: Bool { !expansionComplete }

    public init(
        expansionComplete: Bool, itemsTotal: Int, itemsDone: Int, itemsFailed: Int, itemsSkipped: Int,
        bytesTotal: UInt64, bytesDone: UInt64, pendingDecisions: Int
    ) {
        self.expansionComplete = expansionComplete
        self.itemsTotal = itemsTotal
        self.itemsDone = itemsDone
        self.itemsFailed = itemsFailed
        self.itemsSkipped = itemsSkipped
        self.bytesTotal = bytesTotal
        self.bytesDone = bytesDone
        self.pendingDecisions = pendingDecisions
    }
}

/// The "apply to all" choices of a job stay in the engine.
public struct Job: Codable, Sendable, Equatable {
    public var id: JobID
    public var spec: JobSpec
    public var priorityClass: JobPriorityClass
    public var queuePosition: Int
    public var groupID: UUID?
    public var state: JobState
    public var pauseReason: JobPauseReason?  // set only while paused
    public var counters: JobCounters
    public var createdAt: Date
    public var startedAt: Date?
    public var finishedAt: Date?
    public var summary: JobSummary?  // set once the job is terminal
    /// The number of state changes that this engine process had sent when the value was made. It only grows while the
    /// process lives, and starts again with a new process. A `JobStateChange` is older than a listed job, or already
    /// contained in it, if `change.revision <= job.revision`.
    public var revision: UInt64
    /// Only of a sync: its two folders, left and right. nil from an engine that does not send them.
    public var syncFolders: [Location]?

    public init(
        id: JobID, spec: JobSpec, priorityClass: JobPriorityClass, queuePosition: Int, groupID: UUID?,
        state: JobState, pauseReason: JobPauseReason?, counters: JobCounters, createdAt: Date, startedAt: Date?,
        finishedAt: Date?, summary: JobSummary?, revision: UInt64 = 0, syncFolders: [Location]? = nil
    ) {
        self.id = id
        self.spec = spec
        self.priorityClass = priorityClass
        self.queuePosition = queuePosition
        self.groupID = groupID
        self.state = state
        self.pauseReason = pauseReason
        self.counters = counters
        self.createdAt = createdAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.summary = summary
        self.revision = revision
        self.syncFolders = syncFolders
    }
}

// Fields of transfers.md section 2.3 that stay in the engine's journal, because only the engine acts on them:
// `tempName`, `step`, `attempts`, `sourceSnapshot`, `parentItemID`, `isDirectPartial` and the `removeSourceAfter` flag
// of a copy item.
public struct JobItem: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        case file, directory, symlink
    }

    public enum Action: String, Codable, Sendable {
        case copy, moveByRename, removeSource, delete, trash, rename, makeDirectory, createFile, createSymlink
        case setAttributes
    }

    public enum State: String, Codable, Sendable, CaseIterable {
        case pending, running, needsDecision, awaitingChildren, verifying, paused, waitingForConnection, retryWait
        case done, skipped, failed, cancelled
    }

    public enum Verification: Codable, Sendable, Equatable {
        case notRun, passed
        case downgraded(reason: String)
        case failed
    }

    /// Kept on the item because a `conflictRaised` event is lost when the app restarts.
    public struct ItemConflict: Codable, Sendable, Equatable {
        public var kind: ConflictKind
        public var decision: ConflictDecision?  // nil until the user has chosen
        public var canResume: Bool  // only for `partialExists`: whether `resume` is accepted
        /// The answer to the other question of the item, as long as it counts: one is about what has the final name,
        /// the other about partial data. Only the engine uses it.
        public var earlier: Answer?
        /// Only for `partialExists`: the question is about a file with the name that a replaced file gets for a moment,
        /// and not about the partial data. Only the engine uses it.
        public var isAboutOldFile: Bool

        public struct Answer: Codable, Sendable, Equatable {
            public var kind: ConflictKind
            public var decision: ConflictDecision
            public var isAboutOldFile: Bool

            public init(kind: ConflictKind, decision: ConflictDecision, isAboutOldFile: Bool = false) {
                self.kind = kind
                self.decision = decision
                self.isAboutOldFile = isAboutOldFile
            }
        }

        public init(
            kind: ConflictKind, decision: ConflictDecision?, canResume: Bool = false, earlier: Answer? = nil,
            isAboutOldFile: Bool = false
        ) {
            self.kind = kind
            self.decision = decision
            self.canResume = canResume
            self.earlier = earlier
            self.isAboutOldFile = isAboutOldFile
        }
    }

    public var id: JobItemID
    public var jobID: JobID
    public var kind: Kind
    public var action: Action
    public var source: Location?
    public var destination: Location?  // the final name, never the temporary one
    public var size: UInt64
    public var bytesDone: UInt64
    public var state: State
    public var lastError: VFSError?
    public var conflict: ItemConflict?
    public var resultPath: VFSPath?  // where the item ended up, when that differs from `destination`
    /// The remote file after an `uploadEditedFile`; the app's next baseline.
    public var resultSnapshot: Snapshot?
    public var wasServerSide: Bool
    public var verification: Verification
    public var warnings: [String]  // short codes
    public var previousAttributes: AttributeChanges?

    public init(
        id: JobItemID, jobID: JobID, kind: Kind, action: Action, source: Location?, destination: Location?,
        size: UInt64, bytesDone: UInt64, state: State, lastError: VFSError?, conflict: ItemConflict?,
        resultPath: VFSPath?, resultSnapshot: Snapshot?, wasServerSide: Bool, verification: Verification,
        warnings: [String], previousAttributes: AttributeChanges?
    ) {
        self.id = id
        self.jobID = jobID
        self.kind = kind
        self.action = action
        self.source = source
        self.destination = destination
        self.size = size
        self.bytesDone = bytesDone
        self.state = state
        self.lastError = lastError
        self.conflict = conflict
        self.resultPath = resultPath
        self.resultSnapshot = resultSnapshot
        self.wasServerSide = wasServerSide
        self.verification = verification
        self.warnings = warnings
        self.previousAttributes = previousAttributes
    }
}

public struct JobItemPage: Codable, Sendable, Equatable {
    public var items: [JobItem]
    public var hasMore: Bool

    public init(items: [JobItem], hasMore: Bool) {
        self.items = items
        self.hasMore = hasMore
    }
}

public struct JobStateChange: Codable, Sendable, Equatable {
    public var jobID: JobID
    public var state: JobState
    public var pauseReason: JobPauseReason?
    public var counters: JobCounters
    public var changedDirectories: [Location]  // since the previous event, so panes can refresh
    public var summary: JobSummary?  // on the terminal event
    /// The answers for all conflicts of a kind so far. They have also answered each open question of the kind that
    /// accepts them and was raised before this event with another `Conflict.rememberedChoice`.
    public var rememberedChoices: [ConflictKind: ConflictDecision]
    /// The number of state changes that this engine process has sent, with this one; see `Job.revision`.
    public var revision: UInt64
    /// `JobSpec.showInQueue`, so that nobody has to ask for the list to learn that a job is not in it.
    public var showInQueue: Bool

    public init(
        jobID: JobID, state: JobState, pauseReason: JobPauseReason?, counters: JobCounters,
        changedDirectories: [Location], summary: JobSummary?,
        rememberedChoices: [ConflictKind: ConflictDecision] = [:], revision: UInt64 = 0, showInQueue: Bool = true
    ) {
        self.jobID = jobID
        self.state = state
        self.pauseReason = pauseReason
        self.counters = counters
        self.changedDirectories = changedDirectories
        self.summary = summary
        self.rememberedChoices = rememberedChoices
        self.revision = revision
        self.showInQueue = showInQueue
    }
}

/// What `JobCounters` does not say about a finished job.
public struct JobSummary: Codable, Sendable, Equatable {
    public struct ErrorCount: Codable, Sendable, Equatable {
        public var error: VFSError
        public var count: Int

        public init(error: VFSError, count: Int) {
            self.error = error
            self.count = count
        }
    }

    public var warned: Int
    public var frequentErrors: [ErrorCount]  // at most five
    public var warnings: [String]  // warning codes

    public init(warned: Int, frequentErrors: [ErrorCount], warnings: [String]) {
        self.warned = warned
        self.frequentErrors = frequentErrors
        self.warnings = warnings
    }
}

public struct JobProgress: Codable, Sendable, Equatable {
    public struct RunningItem: Codable, Sendable, Equatable {
        public var name: FileName
        public var bytesDone: UInt64
        public var size: UInt64
        public var state: JobItem.State

        public init(name: FileName, bytesDone: UInt64, size: UInt64, state: JobItem.State) {
            self.name = name
            self.bytesDone = bytesDone
            self.size = size
            self.state = state
        }
    }

    public var jobID: JobID
    public var bytesDone: UInt64
    public var bytesTotal: UInt64
    public var itemsDone: Int
    public var itemsTotal: Int
    public var totalsAreEstimates: Bool
    public var bytesPerSecond: Double?
    public var secondsLeft: Double?
    public var runningItems: [RunningItem]  // at most five

    public init(
        jobID: JobID, bytesDone: UInt64, bytesTotal: UInt64, itemsDone: Int, itemsTotal: Int,
        totalsAreEstimates: Bool, bytesPerSecond: Double?, secondsLeft: Double?, runningItems: [RunningItem]
    ) {
        self.jobID = jobID
        self.bytesDone = bytesDone
        self.bytesTotal = bytesTotal
        self.itemsDone = itemsDone
        self.itemsTotal = itemsTotal
        self.totalsAreEstimates = totalsAreEstimates
        self.bytesPerSecond = bytesPerSecond
        self.secondsLeft = secondsLeft
        self.runningItems = runningItems
    }
}

public enum ConflictKind: String, Codable, Sendable {
    case fileExists, directoryExists, typeMismatch, caseCollision, partialExists, remoteChanged
}

/// The decisions of transfers.md section 9.1. For `remoteChanged`, Overwrite is `replace` and Discard Mine is `skip`.
public enum ConflictDecision: String, Codable, Sendable {
    case skip, replace, replaceIfNewer, keepBoth, merge, replaceFolder, resume, startOver, stop
}

/// What `conflictRaised` carries.
public struct Conflict: Codable, Sendable, Equatable {
    public var jobID: JobID
    public var itemID: JobItemID
    public var kind: ConflictKind
    public var source: Entry?
    public var destination: Entry?  // nil when a remotely edited file is gone
    public var remaining: Int
    public var canResume: Bool  // only for `partialExists`: whether `resume` is accepted
    public var sourceLocation: Location?
    public var destinationLocation: Location?  // the final name, never the temporary one
    /// Only for `partialExists`: the question is about a file with the name that a replaced file gets for a moment, as
    /// in `JobItem.ItemConflict`.
    public var isAboutOldFile: Bool
    /// The answer for all conflicts of the kind that the engine had when it asked.
    public var rememberedChoice: ConflictDecision?

    public init(
        jobID: JobID, itemID: JobItemID, kind: ConflictKind, source: Entry?, destination: Entry?, remaining: Int,
        canResume: Bool = false, sourceLocation: Location? = nil, destinationLocation: Location? = nil,
        isAboutOldFile: Bool = false, rememberedChoice: ConflictDecision? = nil
    ) {
        self.jobID = jobID
        self.itemID = itemID
        self.kind = kind
        self.source = source
        self.destination = destination
        self.remaining = remaining
        self.canResume = canResume
        self.sourceLocation = sourceLocation
        self.destinationLocation = destinationLocation
        self.isAboutOldFile = isAboutOldFile
        self.rememberedChoice = rememberedChoice
    }
}

/// What `resolveConflict` carries.
public struct ConflictResolution: Codable, Sendable, Equatable {
    public var jobID: JobID
    public var itemID: JobItemID
    public var decision: ConflictDecision
    public var applyToAll: Bool

    public init(jobID: JobID, itemID: JobItemID, decision: ConflictDecision, applyToAll: Bool) {
        self.jobID = jobID
        self.itemID = itemID
        self.decision = decision
        self.applyToAll = applyToAll
    }
}

/// The reply to `fetchToCache`: the local path and what the remote file looked like.
public struct CachedFile: Codable, Sendable, Equatable {
    public var path: String
    public var snapshot: Snapshot
    /// An edit copy from before, with changes that the server does not have.
    public var hasUnsentChanges: Bool

    public init(path: String, snapshot: Snapshot, hasUnsentChanges: Bool = false) {
        self.path = path
        self.snapshot = snapshot
        self.hasUnsentChanges = hasUnsentChanges
    }
}
