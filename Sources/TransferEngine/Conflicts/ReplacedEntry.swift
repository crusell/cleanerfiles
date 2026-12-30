import EngineProtocol
import VFS

/// What a decision of the user gives up: the folder of Replace Folder, what is of another type, or a partial file
/// (transfers.md sections 9.2 and 9.4).
struct ReplacedEntry: Sendable {
    let work: ItemWork
    let fileSystem: any FileSystem
    let path: VFSPath
    /// The kind that was decided about.
    let kind: Entry.Kind

    /// Moves it to the Trash where there is one, and otherwise removes it for good. An error of the Trash never leads
    /// to the second.
    func remove() async throws {
        // A long copy can lie between the decision and this.
        guard let entry = try await fileSystem.entryIfPresent(at: path) else { return }
        guard entry.kind == kind else { throw VFSError.alreadyExists(path) }
        if kind == .directory {
            try await checkSources()
            // The files of the other item would fail, or go into the new folder.
            if try await work.isBeingFilled(Location(fileSystem: fileSystem.id, path: path)) {
                throw VFSError.replacedIsInUse
            }
        }
        try work.throwIfStopRequested()
        if kind == .directory {
            try await work.willReplaceFolder(Location(fileSystem: fileSystem.id, path: path))
        }
        if try await fileSystem.capabilities(at: path.parent ?? path).trash {
            do { _ = try await fileSystem.trash(path) } catch VFSError.notFound {}
        } else {
            try await remove(path, kind)
        }
    }

    /// Depth first. A link is removed itself.
    private func remove(_ path: VFSPath, _ kind: Entry.Kind) async throws {
        try work.throwIfStopRequested()
        if kind == .directory {
            // Read to its end first: a session with one channel cannot remove during a listing.
            var entries: [Entry] = []
            do {
                for try await batch in fileSystem.list(path) { entries += batch }
            } catch VFSError.notFound {
                // SeaweedFS goes on listing a folder that went with its last object.
                return
            }
            if try await fileSystem.capabilities(at: path).bulkRemove {
                let others = entries.filter { $0.kind != .directory }
                entries.removeAll { $0.kind != .directory }
                try await removeAtOnce(try others.map { try path.appending($0.name) })
            }
            for entry in entries { try await remove(path.appending(entry.name), entry.kind) }
            try work.throwIfStopRequested()
        }
        try await fileSystem.removeIfPresent(path, isDirectory: kind == .directory)
    }

    private func removeAtOnce(_ paths: [VFSPath]) async throws {
        for start in stride(from: 0, to: paths.count, by: ReadyItems.removalItems) {
            try work.throwIfStopRequested()
            let part = Array(paths[start...].prefix(ReadyItems.removalItems))
            if let error = try await fileSystem.removeManyIfPresent(part).values.first { throw error }
        }
    }

    // MARK: The source in the folder

    /// Throws if the folder holds a source of the job, or if that cannot be told. By the paths, and by a marker for the
    /// ways that the paths do not show: another connection, another mount point, a firmlink, a link, or a spelling.
    private func checkSources() async throws {
        let (source, from) = try work.requiredSource
        let folder = path.components
        let sources = locations + [Location(fileSystem: source.id, path: from)]
        guard !sources.contains(where: { $0.fileSystem == fileSystem.id && $0.path.components.starts(with: folder) })
        else { throw VFSError.replacedHoldsSource }

        let name = work.markerName
        // A source can be the folder itself, or below it.
        let own = Set(sources.filter { $0.fileSystem == source.id }.map(\.path))
        var above: Set<VFSPath> = []
        for path in own {
            var next = path.parent
            while let folder = next, above.insert(folder).inserted { next = folder.parent }
        }
        let isSeenFromSource = { @Sendable [above] () async throws -> Bool in
            for folder in above {
                try work.throwIfStopRequested()
                if try await source.entryIfPresent(at: folder.appending(name)) != nil { return true }
            }
            for path in own.subtracting(above) {
                try work.throwIfStopRequested()
                // Not through a link, which stays when the folder that it leads to goes. And servers do not agree on
                // what they answer for a path below a file.
                guard try await source.entryIfPresent(at: path)?.kind == .directory else { continue }
                if try await source.entryIfPresent(at: path.appending(name)) != nil { return true }
            }
            return false
        }
        if try await FolderMarker.within(path, on: fileSystem, named: name, isSeenFromSource) {
            throw VFSError.replacedHoldsSource
        }
    }

    private var locations: [Location] {
        switch work.spec.operation {
        case .copy(let sources, _), .move(let sources, _): sources.map(\.location)
        default: []
        }
    }
}
