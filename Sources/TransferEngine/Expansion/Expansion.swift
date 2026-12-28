import EngineProtocol
import VFS

/// The actor that owns the journal, the jobs and their items: the queue of M2-T12.
///
/// `Expansion.run` throws a retryable or connection-level error, or a cancellation, when it can be called again
/// later. Every other error is final: the owner must fail what is left of the job's expansion and not call it again.
package protocol ExpansionOwner: Actor {
    var journal: Journal { get }
    /// The job as it is now.
    func currentJob(_ id: JobID) -> TransferJob
    /// The item as it is now.
    func currentItem(_ id: JobItemID) -> TransferItem
    /// The journal holds this. The owner replaces its copy of the job and of `items` (new ones, or a directory that
    /// failed), after which they are eligible to run. `listed` is a directory that has no more children to come.
    /// The owner updates `Expansion.pendingItems` before it returns.
    ///
    /// A directory can arrive here as `failed` while the owner had it `running` or `awaitingChildren`. The owner then
    /// cancels its work on that directory, ignores a late result of it, and deals with the children it knows.
    ///
    /// No more children arrive for a directory that the owner has skipped, cancelled or failed. A child that is a
    /// directory itself is still listed, unless the owner ends it too.
    func expansionSaved(_ job: TransferJob, items: [TransferItem], listed: JobItemID?)
}

/// Turns the sources of one job into items (transfers.md section 3). Owned by the owner's actor, so not Sendable.
package final class Expansion {
    package static let batchSize = 500
    package static let pauseAbove = 10_000
    package static let continueBelow = 5_000

    /// How many items of the job are `pending`. Kept by the owner; the lister waits while there are too many.
    package var pendingItems: Int {
        didSet { waitSignal?.yield() }
    }
    /// Called on the owner's actor each time the lister starts to wait, or looks at a new `pendingItems` and goes on
    /// waiting.
    package var onWait: () -> Void = {}

    private let jobID: JobID
    private let fileSystem: @Sendable (FileSystemID) async throws -> any FileSystem
    /// Only while the lister waits, so that no signal is left over from before.
    private var waitSignal: AsyncStream<Void>.Continuation?
    /// The lister does nothing until enough items have started.
    package var isWaitingForRoom: Bool { waitSignal != nil }
    /// Directories to list after those of the level that is being listed.
    private var nextLevel: [PendingDirectory] = []
    /// Nil until the first link of a copy is met in this run.
    private var destinationHasLinks: Bool?

    package init(
        job: JobID, pendingItems: Int = 0,
        fileSystem: @escaping @Sendable (FileSystemID) async throws -> any FileSystem
    ) {
        jobID = job
        self.pendingItems = pendingItems
        self.fileSystem = fileSystem
    }

    /// Returns when everything is listed. If it throws or is cancelled, the journal holds what was found and a new
    /// call continues from there.
    package func run(on owner: isolated some ExpansionOwner) async throws {
        let job = owner.currentJob(jobID).job
        if job.counters.expansionComplete { return }
        let plan = try Plan(job.spec.operation)
        destinationHasLinks = nil
        nextLevel = try owner.journal.pendingDirectories(of: jobID)

        try await addSources(of: plan, on: owner)
        while !nextLevel.isEmpty {
            let level = nextLevel
            nextLevel = []
            for directory in level { try await list(directory, plan, on: owner) }
        }

        var finished = owner.currentJob(jobID)
        finished.finishExpansion()
        try commit(finished, on: owner)
    }

    // MARK: Sources

    private struct Source {
        var location: Location
        /// The last component of the destination. Nil for the root of a file system.
        var name: FileName?
        var action: JobItem.Action
        var removeSourceAfter = false
    }

    /// What the operation of the job does with its sources.
    private struct Plan {
        var sources: [Source]
        var destinationDirectory: Location?

        init(_ operation: JobSpec.Operation) throws {
            switch operation {
            case .copy(let sources, let directory):
                self.sources = sources.map { Source(location: $0.location, name: $0.finalName, action: .copy) }
                destinationDirectory = directory
            case .move(let sources, let directory):
                self.sources = sources.map {
                    let isRename = $0.location.fileSystem == directory.fileSystem
                    return Source(
                        location: $0.location, name: $0.finalName, action: isRename ? .moveByRename : .copy,
                        removeSourceAfter: !isRename)
                }
                destinationDirectory = directory
            case .delete(let targets):
                sources = targets.map { Source(location: $0, name: $0.path.components.last, action: .delete) }
            case .trash(let targets):
                sources = targets.map { Source(location: $0, name: $0.path.components.last, action: .trash) }
            case .renameBatch, .makeDirectory, .createFile, .createSymlink, .setAttributes, .syncExecution,
                .fetchToCache, .uploadEditedFile:
                throw VFSError.unsupported(operation: "expansion")
            }
        }
    }

    /// The file systems that the expansion of `operation` uses; none if it is not expanded.
    static func fileSystems(of operation: JobSpec.Operation) -> Set<FileSystemID> {
        guard let plan = try? Plan(operation) else { return [] }
        return Set(plan.sources.map(\.location.fileSystem) + [plan.destinationDirectory?.fileSystem].compactMap(\.self))
    }

    /// Makes an item of each source that has none yet. The first one does not wait for the others; those come in
    /// batches, and the sources of a batch that follow each other on one file system are asked for at the same time.
    private func addSources(of plan: Plan, on owner: isolated some ExpansionOwner) async throws {
        var rest = plan.sources.dropFirst(try owner.journal.topLevelItemCount(of: jobID))
        /// How many sources of a file system are asked for at one time.
        var windows: [FileSystemID: Int] = [:]
        var size = 1
        while !rest.isEmpty {
            var batch = rest.prefix(size)
            rest = rest.dropFirst(batch.count)
            var found: [Discovery] = []
            while let next = batch.first {
                let id = next.location.fileSystem
                let together = batch.prefix { $0.location.fileSystem == id }
                batch = batch.dropFirst(together.count)
                var window = windows[id]
                if window == nil, together.count > 1 {
                    window = try await Self.window(at: next.location, from: fileSystem)
                    windows[id] = window
                }
                found += try await Self.discover(
                    together, into: plan.destinationDirectory, window: window ?? 1, from: fileSystem)
            }
            try await save(found, plan, on: owner)
            size = Self.batchSize
        }
    }

    /// An FTP session, for one, does a single operation at a time.
    private static func window(
        at location: Location, from fileSystem: @Sendable (FileSystemID) async throws -> any FileSystem
    ) async throws -> Int {
        let fileSystem = try await fileSystem(location.fileSystem)
        do {
            return min(16, max(1, try await fileSystem.capabilities(at: location.path).maxConcurrentOperations))
        } catch {
            // The path can be gone or refused: that fails its source when it is asked for, not the job.
            _ = try outcome(of: error)
            return 1
        }
    }

    /// In the order of `sources`, with at most `window` of them asked for at one time.
    private static func discover(
        _ sources: ArraySlice<Source>, into directory: Location?, window: Int,
        from fileSystem: @escaping @Sendable (FileSystemID) async throws -> any FileSystem
    ) async throws -> [Discovery] {
        try await withThrowingTaskGroup(of: (Int, Discovery).self) { group in
            var found: [(Int, Discovery)] = []
            for (index, source) in sources.enumerated() {
                if index >= window, let answered = try await group.next() { found.append(answered) }
                group.addTask { (index, try await discover(source, into: directory, from: fileSystem)) }
            }
            for try await answered in group { found.append(answered) }
            return found.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private static func discover(
        _ source: Source, into directory: Location?,
        from fileSystem: @Sendable (FileSystemID) async throws -> any FileSystem
    ) async throws -> Discovery {
        try Task.checkCancellation()
        var discovery = Discovery(
            source: source.location, action: source.action, removeSourceAfter: source.removeSourceAfter)
        guard let name = source.name else {
            discovery.error = .nameInvalid("")
            return discovery
        }
        let fileSystem = try await fileSystem(source.location.fileSystem)
        do {
            discovery.destination = try directory?.appending(name)
            discovery.read(try await fileSystem.stat(source.location.path, followSymlinks: false))
        } catch {
            discovery.error = try outcome(of: error)
        }
        return discovery
    }

    // MARK: Directories

    private func list(
        _ directory: PendingDirectory, _ plan: Plan, on owner: isolated some ExpansionOwner
    ) async throws {
        let parent = owner.currentItem(directory.itemID)
        // Not `done`: DirectoryOrder does not let a directory finish before it is listed. If it happened all the same,
        // listing it loses no children. A failure of that listing is then a TransitionError, which ends the run.
        if parent.item.state.endsListing {
            try saveListed(directory, on: owner)
            return
        }
        let fileSystem = try await fileSystem(directory.source.fileSystem)
        // From a run that was interrupted in the middle of this directory.
        let recorded = try owner.journal.childNames(of: directory.itemID)
        var listing = fileSystem.list(directory.source.path).makeAsyncIterator()
        var found: [Discovery] = []
        var isFirst = true
        while true {
            let entries: [Entry]
            do {
                guard let next = try await listing.next(isolation: #isolation) else { break }
                entries = next
            } catch {
                try fail(directory, with: try Self.outcome(of: error), on: owner)
                return
            }
            // The listing decides how many entries come at once: it can be the whole directory.
            for entry in entries where !recorded.contains(entry.name) {
                do {
                    found.append(try Discovery(entry, in: directory.source, parent))
                } catch {
                    try fail(directory, with: try Self.outcome(of: error), on: owner)
                    return
                }
                if found.count == Self.batchSize {
                    guard try await save(found, plan, in: directory, on: owner) else { return }
                    found = []
                    isFirst = false
                }
            }
            // The first children do not wait for a full batch.
            if isFirst, !found.isEmpty {
                guard try await save(found, plan, in: directory, on: owner) else { return }
                found = []
                isFirst = false
            }
        }
        // The stream of a cancelled task ends without an error, although there may be more children.
        try Task.checkCancellation()
        if found.isEmpty {
            try saveListed(directory, on: owner)
        } else {
            try await save(found, plan, in: directory, isLast: true, on: owner)
        }
    }

    private func fail(
        _ directory: PendingDirectory, with error: VFSError, on owner: isolated some ExpansionOwner
    ) throws {
        var item = owner.currentItem(directory.itemID)
        // It can have ended while it was being listed.
        if item.item.state.endsListing {
            try saveListed(directory, on: owner)
            return
        }
        var job = owner.currentJob(jobID)
        try job.fail(&item, with: error)
        try commit(job, items: [item], listed: directory.itemID, on: owner)
    }

    /// The directory has no children other than those that were saved.
    private func saveListed(_ directory: PendingDirectory, on owner: isolated some ExpansionOwner) throws {
        try commit(owner.currentJob(jobID), listed: directory.itemID, on: owner)
    }

    // MARK: Saving

    /// Something that was found and is not an item yet.
    private struct Discovery {
        var source: Location
        var destination: Location?
        var action: JobItem.Action
        var removeSourceAfter: Bool
        var kind = JobItem.Kind.file
        var size: UInt64 = 0
        var snapshot: Snapshot?
        var error: VFSError?

        init(source: Location, action: JobItem.Action, removeSourceAfter: Bool) {
            self.source = source
            self.action = action
            self.removeSourceAfter = removeSourceAfter
        }

        /// A child does what its directory does. Throws `nameInvalid` for a name that cannot be part of a path.
        init(_ entry: Entry, in directory: Location, _ parent: TransferItem) throws {
            self.init(
                source: try directory.appending(entry.name), action: parent.item.action,
                removeSourceAfter: parent.removeSourceAfter)
            destination = try parent.item.destination?.appending(entry.name)
            read(entry)
        }

        mutating func read(_ entry: Entry) {
            switch entry.kind {
            case .directory: kind = .directory
            case .symlink: kind = .symlink
            // A device or a FIFO fails when it is opened.
            case .file, .other:
                kind = .file
                size = entry.size ?? 0
            }
            snapshot = Snapshot(size: entry.size, modified: entry.modified, etag: nil)
        }

        /// A link that is copied has to be created at the destination.
        var isCopiedLink: Bool { kind == .symlink && action == .copy }
    }

    /// Makes items of one batch: top-level ones, or children of `parent`. `isLast` if it has no more children.
    /// False if `parent` ended while it was being listed: then `found` is dropped and the directory counts as listed.
    @discardableResult
    private func save(
        _ found: [Discovery], _ plan: Plan, in parent: PendingDirectory? = nil, isLast: Bool = false,
        on owner: isolated some ExpansionOwner
    ) async throws -> Bool {
        if destinationHasLinks == nil, found.contains(where: \.isCopiedLink), let to = plan.destinationDirectory {
            destinationHasLinks = try await fileSystem(to.fileSystem).capabilities(at: to.path).symlinks
        }
        try await waitForRoom(on: owner)

        // From here to the end without an await, so that nobody changes the job in between.
        if let parent, owner.currentItem(parent.itemID).item.state.endsListing {
            try saveListed(parent, on: owner)
            return false
        }
        var job = owner.currentJob(jobID)
        var items: [TransferItem] = []
        var directories: [PendingDirectory] = []
        for discovery in found {
            let isSkipped = discovery.isCopiedLink && destinationHasLinks == false
            // Has nothing to do before its children, and must not count as pending (transfers.md section 3).
            let isDeletedDirectory = discovery.kind == .directory && discovery.action == .delete
            let item = TransferItem(
                item: JobItem(
                    id: owner.journal.makeItemID(), jobID: jobID, kind: discovery.kind, action: discovery.action,
                    source: discovery.source, destination: discovery.destination, size: discovery.size, bytesDone: 0,
                    state: discovery.error != nil
                        ? .failed : isSkipped ? .skipped : isDeletedDirectory ? .awaitingChildren : .pending,
                    lastError: discovery.error, conflict: nil, resultPath: nil, resultSnapshot: nil,
                    wasServerSide: false, verification: .notRun, warnings: isSkipped ? ["symlinkSkipped"] : [],
                    previousAttributes: nil),
                parentItemID: parent?.itemID, sourceSnapshot: discovery.snapshot,
                removeSourceAfter: discovery.removeSourceAfter)
            job.add(item)
            items.append(item)
            if item.isExpanded {
                directories.append(
                    PendingDirectory(
                        itemID: item.item.id, source: discovery.source, depth: parent.map { $0.depth + 1 } ?? 0))
            }
        }
        try commit(job, items: items, listed: isLast ? parent?.itemID : nil, discovered: directories, on: owner)
        return true
    }

    /// The journal first, then the owner.
    private func commit(
        _ job: TransferJob, items: [TransferItem] = [], listed: JobItemID? = nil,
        discovered: [PendingDirectory] = [], on owner: isolated some ExpansionOwner
    ) throws {
        try owner.journal.save(job, items: items, listed: listed, discovered: discovered)
        nextLevel += discovered
        owner.expansionSaved(job, items: items, listed: listed)
    }

    /// Back-pressure (transfers.md section 3, step 5). Throws if the task is cancelled.
    private func waitForRoom(on owner: isolated some ExpansionOwner) async throws {
        if pendingItems > Self.pauseAbove {
            let (signals, signal) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
            waitSignal = signal
            defer { waitSignal = nil }
            onWait()
            // Ends also when the task is cancelled.
            for await _ in signals {
                if pendingItems < Self.continueBelow { break }
                onWait()
            }
        }
        try Task.checkCancellation()
    }

    // MARK: Errors

    /// The error that a source or directory fails with (transfers.md section 8). Throws instead if the error says
    /// nothing about that entry: then the run ends and can be repeated.
    private static func outcome(of error: any Error) throws -> VFSError {
        try Task.checkCancellation()
        if error is CancellationError { throw error }
        let recorded = VFSError(recording: error)
        if recorded.isRetryable || recorded.concernsConnection { throw error }
        return recorded
    }
}

extension VFSError {
    /// The error as an item keeps it: without the text of an unknown one, which can come from a server.
    init(recording error: any Error) {
        self =
            switch error {
            case let error as VFSError: error
            case is CancellationError: .cancelled
            default: .other(domain: String(reflecting: type(of: error)), code: 0, message: "")
            }
    }
}

extension JobItem.State {
    /// Nothing will be done with the children of a directory in this state.
    fileprivate var endsListing: Bool { isTerminal && self != .done }
}

extension SourceRef {
    fileprivate var finalName: FileName? { newName ?? location.path.components.last }
}

extension Location {
    fileprivate func appending(_ name: FileName) throws -> Location {
        Location(fileSystem: fileSystem, path: try path.appending(name))
    }
}
