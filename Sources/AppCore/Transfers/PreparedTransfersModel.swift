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

    public var groups: [Group] { Self.groups(of: entries) }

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

        let connections = await savedConnections()
        var ready: [PreparedTransfer] = []
        var found: [PreparedTransfer: Reason] = [:]
        for entry in entries {
            if let reason = await reason(against: entry, connections) {
                found[entry] = reason
            } else {
                ready.append(entry)
            }
        }
        addReasons(found)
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

    /// Anything else that is wrong the engine finds out, and the row of the job says it.
    private func reason(against entry: PreparedTransfer, _ connections: Set<ConnectionID>?) async -> Reason? {
        let needed = [entry.source, entry.destination].compactMap(\.fileSystem.connectionID)
        if let connections, !connections.isSuperset(of: needed) { return .connectionWasDeleted }
        if await isMissing(entry.source) { return .sourceIsMissing }
        if entry.operation == .move, needed.isEmpty,
            await !isOneVolume([entry.source.path], entry.destination.path)
        {
            return await isMissing(entry.destination) ? .destinationIsMissing : .needsOneVolume
        }
        return nil
    }

    private func isMissing(_ location: Location) async -> Bool {
        do {
            _ = try await fileSystem(location.fileSystem)?.stat(location.path, followSymlinks: false)
            return false
        } catch {
            if case .notFound = TransferQueueModel.vfsError(error) { return true }
            return false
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
        } catch {
            if case .newerVersion = error as? StoreFileError { problem = .newerVersion } else { problem = .notRead }
            self.store = nil
            loading = nil
        }
    }

    private var content: TransferListContent {
        TransferListContent(prepared: PreparedTransfers(entries: entries, policy: policy))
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
