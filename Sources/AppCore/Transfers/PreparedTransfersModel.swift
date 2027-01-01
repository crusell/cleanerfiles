import ConnectionStore
import EngineProtocol
import Foundation
import LocalFS
import Observation
import VFS

/// The copies and moves that the user has collected and not started (transfers.md section 5.1), for all windows. The
/// engine learns of them at Go.
@MainActor @Observable public final class PreparedTransfersModel {
    /// Why an entry was not started at the last Go.
    public enum Reason: Equatable, Sendable {
        case sourceIsMissing, destinationIsMissing, connectionWasDeleted
        /// Of a move, as for Move to Other Pane.
        case needsOneVolume
        /// Another entry for the folder has the name, and one would replace the other.
        case nameIsTaken
        /// A move, and another entry still needs the item, something in it, or a folder that it is in.
        case isUsedByAnother
        case notAccepted(VFSError)
    }

    /// Of the file that the entries are kept in.
    public enum Problem: Equatable, Sendable {
        /// The old file has this name now.
        case damaged(setAsideAs: String)
        /// A newer version of the app has written it. It stays as it is, and so nothing is saved.
        case newerVersion
        /// Nothing is saved either.
        case notRead
        case notSaved
    }

    /// What becomes one job.
    public struct Group: Identifiable, Equatable, Sendable {
        public struct ID: Hashable, Sendable {
            public let operation: PreparedTransfer.Operation
            public let destination: Location

            package init(operation: PreparedTransfer.Operation, destination: Location) {
                self.operation = operation
                self.destination = destination
            }
        }
        public let id: ID
        public fileprivate(set) var entries: [PreparedTransfer]
    }

    /// In the order in which they were added, each once.
    public private(set) var entries: [PreparedTransfer] = []
    public private(set) var groups: [Group] = []
    /// Ask again once the list is empty, so that a choice to replace is for one list only.
    public var policy = PreparedTransfers.Policy.ask { didSet { if policy != oldValue { changed() } } }
    public private(set) var reasons: [PreparedTransfer: Reason] = [:]
    public private(set) var problem: Problem?
    /// Go is under way.
    public private(set) var isStarting = false

    @ObservationIgnored private let transfers: TransferQueueModel
    /// nil when the entries are not kept, or not any more.
    @ObservationIgnored private var store: TransferListStore?
    @ObservationIgnored private let fileSystem: @Sendable (FileSystemID) -> (any FileSystem)?
    /// nil when they could not be read.
    @ObservationIgnored private let savedConnections: @Sendable () async -> Set<ConnectionID>?
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// What is in the file, as far as known.
    @ObservationIgnored private var kept = TransferListContent()
    /// As in `FileCommandsModel`. Settable for tests.
    @ObservationIgnored var isOneVolume: @Sendable ([VFSPath], VFSPath) async -> Bool = areOnOneVolume

    package init(
        transfers: TransferQueueModel, store: TransferListStore?,
        fileSystem: @escaping @Sendable (FileSystemID) -> (any FileSystem)? = { _ in nil },
        savedConnections: @escaping @Sendable () async -> Set<ConnectionID>? = { nil }
    ) {
        self.transfers = transfers
        self.store = store
        self.fileSystem = fileSystem
        self.savedConnections = savedConnections
        if let store { loading = Task { await load(store) } }
    }

    // MARK: - Collecting

    public func add(_ operation: PreparedTransfer.Operation, _ sources: [Location], to destination: Location) {
        replaceEntries(
            with: entries
                + sources.map { PreparedTransfer(operation: operation, source: $0, destination: destination) })
    }

    public func remove(_ removed: Set<PreparedTransfer>) {
        replaceEntries(with: entries.filter { !removed.contains($0) })
    }

    public func setOperation(_ operation: PreparedTransfer.Operation, of group: Group.ID) {
        change(group) { $0.operation = operation }
    }

    public func setDestination(_ destination: Location, of group: Group.ID) {
        change(group) { $0.destination = destination }
    }

    /// Not during Go, which would then start the old ones and leave the new ones.
    private func change(_ group: Group.ID, _ body: (inout PreparedTransfer) -> Void) {
        guard !isStarting else { return }
        replaceEntries(
            with: entries.map { entry in
                var entry = entry
                if Self.group(of: entry) == group { body(&entry) }
                return entry
            })
    }

    private func replaceEntries(with new: [PreparedTransfer]) {
        var seen: Set<PreparedTransfer> = []
        let new = new.filter { seen.insert($0).inserted }
        guard new != entries else { return }
        entries = new
        groups = Self.groups(of: new)
        if new.isEmpty { policy = .ask }
        reasons = reasons.filter { seen.contains($0.key) }
        changed()
    }

    private static func group(of entry: PreparedTransfer) -> Group.ID {
        Group.ID(operation: entry.operation, destination: entry.destination)
    }

    private static func groups(of entries: [PreparedTransfer]) -> [Group] {
        var groups: [Group] = []
        var places: [Group.ID: Int] = [:]
        for entry in entries {
            let id = group(of: entry)
            if let place = places[id] {
                groups[place].entries.append(entry)
            } else {
                places[id] = groups.count
                groups.append(Group(id: id, entries: [entry]))
            }
        }
        return groups
    }

    // MARK: - Go

    /// Submits one job for each operation and folder, as jobs of the window, which can then undo its moves. What cannot
    /// start stays with its reason. Does nothing while another Go is under way.
    public func go(from window: WindowID) async {
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }
        await loading?.value
        reasons = [:]
        let policy = policy.conflictPolicy

        let found = await obstacles(among: entries, policy)
        addReasons(found)
        let ready = entries.filter { found[$0] == nil }
        var hasFailed = false
        for group in Self.groups(of: ready) {
            // The user can have removed some meanwhile.
            let sources = group.entries.filter(Set(entries).contains)
            guard !sources.isEmpty else { continue }
            do {
                try await transfers.submit(
                    JobSpec(operation: group.id.jobOperation(sources), conflictPolicy: policy), from: window)
                remove(Set(sources))
            } catch {
                let reason = Reason.notAccepted(TransferQueueModel.vfsError(error))
                addReasons(Dictionary(uniqueKeysWithValues: sources.map { ($0, reason) }))
                hasFailed = true
            }
        }
        // Finds out whether the queue can be read at all, and the panel then says so.
        if hasFailed { await transfers.load() }
    }

    private func addReasons(_ new: [PreparedTransfer: Reason]) {
        let left = Set(entries)
        reasons.merge(new.filter { left.contains($0.key) }) { _, new in new }
    }

    /// Why some of them cannot start. Anything else that is wrong the engine finds out, and the row of the job says it.
    private func obstacles(
        among entries: [PreparedTransfer], _ policy: ConflictPolicy
    ) async -> [PreparedTransfer: Reason] {
        var found: [PreparedTransfer: Reason] = [:]
        if let connections = await savedConnections() {
            for entry in entries {
                let needed = [entry.source, entry.destination].compactMap(\.fileSystem.connectionID)
                if !connections.isSuperset(of: needed) { found[entry] = .connectionWasDeleted }
            }
        }
        let missing = await missing(Set(entries.filter { found[$0] == nil }.map(\.source)))
        for entry in entries where missing.contains(entry.source) { found[entry] = .sourceIsMissing }

        for group in Self.groups(of: entries.filter { found[$0] == nil }) where group.id.operation == .move {
            let destination = group.id.destination
            let local = group.entries.filter { $0.source.fileSystem == .local && destination.fileSystem == .local }
            if await isOneVolume(local.map(\.source.path), destination.path) { continue }
            let isMissing = await !self.missing([destination]).isEmpty
            for entry in local {
                if isMissing {
                    found[entry] = .destinationIsMissing
                } else if await !isOneVolume([entry.source.path], destination.path) {
                    found[entry] = .needsOneVolume
                }
            }
        }
        let left = entries.filter { found[$0] == nil }
        return found.merging(Self.clashes(among: left, policy)) { old, _ in old }
    }

    /// What would get into the way of another entry, as the jobs run at the same time.
    private static func clashes(
        among entries: [PreparedTransfer], _ policy: ConflictPolicy
    ) -> [PreparedTransfer: Reason] {
        var found: [PreparedTransfer: Reason] = [:]
        if policy == .overwrite || policy == .overwriteIfNewer {
            // The second would replace the first without a question. Case and form of the letters may not matter there.
            let byTarget = Dictionary(grouping: entries) {
                Target(folder: $0.destination, name: $0.source.path.name.lowercased())
            }
            for same in byTarget.values where same.count > 1 { for entry in same { found[entry] = .nameIsTaken } }
        }
        var used = Used()
        for entry in entries where entry.operation == .copy && found[entry] == nil { used.insert(entry.source) }
        for entry in entries where entry.operation == .move && found[entry] == nil {
            if used.overlaps(entry.source) { found[entry] = .isUsedByAnother } else { used.insert(entry.source) }
        }
        return found
    }

    private struct Target: Hashable {
        var folder: Location
        var name: String
    }

    private struct Used {
        private var items: Set<Location> = []
        private var folders: Set<Location> = []

        mutating func insert(_ item: Location) {
            items.insert(item)
            folders.formUnion(Self.folders(of: item))
        }

        func overlaps(_ item: Location) -> Bool {
            items.contains(item) || folders.contains(item) || Self.folders(of: item).contains(where: items.contains)
        }

        private static func folders(of item: Location) -> [Location] {
            sequence(first: item.path, next: \.parent).dropFirst().map {
                Location(fileSystem: item.fileSystem, path: $0)
            }
        }
    }

    /// Several at a time, as each can take a round trip.
    private func missing(_ locations: Set<Location>) async -> Set<Location> {
        await withTaskGroup(of: Location?.self) { [fileSystem] tasks in
            var (rest, missing) = (locations.makeIterator(), Set<Location>())
            func addNext() {
                guard let location = rest.next() else { return }
                tasks.addTask {
                    do {
                        _ = try await fileSystem(location.fileSystem)?.stat(location.path, followSymlinks: false)
                    } catch {
                        if case .notFound = error as? VFSError { return location }
                    }
                    return nil
                }
            }
            for _ in 0..<8 { addNext() }
            while let found = await tasks.next() {
                if let found { missing.insert(found) }
                addNext()
            }
            return missing
        }
    }

    // MARK: - The file

    public func dismissProblem() { problem = nil }

    /// What was added meanwhile comes after what is in the file.
    private func load(_ store: TransferListStore) async {
        do {
            let loaded = try await store.load()
            if let name = loaded.damagedFile { problem = .damaged(setAsideAs: name) }
            loading = nil
            kept = loaded.lists
            let (new, old) = (entries, loaded.lists.prepared)
            if policy == .ask { policy = old.policy }
            replaceEntries(with: old.entries + new)
            changed()
        } catch {
            if case .newerVersion = error as? StoreFileError { problem = .newerVersion } else { problem = .notRead }
            self.store = nil
            loading = nil
        }
    }

    private var content: TransferListContent {
        var content = kept
        content.prepared = PreparedTransfers(entries: entries, policy: policy)
        return content
    }

    /// One save at a time, and the last one has everything. One that failed waits for the next change.
    private func changed() {
        guard let store, loading == nil, saving == nil, content != kept else { return }
        saving = Task {
            var tried: TransferListContent?
            while content != tried {
                let content = content
                tried = content
                do {
                    try await store.save(content)
                    kept = content
                    if problem == .notSaved { problem = nil }
                } catch {
                    problem = .notSaved
                }
            }
            saving = nil
        }
    }

    /// Returns when the file has been read and everything is in it. For tests.
    func saved() async {
        await loading?.value
        await saving?.value
    }
}

extension PreparedTransfersModel.Group.ID {
    fileprivate func jobOperation(_ entries: [PreparedTransfer]) -> JobSpec.Operation {
        let sources = entries.map { SourceRef(location: $0.source) }
        return switch operation {
        case .copy: .copy(sources: sources, destinationDirectory: destination)
        case .move: .move(sources: sources, destinationDirectory: destination)
        }
    }
}

extension PreparedTransfers.Policy {
    fileprivate var conflictPolicy: ConflictPolicy {
        switch self {
        case .ask: .ask
        case .skip: .skip
        case .overwrite: .overwrite
        case .overwriteIfNewer: .overwriteIfNewer
        case .keepBoth: .keepBoth
        }
    }
}
