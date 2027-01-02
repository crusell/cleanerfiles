import EngineProtocol
import TransferEngine
import VFS

/// One item of a side, which is looked at again just before a sync acts on it, and its removal (transfers.md section 18.6).
///
/// What is not as it was compared is thrown as a `ConflictOutcome`. Every other error goes through: then nothing is known.
struct ComparedItem: Sendable {
    let fileSystem: any FileSystem
    let location: Location
    private let side: ComparedSide
    /// Below the root of the side.
    private let names: [FileName]
    private let exclusions: Exclusions
    private let control: RunControl

    init(_ fileSystem: (any FileSystem)?, _ location: Location?, of sync: SyncSpec, control: RunControl) throws {
        guard let fileSystem, let location, let (root, names) = sync.place(of: location) else {
            throw VFSError.unsupported(operation: "syncExecution")
        }
        self.fileSystem = fileSystem
        self.location = location
        self.names = names
        self.control = control
        side = ComparedSide(fileSystem: fileSystem, location: root)
        exclusions = Exclusions(patterns: sync.exclude, includeHidden: sync.includeHidden)
    }

    private func hasTrash(_ folder: VFSPath) async throws -> Bool {
        try await fileSystem.capabilities(at: folder).trash
    }

    /// Whether it goes to the Trash. The app tells the user by the disk of the synced folder, so an item on another disk
    /// in it is not deleted for good when that one has a Trash.
    func goesToTrash() async throws -> Bool {
        if try await hasTrash(location.path.parent ?? location.path) { return true }
        if try await hasTrash(side.location.path) { throw ConflictOutcome.skipped(.noTrash) }
        return false
    }

    /// Nil if it is not there. Does not follow a link.
    func look() async throws -> Entry? {
        do {
            return try await fileSystem.stat(location.path, followSymlinks: false)
        } catch VFSError.notFound, VFSError.notADirectory {
            return nil
        }
    }

    /// Returns what is in it if it is a folder, and looks at that only `withContents`.
    @discardableResult
    func check(
        _ seen: SyncExpectation.Seen?, withContents: Bool = true
    ) async throws -> [SyncExpectation.Removable] {
        let entry = try await look()
        guard let seen else {
            if entry != nil { throw ConflictOutcome.skipped(.changedSinceComparison) }
            return []
        }
        guard let entry, seen.matches(entry) else { throw ConflictOutcome.skipped(.changedSinceComparison) }
        guard entry.kind == .directory, withContents else { return [] }
        let (contents, digest, items) = try await readFolder()
        // Without contents the plan has not looked at them, and then it does not delete the folder either.
        if let earlier = seen.contents {
            if contents.excluded > earlier.excluded { throw ConflictOutcome.skipped(.excludedItemAppeared) }
            if contents != earlier { throw ConflictOutcome.skipped(.changedSinceComparison) }
            // The counts stay the same when a file gets another name, or an older one of its size takes its place.
            if let earlierDigest = seen.contentsDigest, digest != earlierDigest {
                throw ConflictOutcome.skipped(.changedSinceComparison)
            }
        }
        return items
    }

    /// What is left of it after a removal that was interrupted. `earlier` is what was in it before. Nil if it is gone.
    func checkRest(
        _ seen: SyncExpectation.Seen, of earlier: [SyncExpectation.Removable]
    ) async throws -> [SyncExpectation.Removable]? {
        guard let entry = try await look() else { return nil }
        guard seen.matches(entry) else { throw ConflictOutcome.skipped(.changedSinceComparison) }
        guard entry.kind == .directory else { return [] }
        let (contents, _, items) = try await readFolder()
        // A folder with such items is never removed.
        if contents.excluded > 0 { throw ConflictOutcome.skipped(.excludedItemAppeared) }
        let known = Dictionary(earlier.map { ($0.names, $0) }, uniquingKeysWith: { first, _ in first })
        for item in items {
            guard let before = known[item.names], before.kind == item.kind,
                item.kind == .directory || before.snapshot.isSame(as: item.snapshot)
            else { throw ConflictOutcome.skipped(.changedSinceComparison) }
        }
        return items
    }

    /// A folder comes before what is in it.
    private func readFolder() async throws -> (
        SyncPlanEntry.Contents, digest: UInt64, [SyncExpectation.Removable]
    ) {
        var digest = FolderDigest()
        var items: [SyncExpectation.Removable] = []
        do {
            let contents = try await folderContents(
                of: names, exclusions: exclusions,
                list: { directory in
                    try control.throwIfStopped()
                    return try await side.list(directory)
                },
                visit: { directory, entries in
                    let below = directory.dropFirst(names.count)
                    digest.add(entries, in: below)
                    items += entries.map {
                        SyncExpectation.Removable(
                            names: below + [$0.name], kind: $0.kind, snapshot: Snapshot(compared: $0))
                    }
                })
            return (contents, digest.value, items)
        } catch VFSError.notFound, VFSError.notADirectory {
            // A folder has gone while this was reading.
            throw ConflictOutcome.skipped(.changedSinceComparison)
        }
    }

    /// Removes the item for good, and of a folder exactly `items`, which are as `check` returned them. Never more: a folder
    /// that has got something new by now stays, and so does that.
    func remove(_ items: [SyncExpectation.Removable], isDirectory: Bool) async throws {
        do {
            let files = try items.filter { $0.kind != .directory }.map { try path(of: $0) }
            if !files.isEmpty, try await fileSystem.capabilities(at: location.path).bulkRemove {
                for start in stride(from: 0, to: files.count, by: ReadyItems.removalItems) {
                    try control.throwIfStopped()
                    let part = Array(files[start...].prefix(ReadyItems.removalItems))
                    if let error = try await fileSystem.removeManyIfPresent(part).values.first { throw error }
                }
            } else {
                for file in files { try await remove(file, isDirectory: false) }
            }
            for folder in items.reversed() where folder.kind == .directory {
                try await remove(path(of: folder), isDirectory: true)
            }
            try await remove(location.path, isDirectory: isDirectory)
        } catch VFSError.directoryNotEmpty, VFSError.isADirectory, VFSError.notADirectory {
            throw ConflictOutcome.skipped(.changedSinceComparison)
        }
    }

    private func remove(_ path: VFSPath, isDirectory: Bool) async throws {
        try control.throwIfStopped()
        try await fileSystem.removeIfPresent(path, isDirectory: isDirectory)
    }

    private func path(of item: SyncExpectation.Removable) throws -> VFSPath {
        try VFSPath(components: location.path.components + item.names)
    }
}

extension RunControl {
    /// To be asked between two calls.
    func throwIfStopped() throws {
        if stop != nil { throw CancellationError() }
        try Task.checkCancellation()
    }
}

extension SyncSpec {
    /// The root that `location` is below, and its names from there. Nil if it is on neither side.
    func place(of location: Location) -> (root: Location, names: [FileName])? {
        // Both roots can be on one file system.
        let root = [left, right].filter {
            $0.fileSystem == location.fileSystem && location.path.components.starts(with: $0.path.components)
        }.max { $0.path.components.count < $1.path.components.count }
        return root.map { ($0, Array(location.path.components.dropFirst($0.path.components.count))) }
    }
}
