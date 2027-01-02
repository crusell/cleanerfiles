import Diagnostics
import EngineProtocol
import Foundation
import Synchronization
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
    /// The directory or one of those above it waits for a decision of the user. One that the owner no longer has counts
    /// as decided.
    func isUndecided(_ directory: JobItemID) -> Bool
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

    /// How many items of the job are `pending`. Kept by the owner; the lister waits while there are too many. The owner
    /// leaves out those below a directory that waits for a decision, because they cannot start: one open question must
    /// not stop the rest.
    package var pendingItems: Int {
        didSet { waitSignal?.yield() }
    }
    /// Called on the owner's actor each time the lister starts to wait, or looks at a new `pendingItems` and goes on
    /// waiting.
    package var onWait: () -> Void = {}
    /// The last run has listed everything but the directories that wait for a decision. A new run makes sense only when
    /// the owner has set this back to false: a question was answered or withdrawn, or a directory has joined.
    package var waitsForDecision = false

    private let jobID: JobID
    private let log: Log
    private let fileSystem: @Sendable (FileSystemID) async throws -> any FileSystem
    /// What is left out of every listing.
    private let excludes: EntryFilter?
    /// Only while the lister waits, so that no signal is left over from before.
    private var waitSignal: AsyncStream<Void>.Continuation?
    /// The lister does nothing until enough items have started.
    package var isWaitingForRoom: Bool { waitSignal != nil }
    /// Directories to list after those of the level that is being listed.
    private var nextLevel: [PendingDirectory] = []
    /// By the folder that was asked. It gets its value when the first link of a copy into it is met in this run.
    private var destinationHasLinks: [Location: Bool] = [:]
    /// Where a directory leads once its links are followed. Each is walked once per run.
    private var resolved: [Location: [FileName]] = [:]
    /// A run was interrupted before it was certain that its marker is gone (`FolderMarker`).
    var markerMayRemain: Bool
    /// This run has said that a marker has to stay.
    private var hasWarnedOfMarker = false
    /// As many links as one path is followed through.
    private static let maxLinkHops = 40

    /// `markerMayRemain` if an earlier engine can have listed for the job.
    package init(
        job: JobID, pendingItems: Int = 0, markerMayRemain: Bool = false, log: Log = Log(.transferEngine),
        excludes: EntryFilter? = nil, fileSystem: @escaping @Sendable (FileSystemID) async throws -> any FileSystem
    ) {
        jobID = job
        self.pendingItems = pendingItems
        self.markerMayRemain = markerMayRemain
        self.log = log
        self.excludes = excludes
        self.fileSystem = fileSystem
    }

    /// Returns when everything is listed, or everything but what `waitsForDecision`. If it throws or is cancelled, the
    /// journal holds what was found and a new call continues from there.
    package func run(on owner: isolated some ExpansionOwner) async throws {
        waitsForDecision = false
        let job = owner.currentJob(jobID)
        if job.job.counters.expansionComplete { return }
        let plan = try Plan(job)
        destinationHasLinks = [:]
        resolved = [:]
        hasWarnedOfMarker = false
        nextLevel = try owner.journal.pendingDirectories(of: jobID)

        try await addSources(of: plan, on: owner)
        // A directory can join the journal's list while this runs: a rename that becomes copy and remove. So the list
        // is read again after the last level, with no await from the read that finds nothing to the end.
        repeat {
            while !nextLevel.isEmpty {
                let level = nextLevel
                nextLevel = []
                for directory in level { try await list(directory, plan, on: owner) }
            }
            let unlisted = try owner.journal.pendingDirectories(of: jobID)
            nextLevel = unlisted.filter { !owner.isUndecided($0.itemID) }
            if nextLevel.isEmpty, !unlisted.isEmpty {
                waitsForDecision = true
                return
            }
        } while !nextLevel.isEmpty

        var finished = owner.currentJob(jobID)
        finished.finishExpansion()
        // Sources whose marker may have stayed got no items, so they were looked at again, and the marker went then.
        markerMayRemain = false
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
        /// The two folders of a sync, each of which can be a destination.
        var sides: [Location] = []

        /// A sync has no sources: its items were submitted with it, and it lists only the folders among them.
        init(_ job: TransferJob) throws {
            guard let sync = job.sync else {
                self = try Plan(job.job.spec.operation)
                return
            }
            sources = []
            sides = [sync.left, sync.right]
        }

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

        /// The folder to ask what can be created for the children of `parent`. It is there from the start, which the
        /// destination of `parent` need not be.
        func destinationRoot(of parent: TransferItem?) -> Location? {
            guard let target = parent?.item.destination else { return destinationDirectory }
            let side = sides.filter {
                $0.fileSystem == target.fileSystem && target.path.components.starts(with: $0.path.components)
            }.max { $0.path.components.count < $1.path.components.count }
            return side ?? destinationDirectory
        }

        /// Those that have no item yet. One source can be there more than once, also under different names.
        func sources(without items: [(source: Location, name: FileName?)]) -> [Source] {
            guard !items.isEmpty else { return sources }
            var made = Dictionary(grouping: items, by: \.source).mapValues { $0.map(\.name) }
            return sources.filter { source in
                guard let names = made[source.location] else { return true }
                // Without a name: a delete, or a name that no path can have.
                guard let index = names.firstIndex(of: source.name) ?? names.firstIndex(of: nil) else { return true }
                made[source.location]?.remove(at: index)
                return false
            }
        }
    }

    /// The file systems that the expansion of `job` uses; none if it is not expanded.
    static func fileSystems(of job: TransferJob) -> Set<FileSystemID> {
        guard let plan = try? Plan(job) else { return [] }
        let destinations = plan.sides + [plan.destinationDirectory].compactMap(\.self)
        return Set(plan.sources.map(\.location.fileSystem) + destinations.map(\.fileSystem))
    }

    /// Where the marker of the lister is made. Nil if none is.
    static func destinationDirectory(of operation: JobSpec.Operation) -> Location? {
        (try? Plan(operation))?.destinationDirectory
    }

    /// How many top-level items the expansion of `operation` makes; none if it is not expanded.
    static func sourceCount(of operation: JobSpec.Operation) -> Int {
        (try? Plan(operation))?.sources.count ?? 0
    }

    /// Makes an item of each source that has none yet. The first one does not wait for the others; those come in
    /// batches, and the sources of a batch that follow each other on one file system are asked for at the same time.
    private func addSources(of plan: Plan, on owner: isolated some ExpansionOwner) async throws {
        var rest = try plan.sources(without: owner.journal.topLevelSources(of: jobID))[...]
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
            if let directory = plan.destinationDirectory {
                for index in found.indices where try await leadsIntoItself(found[index], directory) {
                    found[index].refuseItself()
                }
                for index in try await sourcesHolding(directory, among: found, windows: windows) {
                    found[index].refuseItself()
                }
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
            if discovery.isRemovedDirectory, try await cannotGoItself(source.location.path, on: fileSystem) {
                discovery.refuse(.readOnly)
            }
        } catch {
            discovery.refuse(try outcome(of: error))
        }
        return discovery
    }

    /// A directory whose own entry cannot be removed although what is in it can: a bucket in the root of S3. It is
    /// refused before anything in it is touched. Where the directory is read-only too, as on a volume that is mounted so,
    /// nothing in it can go either, and a moved one is copied with a warning like a file.
    private static func cannotGoItself(_ directory: VFSPath, on fileSystem: any FileSystem) async throws -> Bool {
        guard let parent = directory.parent else { return false }
        guard try await fileSystem.capabilities(at: parent).readOnly else { return false }
        return try await !fileSystem.capabilities(at: directory).readOnly
    }

    // MARK: A directory into itself

    /// True for a directory that would be copied or moved into itself or below itself: the lister would find the new
    /// copies for ever (local-files.md section 5.8). Links in the destination and above the source are followed.
    private nonisolated(nonsending) func leadsIntoItself(_ discovery: Discovery, _ directory: Location) async throws
        -> Bool
    {
        guard directory.fileSystem == discovery.source.fileSystem, discovery.isPutIntoFolder else { return false }
        // The source is a directory and no link, so only what is above it is resolved. The root holds everything.
        var source: [FileName] = []
        if let name = discovery.source.path.components.last, let parent = discovery.source.path.parent {
            source = try await resolve(Location(fileSystem: directory.fileSystem, path: parent)) + [name]
        }
        let destination = try await resolve(directory)
        guard destination.count >= source.count else { return false }
        let above = destination.prefix(source.count)
        if above.elementsEqual(source) { return true }
        guard zip(above, source).allSatisfy({ FoldedName($0) == FoldedName($1) }) else { return false }
        // Equal but for the Unicode form, which APFS ignores also where it is case-sensitive.
        if zip(above, source).allSatisfy({ $0 == $1 || $0.display == $1.display }) { return true }
        let fileSystem = try await fileSystem(directory.fileSystem)
        do {
            return try await !fileSystem.capabilities(at: discovery.source.path).caseSensitive
        } catch {
            // Without an answer the source is refused: a list without end is worse.
            _ = try Self.outcome(of: error)
            return true
        }
    }

    /// The components of where `directory` leads. A component that cannot be read is taken as it is.
    private nonisolated(nonsending) func resolve(_ directory: Location) async throws -> [FileName] {
        if let known = resolved[directory] { return known }
        let fileSystem = try await fileSystem(directory.fileSystem)
        var rest = Array(directory.path.components.reversed())
        var result: [FileName] = []
        var hops = 0
        while let name = rest.popLast() {
            // Only the target of a link can have these.
            if name.raw.elementsEqual(".".utf8) { continue }
            if name.raw.elementsEqual("..".utf8) {
                _ = result.popLast()
                continue
            }
            result.append(name)
            let entry: Entry
            do {
                entry = try await fileSystem.stat(try VFSPath(components: result), followSymlinks: false)
            } catch {
                _ = try Self.outcome(of: error)
                continue
            }
            guard entry.kind == .symlink, let target = entry.symlinkTarget, hops < Self.maxLinkHops else { continue }
            hops += 1
            result.removeLast()
            if target.hasPrefix("/") { result = [] }
            rest += target.split(separator: "/").reversed().map { FileName(raw: Data($0.utf8)) }
        }
        resolved[directory] = result
        return result
    }

    // MARK: A directory into itself by a second route

    /// Where the destination directory is for a source that holds it, or that is it.
    private struct Candidate {
        /// The index of the source.
        var source: Int
        /// On the file system of the source.
        var location: Location
        /// How far below the source.
        var depth: Int
    }

    /// The sources in `found` that hold `directory` or are it although their paths do not show it: through another
    /// connection to the same server, another mount point of the same share, or a firmlink. Where that is possible, a
    /// marker is made in `directory` and looked for through the source: one for all of `found`, because the look-up
    /// that ends first would take its own away from the others.
    private nonisolated(nonsending) func sourcesHolding(
        _ directory: Location, among found: [Discovery], windows: [FileSystemID: Int]
    ) async throws -> Set<Int> {
        let candidates = try await candidates(for: directory, among: found, windows: windows)
        guard !candidates.isEmpty || markerMayRemain else { return [] }
        let name = FolderMarker.name(for: jobID)
        let marks = try candidates.map { try $0.location.appending(name) }
        let destination = try await fileSystem(directory.fileSystem)
        let refusal = Mutex<VFSError?>(nil)
        defer { if let error = refusal.withLock({ $0 }) { warn(ofMarkerAt: directory.path, name, error) } }

        markerMayRemain = true
        let answer: Result<[Entry?], any Error>
        do {
            answer = try await FolderMarker.within(
                directory.path, on: destination, named: name,
                onRefusedRemoval: { error in refusal.withLock { $0 = error } },
                { [fileSystem] in
                    do {
                        return .success(try await Self.entries(at: marks, windows: windows, from: fileSystem))
                    } catch {
                        return .failure(error)
                    }
                })
        } catch {
            // Where the marker cannot be made, nothing can be copied to either.
            _ = try Self.outcome(of: error)
            markerMayRemain = false
            return []
        }
        markerMayRemain = false

        var holding: Set<Int> = []
        for (candidate, mark) in zip(candidates, try answer.get())
        where mark != nil && !holding.contains(candidate.source) {
            // A link below the source can lead there too, but the lister does not follow it.
            let path = candidate.location.path.components
            let between = try (1..<max(1, candidate.depth)).map {
                Location(
                    fileSystem: candidate.location.fileSystem, path: try VFSPath(components: path.dropLast($0)))
            }
            let entries = try await Self.entries(at: between, windows: windows, from: fileSystem)
            if !entries.contains(where: { $0?.kind == .symlink }) { holding.insert(candidate.source) }
        }
        return holding
    }

    /// `directory` is below a source only if a folder with the end of its path is there, and it is the source itself
    /// only if the names or the dates allow it. A mount that shows old dates or names can hide a candidate.
    private nonisolated(nonsending) func candidates(
        for directory: Location, among found: [Discovery], windows: [FileSystemID: Int]
    ) async throws -> [Candidate] {
        let folders = found.indices.filter { found[$0].isPutIntoFolder }
        guard !folders.isEmpty else { return [] }
        let end = try await resolve(directory)
        var below: [Candidate] = []
        var result: [Candidate] = []
        var undated: [Candidate] = []
        for index in folders {
            let source = found[index].source
            for depth in 0...end.count {
                // Only the target of a link can have a name that is none.
                guard let path = try? VFSPath(components: source.path.components + end.suffix(depth)) else { continue }
                let candidate = Candidate(
                    source: index, location: Location(fileSystem: source.fileSystem, path: path), depth: depth)
                if depth > 0 {
                    below.append(candidate)
                } else if let name = source.path.components.last, let other = end.last,
                    FoldedName(name) == FoldedName(other)
                {
                    result.append(candidate)
                } else {
                    undated.append(candidate)
                }
            }
        }
        let there = try await Self.entries(at: below.map(\.location), windows: windows, from: fileSystem)
        result += zip(below, there).filter { $1?.kind == .directory }.map(\.0)

        guard !undated.isEmpty, let path = try? VFSPath(components: end) else { return result }
        let place = [Location(fileSystem: directory.fileSystem, path: path)]
        guard let before = try await Self.entries(at: place, windows: windows, from: fileSystem)[0] else {
            return result
        }
        let sources = try await Self.entries(at: undated.map(\.location), windows: windows, from: fileSystem)
        let after = try await Self.entries(at: place, windows: windows, from: fileSystem)[0]
        // Earlier items of this job write into it meanwhile. Then its date says nothing.
        let hasChanged = before.modified != after?.modified
        for (candidate, entry) in zip(undated, sources) {
            guard let entry, hasChanged || Self.canBeOneDate(before.modified, entry.modified) else { continue }
            result.append(candidate)
        }
        return result
    }

    /// What is at each of `locations`, without following a link in the last place; nil if nothing can be read there.
    /// The file systems are asked at the same time, each for at most its window of entries.
    private static func entries(
        at locations: [Location], windows: [FileSystemID: Int],
        from fileSystem: @escaping @Sendable (FileSystemID) async throws -> any FileSystem
    ) async throws -> [Entry?] {
        try await withThrowingTaskGroup(of: [(Int, Entry?)].self) { group in
            for (id, indices) in Dictionary(grouping: locations.indices, by: { locations[$0].fileSystem }) {
                let window = windows[id] ?? 1
                group.addTask {
                    let fileSystem = try await fileSystem(id)
                    return try await withThrowingTaskGroup(of: (Int, Entry?).self) { group in
                        var answers: [(Int, Entry?)] = []
                        for (number, index) in indices.enumerated() {
                            if number >= window, let answer = try await group.next() { answers.append(answer) }
                            group.addTask { (index, try await entry(at: locations[index].path, on: fileSystem)) }
                        }
                        for try await answer in group { answers.append(answer) }
                        return answers
                    }
                }
            }
            var result = [Entry?](repeating: nil, count: locations.count)
            for try await answers in group {
                for (index, entry) in answers { result[index] = entry }
            }
            return result
        }
    }

    private static func entry(at path: VFSPath, on fileSystem: any FileSystem) async throws -> Entry? {
        try Task.checkCancellation()
        do {
            return try await fileSystem.stat(path, followSymlinks: false)
        } catch {
            _ = try outcome(of: error)
            return nil
        }
    }

    /// Two routes can show the date of one folder with different precision, or one of them without it.
    private static func canBeOneDate(_ one: Timestamp?, _ other: Timestamp?) -> Bool {
        guard let one, let other, one.zoneKnown, other.zoneKnown else { return true }
        let difference =
            Duration.seconds(one.seconds) + .nanoseconds(one.nanoseconds)
            - (.seconds(other.seconds) + .nanoseconds(other.nanoseconds))
        if one.precision == .nanosecond, other.precision == .nanosecond { return difference == .zero }
        let step = Duration.seconds(max(one.precision.seconds, other.precision.seconds))
        return (.zero - step)...step ~= difference
    }

    /// Once per run: the next batches would only say the same.
    private func warn(ofMarkerAt directory: VFSPath, _ name: FileName, _ error: VFSError) {
        guard !hasWarnedOfMarker else { return }
        hasWarnedOfMarker = true
        let path = "/" + (directory.components + [name]).map(\.display).joined(separator: "/")
        // Without the associated values, which can hold names and the text of a server.
        let reason = Mirror(reflecting: error).children.first?.label ?? "\(error)"
        log.warning("Could not remove the marker folder \(.path(path)): \(.public(reason))")
    }

    // MARK: Directories

    /// Leaves a directory that waits for a decision as it is, still to list: its children could only wait too, and
    /// where they go is part of the answer.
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
        if owner.isUndecided(directory.itemID) { return }
        let fileSystem = try await fileSystem(directory.source.fileSystem)
        // From a run that was interrupted in the middle of this directory.
        let recorded = try owner.journal.childNames(of: directory.itemID)
        var listing = fileSystem.list(directory.source.path).makeAsyncIterator()
        var found: [Discovery] = []
        var isFirst = true
        // A marker is no content, and goes while it is copied. A move takes it along: what stays would keep the folder.
        let leavesMarkers = parent.item.action == .copy && !parent.removeSourceAfter
        while true {
            let entries: [Entry]
            do {
                guard let next = try await listing.next(isolation: #isolation) else { break }
                entries = next
            } catch {
                let failure = try Self.outcome(of: error)
                // Nothing is left of it to delete, and the removal takes what is not there as done.
                if parent.item.action == .delete, case .notFound = failure { break }
                try fail(directory, with: failure, on: owner)
                return
            }
            // The listing decides how many entries come at once: it can be the whole directory.
            for entry in entries
            where !recorded.contains(entry.name) && !(leavesMarkers && FolderMarker.isMarker(entry))
                && excludes?(entry, directory.source) != true
            {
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
            if owner.isUndecided(directory.itemID) { return }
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
        // It is listed again after the answer.
        if owner.isUndecided(directory.itemID) { return }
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

        /// Throws `nameInvalid` for a name that cannot be part of a path. The destination is that of `follow`.
        init(_ entry: Entry, in directory: Location, _ parent: TransferItem) throws {
            self.init(
                source: try directory.appending(entry.name), action: parent.item.action,
                removeSourceAfter: parent.removeSourceAfter)
            read(entry)
        }

        /// A child does what its directory does, and goes where that is: keep-both can have given it another name.
        /// `parent` is the directory as it is when the child is saved.
        mutating func follow(_ parent: TransferItem) throws {
            // The children of a merging move are renamed one by one, if that is possible (transfers.md section 6.5).
            let isRenamed =
                parent.item.action == .copy && parent.removeSourceAfter && parent.item.conflict?.decision == .merge
                && parent.item.source?.fileSystem == parent.item.destination?.fileSystem
            action = isRenamed ? .moveByRename : parent.item.action
            removeSourceAfter = !isRenamed && parent.removeSourceAfter
            guard let into = parent.item.destination, let name = source.path.components.last else { return }
            destination = try Location(
                fileSystem: into.fileSystem, path: parent.item.resultPath ?? into.path
            ).appending(name)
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
            snapshot = Snapshot(entry)
        }

        /// The source directory is gone when the item is done.
        var isRemovedDirectory: Bool {
            kind == .directory && (action == .delete || action == .moveByRename || removeSourceAfter)
        }

        /// A source that no item will be performed for. Without a snapshot Retry looks at it again. With one it would
        /// take the item for a directory that only has to be listed, and empty one that was refused.
        mutating func refuse(_ error: VFSError) {
            self.error = error
            snapshot = nil
        }

        /// A directory that can hold the folder that it is put into.
        var isPutIntoFolder: Bool {
            error == nil && kind == .directory && (action == .copy || action == .moveByRename)
        }

        mutating func refuseItself() { error = .nameInvalid(source.path.components.last?.display ?? "") }

        /// A link that is copied has to be created at the destination.
        var isCopiedLink: Bool { kind == .symlink && action == .copy }
    }

    /// Makes items of one batch: top-level ones, or children of `parent`. `isLast` if it has no more children.
    /// False if `parent` ended while it was being listed: then `found` is dropped and the directory counts as listed.
    /// False also if `parent` waits for a decision: then `found` is dropped, and the directory is still to list.
    @discardableResult
    private func save(
        _ found: [Discovery], _ plan: Plan, in parent: PendingDirectory? = nil, isLast: Bool = false,
        on owner: isolated some ExpansionOwner
    ) async throws -> Bool {
        let root = plan.destinationRoot(of: parent.map { owner.currentItem($0.itemID) })
        if let root, destinationHasLinks[root] == nil, found.contains(where: \.isCopiedLink) {
            destinationHasLinks[root] = try await fileSystem(root.fileSystem).capabilities(at: root.path).symlinks
        }
        try await waitForRoom(on: owner)

        // From here to the end without an await, so that nobody changes the job in between.
        var found = found
        if let parent {
            let directory = owner.currentItem(parent.itemID)
            if directory.item.state.endsListing {
                try saveListed(parent, on: owner)
                return false
            }
            if owner.isUndecided(parent.itemID) { return false }
            for index in found.indices { try found[index].follow(directory) }
        }
        var job = owner.currentJob(jobID)
        var items: [TransferItem] = []
        var directories: [PendingDirectory] = []
        for discovery in found {
            let isSkipped = discovery.isCopiedLink && root.flatMap { destinationHasLinks[$0] } == false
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
            if item.isExpanded, discovery.error == nil {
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
        try owner.journal.save(
            job, items: items, listed: [listed].compactMap(\.self), discovered: discovered)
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
        if recorded.isInterruption { throw error }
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
    /// In the destination directory.
    var finalName: FileName? { newName ?? location.path.components.last }
}

extension Location {
    fileprivate func appending(_ name: FileName) throws -> Location {
        Location(fileSystem: fileSystem, path: try path.appending(name))
    }
}
