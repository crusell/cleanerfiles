import EngineProtocol
import Foundation
import VFS

/// How the queue and the function that performs an item talk while it runs. One per run.
package final class RunControl: Sendable {
    /// Pause keeps the partial data, cancel deletes it.
    package enum Stop: Sendable, Equatable { case pause, cancel }

    private struct State {
        var stop: Stop?
        var isHolding = false
        var hasHeld = false
        var bytesDone: UInt64 = 0
        var streamedBytes: UInt64 = 0
        var reached: UInt64 = 0
        var furthestByte: UInt64 = 0
        var isVerifying = false
        var isStreaming = false
        var isWaitingForLimit = false
        var isSending = false
        /// The last time something moved, or could again.
        var activeAt: Duration = .zero
        var isCaseSensitive: Bool?
    }

    private let speedLimit: SpeedLimit?
    private let now: @Sendable () -> Duration
    private let onHold: (@Sendable () -> Void)?
    /// Guards `state`, and is signalled when a hold ends.
    private let condition = NSCondition()
    nonisolated(unsafe) private var state = State()

    /// `now` is monotonic, from any origin; `idleSince` is in its time.
    /// `onHold` is called on the holding thread, outside the lock, each time the performer starts to hold in place.
    /// Without it the run cannot hold.
    package init(
        speedLimit: SpeedLimit?, now: @escaping @Sendable () -> Duration = { .zero },
        onHold: (@Sendable () -> Void)? = nil
    ) {
        self.speedLimit = speedLimit
        self.now = now
        self.onHold = onHold
    }

    package var stop: Stop? { condition.withLock { state.stop } }

    /// Cancel replaces pause, never the other way round.
    package func request(_ stop: Stop) {
        condition.withLock {
            guard state.stop != .cancel else { return }
            state.stop = stop
            if stop == .cancel { endHold() }
        }
    }

    /// Takes back a pause and wakes a holder. Does nothing after a cancel.
    package func resume() {
        condition.withLock {
            guard state.stop == .pause else { return }
            state.stop = nil
            endHold()
        }
    }

    /// True from before `onHold` is called until the holder is woken.
    package var isHolding: Bool { condition.withLock { state.isHolding } }

    /// Held at least once. The run then ends after its current item.
    package var hasHeld: Bool { condition.withLock { state.hasHeld } }

    /// Of the current item. Set by the performer.
    package var bytesDone: UInt64 {
        get { condition.withLock { state.bytesDone } }
        set { condition.withLock { state.bytesDone = newValue } }
    }

    /// Call before each item of the run. `reached` is the furthest point that an earlier attempt of the item got to.
    package func begin(bytesDone: UInt64, reached: UInt64) {
        condition.withLock {
            state.bytesDone = bytesDone
            state.streamedBytes = 0
            state.reached = reached
            state.furthestByte = reached
            state.isVerifying = false
            state.isStreaming = false
            state.isSending = false
        }
    }

    /// After a chunk was written.
    package func didWrite(_ count: Int) {
        let time = now()
        condition.withLock {
            state.bytesDone += UInt64(count)
            state.streamedBytes += UInt64(count)
            state.furthestByte = max(state.furthestByte, state.bytesDone)
            state.activeAt = time
        }
    }

    /// `copyWithinFileSystem` reports that it has copied so many bytes of the file.
    package func didCopy(upTo bytes: UInt64) {
        condition.withLock {
            // A restart sets `bytesDone` back, so what is copied again counts again.
            state.streamedBytes += bytes > state.bytesDone ? bytes - state.bytesDone : 0
            state.bytesDone = bytes
            state.furthestByte = max(state.furthestByte, bytes)
        }
    }

    /// Bytes of the current item that were moved in this run, for the speed. A restart from zero does not lower it, and
    /// what is sent again counts again. Without clones and server-side copies that report nothing.
    package var streamedBytes: UInt64 { condition.withLock { state.streamedBytes } }

    /// The furthest point of the current item: the highest `bytesDone` that streaming gave, or `reached`.
    package var furthestByte: UInt64 { condition.withLock { state.furthestByte } }

    /// The new bytes of this attempt (transfers.md section 8).
    package var newBytes: UInt64 { condition.withLock { state.furthestByte - state.reached } }

    /// Whether case counts in the folder of a batch rename, once an item of the run has asked.
    package var isCaseSensitive: Bool? {
        get { condition.withLock { state.isCaseSensitive } }
        set { condition.withLock { state.isCaseSensitive = newValue } }
    }

    /// The written data is being compared.
    package var isVerifying: Bool {
        get { condition.withLock { state.isVerifying } }
        set { condition.withLock { state.isVerifying = newValue } }
    }

    /// Whether chunks are being read and written, so that a time without one means a stall.
    package var isStreaming: Bool {
        get { condition.withLock { state.isStreaming } }
        set {
            let time = now()
            condition.withLock {
                if newValue, !state.isStreaming { state.activeAt = time }
                state.isStreaming = newValue
            }
        }
    }

    /// A write is going on into a sink that limits its own requests in time.
    package var isSending: Bool {
        get { condition.withLock { state.isSending } }
        set {
            let time = now()
            condition.withLock {
                // In one step, so that the watchdog never sees the old time without the write.
                if state.isSending, !newValue { state.activeAt = time }
                state.isSending = newValue
            }
        }
    }

    /// Since when nothing has moved. Nil while the item is not streaming, holds, waits for the speed limit, or is sending
    /// into a sink with limits of its own.
    package var idleSince: Duration? {
        condition.withLock {
            state.isStreaming && !state.isHolding && !state.isWaitingForLimit && !state.isSending
                ? state.activeAt : nil
        }
    }

    /// The chunk boundary: call before each chunk write. Throws `CancellationError` if a stop was requested or the
    /// task is cancelled, within 1 s also while it waits for the speed limit.
    package func willWrite(_ count: Int) async throws {
        try throwIfStopped()
        condition.withLock { state.isWaitingForLimit = speedLimit != nil }
        defer {
            let time = now()
            // In one step, so that the watchdog never sees the old time without the wait.
            condition.withLock {
                state.isWaitingForLimit = false
                state.activeAt = time
            }
        }
        try await speedLimit?.take(count, check: throwIfStopped)
    }

    /// For a copy that cannot continue after it has ended (local to local): blocks the calling thread while a pause
    /// is requested, until resume or cancel. Returns at once without a pause, and for a run that has a connection.
    ///
    /// Only for a synchronous callback on a thread of its own, such as the `copyfile` progress callback; never on the
    /// shared concurrency pool. Cancelling the task alone does not end a hold: `request(.cancel)` does, after which
    /// the callback sees the cancelled task.
    package func holdWhilePaused() {
        guard let onHold else { return }
        let holds = condition.withLock {
            guard state.stop == .pause else { return false }
            state.isHolding = true
            state.hasHeld = true
            return true
        }
        guard holds else { return }
        onHold()
        condition.withLock {
            // Not `stop`: after a resume and a new pause the performer holds again, so that `onHold` is called again.
            while state.isHolding { condition.wait() }
        }
    }

    /// Call with the lock held.
    private func endHold() {
        state.isHolding = false
        condition.broadcast()
    }

    private func throwIfStopped() throws {
        if stop != nil { throw CancellationError() }
        try Task.checkCancellation()
    }
}

/// The fields of an item that its performer decides. Always saved as a whole.
package struct ItemDetails: Sendable, Equatable {
    package var tempName: FileName?
    package var step: TransferItem.Step
    package var sourceSnapshot: Snapshot?
    package var resultPath: VFSPath?
    package var resultSnapshot: Snapshot?
    package var wasServerSide: Bool
    package var previousAttributes: AttributeChanges?
    package var warnings: [String]
    package var conflict: JobItem.ItemConflict?
    package var isDirectPartial: Bool
    /// See `TransferItem.uploadID`.
    package var uploadID: String?
    package var verification: JobItem.Verification
    /// See `TransferItem.distrustsPartialData`.
    package var distrustsPartialData: Bool
    /// See `TransferItem.expectation`.
    package var expectation: SyncExpectation?

    package init(_ item: TransferItem) {
        tempName = item.tempName
        step = item.step
        sourceSnapshot = item.sourceSnapshot
        resultPath = item.item.resultPath
        resultSnapshot = item.item.resultSnapshot
        wasServerSide = item.item.wasServerSide
        previousAttributes = item.item.previousAttributes
        warnings = item.item.warnings
        conflict = item.item.conflict
        isDirectPartial = item.isDirectPartial
        uploadID = item.uploadID
        verification = item.item.verification
        distrustsPartialData = item.distrustsPartialData
        expectation = item.expectation
    }

    mutating func warn(_ warning: String) {
        if !warnings.contains(warning) { warnings.append(warning) }
    }
}

/// One phase of one item, with what is needed to perform it.
package struct ItemWork: Sendable {
    /// `finish` is for a directory whose children are all terminal.
    package enum Phase: Sendable, Equatable { case start, finish }

    package let item: TransferItem
    package let phase: Phase
    package var spec: JobSpec
    package let source: (any FileSystem)?
    package let destination: (any FileSystem)?
    package let control: RunControl
    /// The journal has the details when this returns: call it before acting on them. Throws CancellationError if the
    /// item has ended, and the error of the queue if it has halted; then do not act.
    package let save: @Sendable (ItemDetails) async throws -> Void
    /// What the user chose to apply to all conflicts of a kind in this job.
    package let rememberedChoices: [ConflictKind: ConflictDecision]
    /// Whether another item of the same folder has put, or puts first, a name there that differs only in Unicode form
    /// or, if `ignoringCase`, in case.
    package let collidesWithSibling: @Sendable (_ ignoringCase: Bool) async throws -> Bool
    /// Whether another item, of any job, is writing to the folder or to something below it.
    package let isBeingFilled: @Sendable (_ folder: Location) async throws -> Bool
    /// Whether another item that has not ended yet has made the folder.
    package let isMadeByOther: @Sendable (_ folder: Location) async throws -> Bool
    /// Call before a folder at the destination is really removed. When it returns, the journal says that the items
    /// that relied on data below it no longer do.
    package let willReplaceFolder: @Sendable (_ folder: Location) async throws -> Void
    /// For `finish`: some children were skipped and none has failed, so the source folder of a move is not empty and
    /// stays.
    package let hasSkippedChildren: Bool
    /// Whether another item of the job can have written what has the item's final name.
    package let isWrittenByOther: @Sendable () async throws -> Bool
    /// For `finish`: some children have failed, so the folder is not complete.
    package let hasFailedChildren: Bool
    /// The setting: see `isDownload`.
    package let quarantinesDownloads: Bool
    /// The setting: if not, an interrupted item asks before it goes on (transfers.md section 7.2).
    package let resumesAutomatically: Bool
    /// `source` and `destination` are one file system, but each has a session of its own.
    package let hasTwoSessions: Bool
    /// Only for a rename.
    package let renameTurn: RenameTurn
    /// What was compared, if the job is a sync.
    package let sync: SyncSpec?
    /// Where the counterpart of a deletion is looked at. Nil if the item has none.
    package let counterpart: (any FileSystem)?

    package init(
        item: TransferItem, phase: Phase, spec: JobSpec, source: (any FileSystem)?, destination: (any FileSystem)?,
        control: RunControl, save: @escaping @Sendable (ItemDetails) async throws -> Void,
        rememberedChoices: [ConflictKind: ConflictDecision] = [:],
        collidesWithSibling: @escaping @Sendable (_ ignoringCase: Bool) async throws -> Bool = { _ in false },
        isBeingFilled: @escaping @Sendable (_ folder: Location) async throws -> Bool = { _ in false },
        isMadeByOther: @escaping @Sendable (_ folder: Location) async throws -> Bool = { _ in false },
        willReplaceFolder: @escaping @Sendable (_ folder: Location) async throws -> Void = { _ in },
        isWrittenByOther: @escaping @Sendable () async throws -> Bool = { false },
        hasSkippedChildren: Bool = false, hasFailedChildren: Bool = false, quarantinesDownloads: Bool = true,
        resumesAutomatically: Bool = true, hasTwoSessions: Bool = false,
        renameTurn: RenameTurn = RenameTurn(), sync: SyncSpec? = nil, counterpart: (any FileSystem)? = nil
    ) {
        self.item = item
        self.phase = phase
        self.spec = spec
        self.source = source
        self.destination = destination
        self.control = control
        self.save = save
        self.rememberedChoices = rememberedChoices
        self.collidesWithSibling = collidesWithSibling
        self.isBeingFilled = isBeingFilled
        self.isMadeByOther = isMadeByOther
        self.willReplaceFolder = willReplaceFolder
        self.isWrittenByOther = isWrittenByOther
        self.hasSkippedChildren = hasSkippedChildren
        self.hasFailedChildren = hasFailedChildren
        self.quarantinesDownloads = quarantinesDownloads
        self.resumesAutomatically = resumesAutomatically
        self.hasTwoSessions = hasTwoSessions
        self.renameTurn = renameTurn
        self.sync = sync
        self.counterpart = counterpart
    }
}

extension ItemWork {
    /// Of the marker folder that a replacement by this item makes.
    var markerName: FileName { FolderMarker.name(for: item.item.jobID, item: item.item.id) }

    /// Whether the item is a fetch to the cache. A link at its source is followed, and its file is private to the user
    /// (transfers.md section 15).
    var isForCache: Bool { if case .fetchToCache = spec.operation { true } else { false } }

    /// Of a file of a server that was edited in the cache (transfers.md section 19): what the server had when it was read, and
    /// what to do if that has changed.
    var edit: (baseline: Snapshot, policy: RemoteChangePolicy)? {
        guard case .uploadEditedFile(_, _, let baseline, let policy) = spec.operation else { return nil }
        return (baseline, policy)
    }

    /// Whether the new file is marked as downloaded: what comes from a server, also out of an archive there, to the
    /// Mac. The cache is always marked, whatever the source is and whatever the setting says (security.md section 4.4).
    var isDownload: Bool {
        destination?.id == .local && (isForCache || quarantinesDownloads && source?.id.connectionID != nil)
    }

    /// Whether an error of something that the item can do without ends the run all the same: the item is performed again
    /// then, or nothing else can be done either.
    func isEnded(by error: any Error) -> Bool {
        if control.stop != nil || error is CancellationError { return true }
        guard let error = error as? VFSError else { return false }
        return error == .connectionLost || error.concernsConnection
    }

    /// Unlike `RunControl.willWrite`, it does not look at the task.
    func throwIfStopRequested() throws {
        if control.stop != nil { throw CancellationError() }
    }

    /// Runs a call that makes something at the destination. The journal has `step` before, so that a lost answer does not
    /// leave the next run with something that could be anybody's.
    func journalled<Result: Sendable>(
        _ step: TransferItem.Step, _ details: inout ItemDetails, _ call: (ItemDetails) async throws -> Result
    ) async throws -> Result {
        details.step = step
        try await save(details)
        do { return try await call(details) } catch {
            if !Publication.leavesStateUnknown(error) {
                details.step = .none
                // The error of the call says more than that of a journal that cannot be written.
                try? await save(details)
            }
            throw error
        }
    }

    var requiredSource: (fileSystem: any FileSystem, path: VFSPath) {
        get throws { try Self.required(source, item.item.source) }
    }

    var requiredDestination: (fileSystem: any FileSystem, path: VFSPath) {
        get throws { try Self.required(destination, item.target) }
    }

    private static func required(
        _ fileSystem: (any FileSystem)?, _ location: Location?
    ) throws -> (fileSystem: any FileSystem, path: VFSPath) {
        guard let fileSystem, let location else { throw VFSError.itemIncomplete }
        return (fileSystem, location.path)
    }
}

/// Thrown by `perform` for a directory that cannot be renamed and has to be copied and removed item by item, or for one
/// of a sync that is as it was compared and is to be copied item by item.
package struct NeedsExpansion: Error {
    package init() {}
}

package protocol ItemPerformer: Sendable {
    /// Performs one phase of one item. The result is saved together with the end of the item. Throws the error the
    /// item fails with. If a stop is requested it only stops: it never deletes partial data because of a stop.
    /// In the phase `start` it may also throw `ConflictOutcome`, which is not a failure.
    func perform(_ work: ItemWork) async throws -> ItemDetails
    /// Removes files and links of one file system in one call. Returns those that failed. If it throws, that is the
    /// error of all of them.
    func removeMany(_ items: [TransferItem], on fileSystem: any FileSystem) async throws -> [JobItemID: VFSError]
    /// Deletes what a cancelled item has left at its destination.
    func discard(_ item: TransferItem, on destination: any FileSystem) async throws
    /// See `RenameBatch.takeBack`.
    func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack
    /// What the lister leaves out of every folder of the sync. Nil means that this performer does not know sync: the
    /// queue then lists nothing and performs nothing of such a job.
    func exclusions(of sync: SyncSpec) -> EntryFilter?
}

extension ItemPerformer {
    package func exclusions(of sync: SyncSpec) -> EntryFilter? { nil }
}
