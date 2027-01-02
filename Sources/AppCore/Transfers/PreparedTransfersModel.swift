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
        case sourceIsMissing, destinationIsMissing, connectionWasDeleted, notConnected
        /// Of a move, as for Move to Other Pane.
        case needsOneVolume
        /// Another entry for the folder has the name, and one would replace the other.
        case nameIsTaken
        /// It would take or replace what another entry needs, and can start after that one.
        case waitsForAnother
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
    /// By name.
    public internal(set) var savedLists: [SavedTransferList] = []
    /// The file has been read, and what changes is kept.
    public private(set) var canKeepLists = false

    @ObservationIgnored private let transfers: TransferQueueModel
    /// nil when the entries are not kept, or not any more.
    @ObservationIgnored private var store: TransferListStore?
    @ObservationIgnored private let fileSystem: @Sendable (FileSystemID) -> (any FileSystem)?
    /// nil when they could not be read.
    @ObservationIgnored private let savedConnections: @Sendable () async -> Set<ConnectionID>?
    @ObservationIgnored private let isConnected: @MainActor (FileSystemID) -> Bool
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var saving: Task<Void, Never>?
    /// What is in the file, as far as known.
    @ObservationIgnored private var kept = TransferListContent()
    /// As in `FileCommandsModel`. Settable for tests.
    @ObservationIgnored var isOneVolume: @Sendable ([VFSPath], VFSPath) async -> Bool = areOnOneVolume

    @ObservationIgnored private let settings: SettingsModel

    package init(
        transfers: TransferQueueModel, store: TransferListStore?,
        fileSystem: @escaping @Sendable (FileSystemID) -> (any FileSystem)? = { _ in nil },
        savedConnections: @escaping @Sendable () async -> Set<ConnectionID>? = { nil },
        isConnected: @escaping @MainActor (FileSystemID) -> Bool = { $0 == .local },
        settings: SettingsModel = SettingsModel()
    ) {
        self.settings = settings
        self.transfers = transfers
        self.store = store
        self.fileSystem = fileSystem
        self.savedConnections = savedConnections
        self.isConnected = isConnected
        if let store { loading = Task { await load(store) } }
    }

    // MARK: - Collecting

    public func add(_ operation: PreparedTransfer.Operation, _ sources: [Location], to destination: Location) {
        add(sources.map { PreparedTransfer(operation: operation, source: $0, destination: destination) })
    }

    func add(_ new: [PreparedTransfer]) { replaceEntries(with: entries + new) }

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

        // What is added from here on is for the next Go.
        let asked = entries
        let found = await obstacles(among: asked, policy)
        addReasons(found)
        let ready = asked.filter { found[$0] == nil }
        var hasFailed = false
        for group in Self.groups(of: ready) {
            // The user can have removed some meanwhile.
            let sources = group.entries.filter(Set(entries).contains)
            guard !sources.isEmpty else { continue }
            do {
                try await transfers.submit(
                    settings.spec(group.id.jobOperation(sources), policy: policy), from: window)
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
        // The engine would connect for a question about a folder there. A connection need not be saved while it is open.
        let saved = await savedConnections()
        for entry in entries {
            let closed = [entry.source, entry.destination].map(\.fileSystem).filter { !isConnected($0) }
                .compactMap(\.connectionID)
            if closed.isEmpty { continue }
            found[entry] = saved.map { $0.isSuperset(of: closed) } == false ? .connectionWasDeleted : .notConnected
        }
        let missing = await missing(Set(entries.filter { found[$0] == nil }.map(\.source)))
        for entry in entries where missing.contains(entry.source) { found[entry] = .sourceIsMissing }

        for group in Self.groups(of: entries.filter { found[$0] == nil }) where group.id.operation == .move {
            let destination = group.id.destination
            for entry in group.entries where entry.source.fileSystem != destination.fileSystem {
                found[entry] = .needsOneVolume
            }
            let local = group.entries.filter { found[$0] == nil && destination.fileSystem == .local }
            if local.isEmpty { continue }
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
        let staying = entries.filter { found[$0] != nil && found[$0] != .sourceIsMissing }
        return found.merging(Self.clashes(among: left, staying: staying, policy)) { old, _ in old }
    }

    /// What would get into the way of another entry, as the jobs run at the same time. `staying` are entries that cannot
    /// start now, and whose items have to be there when they can.
    private static func clashes(
        among entries: [PreparedTransfer], staying: [PreparedTransfer], _ policy: ConflictPolicy
    ) -> [PreparedTransfer: Reason] {
        var found: [PreparedTransfer: Reason] = [:]
        let all = entries + staying
        var (copied, moved) = (Places(), Places())
        for entry in all {
            if entry.operation == .copy {
                copied.insert(Place(entry.source))
            } else {
                moved.insert(Place(entry.source))
            }
        }

        if policy == .overwrite || policy == .overwriteIfNewer {
            // Nobody is asked, so nothing may replace what another entry brings or still has to read.
            let targets = Dictionary(grouping: entries, by: Place.init(targetOf:))
            for (target, same) in targets {
                let isInAnother = target.folders.contains { targets[$0] != nil }
                let isReadByAnother = copied.touches(target) || moved.hasSomethingIn(target)
                for entry in same {
                    if same.count > 1 {
                        found[entry] = .nameIsTaken
                    } else if isInAnother || isReadByAnother && !Place(entry.source).touches(target) {
                        found[entry] = .waitsForAnother
                    }
                }
            }
        }

        var destinations = Places()
        for entry in all { destinations.insert(Place(entry.destination)) }
        var started = Places()
        for entry in entries where entry.operation == .move && found[entry] == nil {
            let source = Place(entry.source)
            let isDestination =
                destinations.hasSomethingIn(source) && !Place(entry.destination).isIn(source)
            if copied.touches(source) || started.touches(source) || isDestination {
                found[entry] = .waitsForAnother
            } else {
                started.insert(source)
            }
        }
        return found
    }

    /// A path for which the case and the form of the letters do not matter, as they need not on the disk.
    private struct Place: Hashable {
        private var fileSystem: FileSystemID
        private var names: [String]

        init(_ location: Location) {
            fileSystem = location.fileSystem
            names = location.path.components.map { $0.display.folding(options: .caseInsensitive, locale: nil) }
        }

        init(targetOf entry: PreparedTransfer) {
            self.init(entry.destination)
            names.append(entry.source.path.name.folding(options: .caseInsensitive, locale: nil))
        }

        /// The folders that it is in.
        var folders: some Sequence<Place> {
            (0..<names.count).lazy.map { count in
                var folder = self
                folder.names.removeSubrange(count...)
                return folder
            }
        }

        func isIn(_ other: Place) -> Bool { fileSystem == other.fileSystem && names.starts(with: other.names) }

        func touches(_ other: Place) -> Bool { isIn(other) || other.isIn(self) }
    }

    private struct Places {
        private var items: Set<Place> = []
        private var folders: Set<Place> = []

        mutating func insert(_ place: Place) {
            items.insert(place)
            folders.formUnion(place.folders)
        }

        /// Or the place itself.
        func hasSomethingIn(_ place: Place) -> Bool { items.contains(place) || folders.contains(place) }

        /// Or the place is in one of them.
        func touches(_ place: Place) -> Bool { hasSomethingIn(place) || place.folders.contains(where: items.contains) }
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
            savedLists = Self.sorted(loaded.lists.lists)
            canKeepLists = true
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
        TransferListContent(
            prepared: PreparedTransfers(entries: entries, policy: policy), lists: savedLists)
    }

    /// One save at a time, and the last one has everything. One that failed waits for the next change.
    func changed() {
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

    /// Returns when the file has been read and everything is in it, or that has failed.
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
