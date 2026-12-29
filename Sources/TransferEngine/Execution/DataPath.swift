import EngineProtocol
import VFS

/// What the queue performs its items with (transfers.md section 6).
///
/// It creates nothing where nothing can be created, and merges, replaces or removes only what it is asked to. Errors of
/// the backend go through unchanged.
package struct DataPath: ItemPerformer {
    private let chunkSize: Int

    package init(chunkSize: Int = ItemCopy.chunkSize) {
        self.chunkSize = chunkSize
    }

    package func perform(_ work: ItemWork) async throws -> ItemDetails {
        if work.phase == .start { return try await start(work) }
        try await finish(work)
        return ItemDetails(work.item)
    }

    package func removeMany(
        _ items: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> [JobItemID: VFSError] {
        let failures = try await fileSystem.removeMany(items.compactMap { $0.item.source?.path })
        var failed: [JobItemID: VFSError] = [:]
        for item in items {
            switch item.item.source.flatMap({ failures[$0.path] }) {
            // Not there is what was wanted, also after an interrupted call that had removed it.
            case nil, .notFound?: break
            case let error?: failed[item.item.id] = error
            }
        }
        return failed
    }

    package func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await ItemCopy.discard(item, on: destination)
    }

    // MARK: Starting

    private func start(_ work: ItemWork) async throws -> ItemDetails {
        let item = work.item
        var details = ItemDetails(item)
        switch item.item.action {
        case .copy:
            guard item.item.kind == .directory else {
                return try await ItemCopy(work, removesSource: item.removeSourceAfter, chunkSize: chunkSize).run()
            }
            try await createOrMergeDirectory(work)
        case .moveByRename:
            return try await move(work)
        case .rename:
            let (source, from) = try source(of: work)
            try await source.rename(from, to: try destination(of: work).path, overwrite: false)
            details.wasServerSide = true
        case .delete:
            // A directory goes when its children are gone.
            guard item.item.kind != .directory else { break }
            let (source, path) = try source(of: work)
            try await source.removeIfPresent(path)
        case .trash:
            let (source, path) = try source(of: work)
            guard try await source.capabilities(at: path).trash else {
                throw VFSError.unsupported(operation: "trash")
            }
            details.resultPath = try await source.trash(path)
        case .makeDirectory:
            let (destination, path) = try destination(of: work)
            _ = try await capabilities(forCreating: path, on: destination)
            try await destination.createDirectory(path)
        case .createFile:
            try await createFile(work)
        case .createSymlink:
            try await createSymlink(work)
        case .setAttributes:
            return try await setAttributes(work)
        case .removeSource:
            // Nothing makes such items. Never remove on a guess.
            throw VFSError.unsupported(operation: "removeSource")
        }
        return details
    }

    /// One rename. Only where that is not possible at all is the item copied, verified and removed.
    private func move(_ work: ItemWork) async throws -> ItemDetails {
        let item = work.item
        let copy = ItemCopy(work, removesSource: true, chunkSize: chunkSize)
        // An earlier run has started to copy.
        if item.step != .none || item.tempName != nil { return try await copy.run() }
        let (source, from) = try source(of: work)
        do {
            try await source.rename(from, to: try destination(of: work).path, overwrite: false)
        } catch VFSError.unsupported {
            if item.item.kind == .directory { throw NeedsExpansion() }
            return try await copy.run()
        }
        var details = ItemDetails(item)
        details.wasServerSide = true
        work.control.bytesDone = item.item.size
        return details
    }

    /// An existing folder is merged: each child is judged by itself (transfers.md section 9.4). Parents are not made.
    private func createOrMergeDirectory(_ work: ItemWork) async throws {
        let (destination, path) = try destination(of: work)
        // Merged into itself, a move would remove the folders that it takes for copied.
        guard work.item.item.source != work.item.item.destination else { throw VFSError.alreadyExists(path) }
        _ = try await capabilities(forCreating: path, on: destination)
        do {
            try await destination.createDirectory(path)
        } catch let error as VFSError {
            // A link to a folder is not one: the copies would go to its target.
            guard case .alreadyExists = error, try await destination.entryIfPresent(at: path)?.kind == .directory
            else { throw error }
        }
    }

    /// An empty file is complete as soon as it exists, so it gets no temporary name (transfers.md section 6.7).
    private func createFile(_ work: ItemWork) async throws {
        let (destination, path) = try destination(of: work)
        _ = try await capabilities(forCreating: path, on: destination)
        let sink = try await destination.openWrite(path, options: WriteOptions(mode: .create, expectedSize: 0))
        do {
            try await sink.finish()
        } catch {
            await sink.abort()
            throw error
        }
    }

    private func createSymlink(_ work: ItemWork) async throws {
        let (destination, path) = try destination(of: work)
        guard case .createSymlink(let links) = work.spec.operation,
            let link = links.first(where: { $0.at == work.item.item.destination })
        else { throw VFSError.itemIncomplete }
        guard try await capabilities(forCreating: path, on: destination).symlinks else {
            throw VFSError.unsupported(operation: "createSymlink")
        }
        try await destination.createSymlink(at: path, target: link.target)
    }

    private func setAttributes(_ work: ItemWork) async throws -> ItemDetails {
        let (source, path) = try source(of: work)
        guard case .setAttributes(_, let changes) = work.spec.operation else { throw VFSError.itemIncomplete }
        var details = ItemDetails(work.item)
        // The old values, to undo with. Those of an earlier attempt are from before any change.
        if work.item.item.source?.fileSystem == .local, details.previousAttributes == nil {
            // As the local file system does, which changes a link itself and not its target.
            let entry = try await source.stat(path, followSymlinks: false)
            let previous = AttributeChanges(
                modified: changes.modified == nil ? nil : entry.modified,
                created: changes.created == nil ? nil : entry.created,
                permissions: changes.permissions == nil ? nil : entry.permissions?.mode,
                owner: changes.owner == nil ? nil : entry.permissions?.owner,
                group: changes.group == nil ? nil : entry.permissions?.group)
            if previous != AttributeChanges() {
                details.previousAttributes = previous
                try await work.save(details)
            }
        }
        try await source.setAttributes(path, changes)
        return details
    }

    // MARK: Finishing

    /// The children of a directory have all ended. One that failed is still there, and keeps the folder.
    private func finish(_ work: ItemWork) async throws {
        let item = work.item
        switch item.item.action {
        case .delete:
            let (source, path) = try source(of: work)
            try await source.removeIfPresent(path)
        case .copy where item.removeSourceAfter:
            let (source, from) = try source(of: work)
            if let original = try await source.entryIfPresent(at: from) {
                // Something else has taken the folder's place, and it was not copied.
                guard original.kind == .directory else { throw VFSError.sourceChanged }
                try await source.removeIfPresent(from)
            }
            // Both sides can be one folder, through two connections or under two spellings of the name. Then an empty
            // folder was removed as the copy of itself.
            let (destination, to) = try destination(of: work)
            if try await destination.entryIfPresent(at: to) == nil { try await destination.createDirectory(to) }
        case .copy, .moveByRename, .removeSource, .trash, .rename, .makeDirectory, .createFile, .createSymlink,
            .setAttributes:
            break
        }
    }

    // MARK: Helpers

    /// The pre-flight check (transfers.md section 6.4): asked of the destination directory before anything is created.
    private func capabilities(forCreating path: VFSPath, on fileSystem: any FileSystem) async throws -> Capabilities {
        let capabilities = try await fileSystem.capabilities(at: path.parent ?? path)
        if capabilities.readOnly { throw VFSError.readOnly }
        return capabilities
    }

    private func source(of work: ItemWork) throws -> (fileSystem: any FileSystem, path: VFSPath) {
        guard let source = work.source, let location = work.item.item.source else { throw VFSError.itemIncomplete }
        return (source, location.path)
    }

    private func destination(of work: ItemWork) throws -> (fileSystem: any FileSystem, path: VFSPath) {
        guard let destination = work.destination, let location = work.item.item.destination else {
            throw VFSError.itemIncomplete
        }
        return (destination, location.path)
    }
}
