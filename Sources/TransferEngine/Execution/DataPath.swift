import EngineProtocol
import VFS

/// What the queue performs its items with (transfers.md section 6).
///
/// It creates nothing where nothing can be created, and merges, replaces or removes only what it is asked to. What has
/// the name of a copied or moved item already is judged by `ConflictCheck`. Errors of the backend go through unchanged.
package struct DataPath: ItemPerformer {
    private let chunkSize: Int

    package init(chunkSize: Int = ItemCopy.chunkSize) {
        self.chunkSize = chunkSize
    }

    package func perform(_ work: ItemWork) async throws -> ItemDetails {
        if work.phase == .start, work.item.wasInterrupted, let destination = work.destination {
            await FolderMarker.removeLeftBehind(by: work.item, on: destination)
        }
        var details = try await work.phase == .start ? start(work) : finish(work)
        // What is done has replaced or proved everything that was in doubt.
        details.distrustsPartialData = false
        return details
    }

    package func removeMany(
        _ items: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> [JobItemID: VFSError] {
        // Not there is what was wanted, also after an interrupted call that had removed it.
        let failures = try await fileSystem.removeManyIfPresent(items.compactMap { $0.item.source?.path })
        var failed: [JobItemID: VFSError] = [:]
        for item in items { failed[item.item.id] = item.item.source.flatMap { failures[$0.path] } }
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
            return try await createOrMergeDirectory(work)
        case .moveByRename:
            return try await move(work)
        case .rename:
            if item.step == .renamedToTemp, let tempName = item.tempName {
                try await finishParked(tempName, work, &details)
            } else if try await !work.hasRenamed(&details) {
                let (source, from) = try work.requiredSource
                try await source.rename(from, to: try work.requiredDestination.path, overwrite: false)
            }
            details.wasServerSide = true
        case .delete:
            // A directory goes when its children are gone.
            guard item.item.kind != .directory else { break }
            let (source, path) = try work.requiredSource
            try await source.removeIfPresent(path, isDirectory: false)
        case .trash:
            let (source, path) = try work.requiredSource
            // Of the folder: the answer for a link is that of its target, which can be missing or on another volume.
            guard try await source.capabilities(at: path.parent ?? path).trash else {
                throw VFSError.unsupported(operation: "trash")
            }
            do { details.resultPath = try await source.trash(path) } catch VFSError.notFound(let missing)
                where work.isRepeat
            {
                // The earlier run has done it. Where the item is now is not known.
                if try await source.entryIfPresent(at: path) != nil { throw VFSError.notFound(missing) }
            }
        case .makeDirectory:
            let (destination, path) = try work.requiredDestination
            _ = try await capabilities(forCreating: path, on: destination)
            try await unlessMade(work, { $0.kind == .directory }, { try await destination.createDirectory(path) })
        case .createFile:
            try await unlessMade(work, { $0.kind == .file && $0.size == 0 }, { try await createFile(work) })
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

    /// The earlier run has renamed the file to `tempName` (transfers.md section 20.3).
    private func finishParked(_ tempName: FileName, _ work: ItemWork, _ details: inout ItemDetails) async throws {
        let (source, from) = try work.requiredSource
        let parked = try (from.parent ?? from).appending(tempName)
        if try await source.entryIfPresent(at: parked) != nil {
            try await source.rename(parked, to: try work.requiredDestination.path, overwrite: false)
        } else if try await !work.isRenamed(details) {
            throw VFSError.notFound(parked)
        }
        details.step = .none
        details.tempName = nil
    }

    /// One rename if the name is free. Only where that is not possible at all is the item copied, verified and removed.
    private func move(_ work: ItemWork) async throws -> ItemDetails {
        let item = work.item
        // An earlier run has started to copy. An interrupted exchange is none of that: `ItemCopy` would take the missing
        // temporary file for a published one, and remove the source.
        if !item.isInterruptedExchange, item.step != .none || item.hasPartialData {
            return try await ItemCopy(work, removesSource: true, chunkSize: chunkSize).run()
        }
        try await ConflictCheck.checkLocations(of: work)
        let (source, from) = try work.requiredSource
        var move = MoveByRename(
            work: work, fileSystem: source, from: from, to: try work.requiredDestination.path,
            details: ItemDetails(item))
        if try await move.run() { return move.details }
        if item.item.kind == .directory { throw NeedsExpansion() }
        return try await ItemCopy(work, removesSource: true, chunkSize: chunkSize).run(from: move.details)
    }

    /// An existing folder is merged only if that was decided: then each child is judged by itself (transfers.md section
    /// 9.4). Parents are not made.
    ///
    /// The parent can be read-only while a folder in it is not, as a bucket in the root of S3. A merge into such a folder
    /// goes on, and nothing is made or removed in the parent.
    private func createOrMergeDirectory(_ work: ItemWork) async throws -> ItemDetails {
        let (destination, path) = try work.requiredDestination
        // Merged into itself, a move would remove the folders that it takes for copied.
        try await ConflictCheck.checkLocations(of: work)
        let capabilities = try await destination.capabilities(at: path.parent ?? path)
        if capabilities.readOnly {
            guard try await destination.entryIfPresent(at: path)?.kind == .directory,
                try await !destination.capabilities(at: path).readOnly
            else { throw VFSError.readOnly }
        }
        var details = ItemDetails(work.item)
        let (source, from) = try work.requiredSource
        // From before the children of a moved folder are removed, which changes its date.
        if details.sourceSnapshot == nil {
            details.sourceSnapshot = Snapshot(try await source.stat(from, followSymlinks: false))
        }
        // What takes the name after a look at it, or after a removal, is judged once more.
        var attemptsLeft = 4
        var mayRemove = true
        while true {
            attemptsLeft -= 1
            guard let existing = try await destination.entryIfPresent(at: path) else {
                if capabilities.readOnly { throw VFSError.readOnly }
                if try await makeDirectory(path, on: destination, work, &details) { return details }
                guard attemptsLeft > 0 else { throw VFSError.alreadyExists(path) }
                continue
            }
            // An earlier run has made it. Each child is judged by itself.
            if existing.kind == .directory, details.step == .madeFolder { return details }
            details.step = .none
            let check = ConflictCheck(
                work: work, destination: destination, capabilities: capabilities,
                source: try await source.stat(from, followSymlinks: false))
            if try await check.resolution(onto: existing, details.conflict) == .merge {
                // Before the first child moves. Below a folder that is not the same, nothing is.
                if work.item.parentItemID == nil, try await check.isMovedOntoItself(existing) {
                    throw ConflictOutcome.skip(warning: ItemWarning.sameFile)
                }
                // A folder that was there before keeps its own date and permissions.
                let location = Location(fileSystem: destination.id, path: path)
                if try await work.isMadeByOther(location) { details.step = .madeFolder }
                return details
            }
            if capabilities.readOnly { throw VFSError.readOnly }
            guard mayRemove else { throw VFSError.alreadyExists(path) }
            mayRemove = false
            try await check.remove(existing, at: path, &details)
        }
    }

    /// Makes the folder that the item looked for in vain. The journal has the step before: if the engine ends before it
    /// hears the answer, the next run knows whose folder it is. False if somebody else has taken the name since.
    private func makeDirectory(
        _ path: VFSPath, on destination: any FileSystem, _ work: ItemWork, _ details: inout ItemDetails
    ) async throws -> Bool {
        do {
            try await work.journalled(.madeFolder, &details) { _ in try await destination.createDirectory(path) }
            return true
        } catch VFSError.alreadyExists {
            details.dropDecision()
            try await work.save(details)
            return false
        }
    }

    /// Runs `create`. In a repeat it is no error that the name is taken if what has it `isSame` as what was to be made
    /// (transfers.md section 14.3).
    private func unlessMade(
        _ work: ItemWork, _ isSame: (Entry) -> Bool, _ create: () async throws -> Void
    ) async throws {
        do { try await create() } catch VFSError.alreadyExists(let taken) where work.isRepeat {
            let (destination, path) = try work.requiredDestination
            guard let existing = try await destination.entryIfPresent(at: path), isSame(existing) else {
                throw VFSError.alreadyExists(taken)
            }
        }
    }

    /// An empty file is complete as soon as it exists, so it gets no temporary name (transfers.md section 6.7).
    private func createFile(_ work: ItemWork) async throws {
        let (destination, path) = try work.requiredDestination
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
        let (destination, path) = try work.requiredDestination
        guard case .createSymlink(let links) = work.spec.operation,
            let link = links.first(where: { $0.at == work.item.item.destination })
        else { throw VFSError.itemIncomplete }
        guard try await capabilities(forCreating: path, on: destination).symlinks else {
            throw VFSError.unsupported(operation: "createSymlink")
        }
        try await unlessMade(
            work, { $0.kind == .symlink && $0.symlinkTarget == link.target },
            { try await destination.createSymlink(at: path, target: link.target) })
    }

    private func setAttributes(_ work: ItemWork) async throws -> ItemDetails {
        let (source, path) = try work.requiredSource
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
    private func finish(_ work: ItemWork) async throws -> ItemDetails {
        let item = work.item
        var details = ItemDetails(item)
        switch item.item.action {
        case .delete:
            let (source, path) = try work.requiredSource
            try await source.removeIfPresent(path, isDirectory: true)
        case .copy:
            try await applyAttributes(work, &details)
            details.step = .none
            guard item.removeSourceAfter else { break }
            if work.hasSkippedChildren {
                // What was skipped is still in it.
                details.warn(ItemWarning.sourceNotRemoved)
                break
            }
            let (source, from) = try work.requiredSource
            if let original = try await source.entryIfPresent(at: from) {
                // Something else has taken the folder's place, and it was not copied.
                guard original.kind == .directory else { throw VFSError.sourceChanged }
                try await source.removeIfPresent(from, isDirectory: true)
            }
            // Both sides can be one folder, through two connections or under two spellings of the name. Then an empty
            // folder was removed as the copy of itself.
            let (destination, to) = try work.requiredDestination
            if try await destination.entryIfPresent(at: to) == nil { try await destination.createDirectory(to) }
        case .moveByRename, .removeSource, .trash, .rename, .makeDirectory, .createFile, .createSymlink,
            .setAttributes:
            break
        }
        return details
    }

    /// The date, the permissions and the lock of a folder that this item is to give them to (transfers.md section 2.5).
    /// What cannot be kept is a warning.
    private func applyAttributes(_ work: ItemWork, _ details: inout ItemDetails) async throws {
        guard details.step == .madeFolder else { return }
        let (source, from) = try work.requiredSource
        let (destination, to) = try work.requiredDestination
        do {
            let attributes = try await PreservedAttributes(
                modified: details.sourceSnapshot?.modified, isDirectory: true, work,
                for: try await destination.capabilities(at: to),
                entry: {
                    let entry = try await source.entryIfPresent(at: from)
                    return entry?.kind == .directory ? entry : nil
                })
            guard var attributes else {
                // An earlier run of a move has removed it, and had done this before.
                if !work.item.removeSourceAfter { details.warn(ItemWarning.attributesDropped) }
                return
            }
            // What failed can still be copied into the folder. And if another item fills it that gets its attributes
            // too, they come with the last one.
            if attributes.stopsWriting {
                let isBeingFilled = try await work.isBeingFilled(Location(fileSystem: destination.id, path: to))
                if work.hasFailedChildren || isBeingFilled { attributes.stayWritable() }
            }
            try await attributes.apply(to: to, on: destination, work, &details)
        } catch {
            if work.isEnded(by: error) || !(error is VFSError) { throw error }
            details.warn(ItemWarning.attributesDropped)
        }
    }

    // MARK: Helpers

    /// The pre-flight check (transfers.md section 6.4): asked of the destination directory before anything is created.
    private func capabilities(forCreating path: VFSPath, on fileSystem: any FileSystem) async throws -> Capabilities {
        let capabilities = try await fileSystem.capabilities(at: path.parent ?? path)
        if capabilities.readOnly { throw VFSError.readOnly }
        return capabilities
    }
}

extension ItemWork {
    /// An earlier run ended with an interruption, or with the engine. What it asked for last may have been done all the
    /// same.
    var isRepeat: Bool { item.wasInterrupted || item.item.lastError?.isInterruption == true }

    /// Call before the first rename of the source. True if an earlier run has done it and only the answer was lost: the
    /// source is gone, and what has the new name is what the source was. Otherwise the journal has what the source was
    /// when this returns, so that a repeat can tell.
    fileprivate func hasRenamed(_ details: inout ItemDetails) async throws -> Bool {
        // The expansion has saved it. Only a repeat has to look, which costs a round trip.
        if !isRepeat, details.sourceSnapshot?.modified != nil { return false }
        let (fileSystem, from) = try requiredSource
        let source: Entry?
        do { source = try await fileSystem.entryIfPresent(at: from) } catch {
            if control.stop != nil || VFSError.isInterruption(error) { throw error }
            // The rename may be possible all the same.
            return false
        }
        if let source {
            let snapshot = Snapshot(source)
            if details.sourceSnapshot != snapshot {
                details.sourceSnapshot = snapshot
                try await save(details)
            }
            return false
        }
        return try await isRepeat ? isRenamed(details) : false
    }

    /// Whether what has the new name is what the source was: the same size and date, or by the weak proof. Nothing may be
    /// removed because of it.
    fileprivate func isRenamed(_ details: ItemDetails) async throws -> Bool {
        guard let snapshot = details.sourceSnapshot, snapshot.modified != nil,
            let renamed = try await requiredSource.fileSystem.entryIfPresent(at: try requiredDestination.path)
        else { return false }
        let target = try requiredDestination.path
        // The items of a batch rename do not know what they rename. A folder has no size, and so differs from a file.
        guard item.item.action == .rename || renamed.kind.rawValue == item.item.kind.rawValue,
            renamed.size != nil || renamed.kind == .directory
        else { return false }
        if Snapshot(renamed) == Snapshot(size: snapshot.size, modified: snapshot.modified, etag: nil) { return true }
        guard renamed.kind.rawValue == item.item.kind.rawValue else { return false }
        let capabilities = try await requiredSource.fileSystem.capabilities(at: target.parent ?? target)
        return renamed.canBeRenamedCopy(of: snapshot, capabilities)
    }
}

/// A move within one file system, without a copy (transfers.md section 6.5).
private struct MoveByRename {
    private enum Answer {
        case moved, taken, impossible
    }

    let work: ItemWork
    let fileSystem: any FileSystem
    let from: VFSPath
    let to: VFSPath
    var details: ItemDetails

    /// False if the file system cannot rename between the two paths. The item is then as it was.
    mutating func run() async throws -> Bool {
        if details.step == .replacing {
            let exchange = try exchange
            let outcome = try await exchange.settle(moveOf: work.item)
            if outcome != .notMoved {
                // By the weak proof only, the old file stays.
                var isOldRemoved = false
                if outcome == .moved { isOldRemoved = try await exchange.removeOld() }
                if !isOldRemoved { details.warn(ItemWarning.replacedFileNotRemoved) }
                end()
                return true
            }
            try await forgetStep()
        }
        if try await work.hasRenamed(&details) {
            end()
            return true
        }
        // What takes the name after a look at it, or after a removal, is judged once more.
        var attemptsLeft = 2
        while true {
            attemptsLeft -= 1
            var answer = try await rename(overwrite: false)
            if answer == .taken {
                if let existing = try await fileSystem.entryIfPresent(at: to) {
                    answer = try await take(the: existing, mayRemove: attemptsLeft > 0)
                } else {
                    details.dropDecision()
                    try await work.save(details)
                }
            }
            switch answer {
            case .moved:
                end()
                return true
            case .impossible: return false
            case .taken: break
            }
            guard attemptsLeft > 0 else { throw VFSError.alreadyExists(to) }
        }
    }

    /// `taken` if the name is to be tried again.
    private mutating func take(the existing: Entry, mayRemove: Bool) async throws -> Answer {
        let capabilities = try await fileSystem.capabilities(at: to.parent ?? to)
        let source = try await fileSystem.stat(from, followSymlinks: false)
        guard (source.kind == .directory) == (work.item.item.kind == .directory) else { throw VFSError.sourceChanged }
        let check = ConflictCheck(work: work, destination: fileSystem, capabilities: capabilities, source: source)
        let isExchange = !capabilities.atomicRename && source.kind != .directory && existing.isFileOrLink
        let old = isExchange ? try exchange.old : nil

        switch try await check.resolution(onto: existing, needing: old, &details) {
        case .merge:
            details.conflict = JobItem.ItemConflict(kind: .directoryExists, decision: .merge)
            try await work.save(details)
            throw NeedsExpansion()
        case .remove:
            // Before anything is made or removed there (see `createOrMergeDirectory`).
            if capabilities.readOnly { throw VFSError.readOnly }
            guard mayRemove else { return .taken }
            // A folder is copied after the removal in any case (transfers.md section 9.4).
            if source.kind != .directory, try await !canRenameBetweenFolders() { return .impossible }
            try await check.remove(existing, at: to, &details)
            return .taken
        case .replace:
            let answer = capabilities.atomicRename ? try await replaceAtOnce() : try await exchangeFiles(source)
            if answer == .moved { await check.correctSpelling(at: to, after: existing) }
            return answer
        }
    }

    /// Some file systems say that a name is taken before they say that they cannot rename to it, as macOS does between
    /// two volumes. What has the name must not go before that is known, because the copy that follows then can fail.
    /// So an empty folder goes first.
    private func canRenameBetweenFolders() async throws -> Bool {
        guard let start = from.parent, let end = to.parent, start != end else { return true }
        let name = work.markerName
        let (origin, target) = (try start.appending(name), try end.appending(name))
        do {
            // The outer one removes what the rename has made, on every way out.
            return try await FolderMarker.within(end, on: fileSystem, named: name) { [fileSystem] in
                try await FolderMarker.within(start, on: fileSystem, named: name) {
                    try await fileSystem.removeIfPresent(target, isDirectory: true)
                    try await fileSystem.rename(origin, to: target, overwrite: false)
                    return true
                }
            }
        } catch VFSError.unsupported {
            return false
        } catch VFSError.notFound {
            // Both are one folder through two mount points. A copy finds that out.
            return false
        }
    }

    private func replaceAtOnce() async throws -> Answer {
        let answer = try await rename(overwrite: true)
        // Two hard links of one file are refused. For one file under two paths the call reports success and does
        // nothing. If this look fails, the move has succeeded as far as anybody can tell.
        let isUnchanged = answer == .moved ? (try? await fileSystem.entryIfPresent(at: from)) != nil : answer == .taken
        if isUnchanged { throw ConflictOutcome.skip(warning: ItemWarning.sameFile) }
        return answer
    }

    /// Never a rename that overwrites: some servers remove the target first, and that can be the source itself.
    private mutating func exchangeFiles(_ source: Entry) async throws -> Answer {
        let exchange = try exchange
        // It tells an interrupted exchange that has happened from one that has not.
        details.sourceSnapshot = Snapshot(size: source.size, modified: source.modified, etag: nil)
        do {
            // In a task of its own, which the cancellation of this one does not reach.
            details = try await Task { [details, save = work.save] in
                try await exchange.publish(replacing: true, atomically: false, details, save: save)
            }.value
            return .moved
        } catch VFSError.alreadyExists(exchange.old) {
            // Somebody has made a file with that name since the look.
            return .taken
        } catch VFSError.alreadyExists {
            try await undo(exchange)
            // The name was free, and still it was refused: these are two names of one file.
            throw ConflictOutcome.skip(warning: ItemWarning.sameFile)
        } catch VFSError.unsupported {
            try await undo(exchange)
            return .impossible
        }
    }

    /// Makes sure that the old file is back.
    private mutating func undo(_ exchange: Publication) async throws {
        var item = work.item
        item.apply(details)
        if try await exchange.settle(moveOf: item) != .notMoved { throw VFSError.sourceChanged }
        try await forgetStep()
    }

    private mutating func forgetStep() async throws {
        details.step = .none
        try await work.save(details)
    }

    private var exchange: Publication {
        get throws { try Publication(of: to, on: fileSystem, incoming: from) }
    }

    private func rename(overwrite: Bool) async throws -> Answer {
        do {
            try await fileSystem.rename(from, to: to, overwrite: overwrite)
            return .moved
        } catch VFSError.alreadyExists {
            return .taken
        } catch VFSError.unsupported {
            return .impossible
        }
    }

    private mutating func end() {
        details.step = .none
        details.wasServerSide = true
        work.control.bytesDone = work.item.item.size
    }
}
