import EngineProtocol
import VFS

/// Copies one file or symbolic link, and removes the source if it is a move (transfers.md sections 6.1 to 6.5).
///
/// At every moment the final name holds the complete old file or the complete new one. Only in the middle of a
/// replacement without an atomic rename is it empty, and the step `replacing` is saved before.
package struct ItemCopy: Sendable {
    package static let chunkSize = 256 * 1024

    private let work: ItemWork
    private let removesSource: Bool
    private let chunkSize: Int

    package init(_ work: ItemWork, removesSource: Bool, chunkSize: Int = ItemCopy.chunkSize) {
        self.work = work
        self.removesSource = removesSource
        self.chunkSize = chunkSize
    }

    /// Returns the details to save with the end of the item.
    package func run() async throws -> ItemDetails {
        let (source, from) = try work.requiredSource
        let (destination, to) = try work.requiredDestination
        guard work.item.item.source != work.item.item.destination else { throw VFSError.alreadyExists(to) }
        var attempt = Attempt(
            work: work, removesSource: removesSource, chunkSize: chunkSize, source: source, from: from,
            destination: destination, publication: try Publication(of: to, on: destination),
            details: ItemDetails(work.item))
        try await attempt.run()
        return attempt.details
    }

    /// Deletes what a cancelled item has left at its destination.
    package static func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        guard let final = item.item.destination?.path else { return }
        let publication = try Publication(of: final, on: destination)
        let capabilities = try await destination.capabilities(at: publication.directory)
        if item.isDirectPartial {
            try await Resume(publication: publication, capabilities: capabilities).dropUpload()
        }
        if capabilities.sinkPublishesAtomically { return }
        if item.step == .replacing, try await publication.settle() {
            try await destination.removeIfPresent(publication.old)
        }
        if let tempName = item.tempName {
            try await destination.removeIfPresent(publication.directory.appending(tempName))
        }
    }
}

/// One run of an item.
private struct Attempt {
    /// Smaller files are not checked for free space: they fail when a write fails.
    static let sizeThatNeedsSpaceCheck: UInt64 = 64 * 1024 * 1024

    let work: ItemWork
    let removesSource: Bool
    let chunkSize: Int
    let source: any FileSystem
    let from: VFSPath
    let destination: any FileSystem
    let publication: Publication
    var details: ItemDetails

    var isLink: Bool { work.item.item.kind == .symlink }

    mutating func run() async throws {
        if try await !isPublished() { try await copy() }
        if removesSource { try await removeSource() }
    }

    /// Whether an earlier run has given the new file its final name.
    private mutating func isPublished() async throws -> Bool {
        if details.step == .copied { return true }
        guard details.step == .replacing else { return false }
        let isPublished = try await publication.settle()
        if isPublished {
            if try await !publication.removeOld() { details.warnings.append(ItemWarning.replacedFileNotRemoved) }
            details.tempName = nil
            work.control.bytesDone = details.sourceSnapshot?.size ?? work.control.bytesDone
        }
        details.step = .none
        // Before the temporary file goes: with the old step, its absence would say that the old file is the new one.
        if !isPublished { try await work.save(details) }
        return isPublished
    }

    // MARK: Copying

    private mutating func copy() async throws {
        let capabilities = try await destination.capabilities(at: publication.directory)
        if capabilities.readOnly { throw VFSError.readOnly }
        if isLink, !capabilities.symlinks { throw VFSError.unsupported(operation: "createSymlink") }
        let existing = try await existingToReplace(capabilities)
        let replaces = existing != nil

        let entry = try await source.stat(from, followSymlinks: false)
        // Opening a link would read its target.
        guard (entry.kind == .symlink) == isLink else { throw VFSError.sourceChanged }
        if removesSource, capabilities.sinkPublishesAtomically, let existing, existing.canBeSameFile(as: entry) {
            throw VFSError.alreadyExists(publication.final)
        }
        // A link appears at once and complete, so it needs a temporary name only to replace something.
        let isTemporary = isLink ? replaces : !capabilities.sinkPublishesAtomically
        let target = isTemporary ? publication.temporary : publication.final

        let snapshot = Snapshot(entry)
        var offset: UInt64?
        if !isLink, !copiesWithin(isTemporary, replaces, capabilities) {
            offset = try await Resume(publication: publication, capabilities: capabilities)
                .offset(details, snapshot, of: source, at: from)
        }
        if offset == nil { try await startOver(capabilities) }
        // Not the one from discovery: this describes the bytes that are copied now. And not before the data of an
        // earlier version is gone: the journal must never have the two together.
        details.sourceSnapshot = snapshot
        details.wasServerSide = false
        if isLink {
            // A target that is no valid text arrives with replacement characters, and would be lost by a move.
            guard let text = entry.symlinkTarget, !text.unicodeScalars.contains("\u{FFFD}") else {
                throw VFSError.linkTargetUnknown
            }
            let destination = self.destination
            try await create(isTemporary) { try await destination.createSymlink(at: target, target: text) }
            if removesSource {
                try await verify(target, isTemporary) { $0.symlinkTarget == text ? nil : .copyHasWrongTarget }
            }
        } else {
            let copied = try await copyBytes(of: entry, to: target, isTemporary, replaces, capabilities, from: offset)
            if removesSource { try await verifySize(of: target, isTemporary, copied) }
        }
        if isTemporary { try await publish(replaces, atomically: capabilities.atomicRename) }
    }

    /// What has to be replaced, if anything. Throws if it must not be.
    private func existingToReplace(_ capabilities: Capabilities) async throws -> Entry? {
        guard let existing = try await destination.entryIfPresent(at: publication.final) else { return nil }
        // Where the sink publishes, the final name itself is opened, and that would follow a link.
        let isReplaceable =
            capabilities.sinkPublishesAtomically
            ? existing.kind == .file && !isLink : existing.kind == .file || existing.kind == .symlink
        guard work.spec.conflictPolicy == .overwrite, isReplaceable else {
            throw VFSError.alreadyExists(publication.final)
        }
        return existing
    }

    /// Removes what an earlier run of this item has left, or this one so far.
    private mutating func startOver(_ capabilities: Capabilities) async throws {
        try await removeOwnTemporary()
        if details.isDirectPartial {
            try await Resume(publication: publication, capabilities: capabilities).dropUpload()
            details.isDirectPartial = false
            try await work.save(details)
        }
        work.control.bytesDone = 0
    }

    private func copiesWithin(_ isTemporary: Bool, _ replaces: Bool, _ capabilities: Capabilities) -> Bool {
        // The contract does not say what `copyWithinFileSystem` does with an existing target.
        source.id == destination.id && capabilities.copyWithinFileSystem && (isTemporary || !replaces)
    }

    /// Returns the number of bytes of the whole copy, if it is known. `offset` is where it goes on.
    private mutating func copyBytes(
        of entry: Entry, to target: VFSPath, _ isTemporary: Bool, _ replaces: Bool, _ capabilities: Capabilities,
        from offset: UInt64?
    ) async throws -> UInt64? {
        if copiesWithin(isTemporary, replaces, capabilities) {
            let (destination, from, control) = (self.destination, self.from, work.control)
            do {
                try await create(isTemporary) {
                    try await destination.copyWithinFileSystem(from, to: target) { bytes in
                        control.bytesDone = bytes
                        control.holdWhilePaused()
                    }
                }
                // Only now: a clone reports nothing, and the holes of a sparse file are not counted.
                control.bytesDone = entry.size ?? control.bytesDone
                details.wasServerSide = true
                return entry.size
            } catch VFSError.unsupported {
                control.bytesDone = 0
            }
        }
        // The run has one session for both sides, and a file cannot be read and written on it at the same time.
        if source.id == destination.id, capabilities.maxConcurrentOperations < 2 {
            throw VFSError.unsupported(operation: "copy within one connection")
        }
        if let offset {
            do {
                let count = try await stream(entry, to: target, isTemporary, replaces, capabilities, from: offset)
                // Of a move, every copy is verified.
                if isTemporary, !removesSource { try await verifySize(of: target, isTemporary, count) }
                return count
            } catch VFSError.unsupported {
                // It cannot go on from there after all. That is no failed attempt (protocols.md section 2.8).
                try await startOver(capabilities)
            } catch let error as VFSError where error == .copyHasWrongSize {
                // The next run would find the same source and the same length, and fail in the same way.
                try? await startOver(capabilities)
                throw error
            }
        }
        return try await stream(entry, to: target, isTemporary, replaces, capabilities, from: nil)
    }

    private mutating func stream(
        _ entry: Entry, to target: VFSPath, _ isTemporary: Bool, _ replaces: Bool, _ capabilities: Capabilities,
        from offset: UInt64?
    ) async throws -> UInt64 {
        let start = offset ?? 0
        // An offset is never beyond the size.
        if let size = entry.size, size - start >= Self.sizeThatNeedsSpaceCheck, capabilities.freeSpace,
            try await destination.freeSpace(at: publication.directory) < size - start
        {
            throw VFSError.insufficientSpace
        }
        let mode = offset.map { .resume(at: $0) } ?? (replaces && !isTemporary ? .truncate : WriteOptions.Mode.create)
        let options = WriteOptions(mode: mode, expectedSize: entry.size)
        let destination = self.destination
        if offset != nil {
            try await work.save(details)
            work.control.bytesDone = start
        }
        let input = try await source.openRead(from, offset: start)
        var isReading = true
        do {
            let output: any ByteSink
            if offset != nil {
                // Not with `create`: if this fails, the partial data is still there and still ours.
                output = try await destination.openWrite(target, options: options)
            } else {
                let resume = Resume(publication: publication, capabilities: capabilities)
                output = try await create(isTemporary, upload: resume) {
                    try await destination.openWrite(target, options: options)
                }
            }
            do {
                let count =
                    try await start
                    + TransferEngine.copyBytes(
                        from: input, to: output, chunkSize: chunkSize, control: work.control)
                if offset != nil {
                    // A connection that does one thing at a time cannot answer while the file is open.
                    await input.close()
                    isReading = false
                    try await checkResumed(count, mayReplace: isTemporary || replaces)
                }
                // The last chunk boundary is past, and `finish` can publish.
                try throwIfCancelled()
                try await output.finish()
                if isReading { await input.close() }
                if details.isDirectPartial {
                    details.isDirectPartial = false
                    // The check of a move can fail before the next save, and a later upload is not ours.
                    if removesSource { try? await work.save(details) }
                }
                return count
            } catch {
                await output.abort()
                throw error
            }
        } catch {
            if isReading { await input.close() }
            throw error
        }
    }

    /// Before the end of a copy that went on from partial data. Except for a wrong size, an error leaves that data to the
    /// next run, which sees what has changed.
    private func checkResumed(_ count: UInt64, mayReplace: Bool) async throws {
        let entry = try await source.stat(from, followSymlinks: false)
        guard entry.kind == .file, let snapshot = details.sourceSnapshot, snapshot.isSameVersion(as: Snapshot(entry))
        else { throw VFSError.sourceChanged }
        guard count == snapshot.size else { throw VFSError.copyHasWrongSize }
        // `.create` would refuse it, `.resume` does not.
        if !mayReplace, try await destination.entryIfPresent(at: publication.final) != nil {
            throw VFSError.alreadyExists(publication.final)
        }
    }

    /// Runs the call that creates the file. The journal has the temporary name before the file exists, and forgets it
    /// if the file was not made: then one with that name belongs to somebody else. The same for an upload whose parts
    /// are kept.
    private mutating func create<Created: Sendable>(
        _ isTemporary: Bool, upload: Resume? = nil, _ call: @Sendable () async throws -> Created
    ) async throws -> Created {
        if isTemporary {
            // The call finds it too. But if the item is cancelled meanwhile, the name cannot be forgotten any more, and
            // `discard` would delete the file.
            if try await destination.entryIfPresent(at: publication.temporary) != nil {
                throw VFSError.alreadyExists(publication.temporary)
            }
            details.tempName = publication.tempName
        } else if let upload, upload.keepsUpload {
            // Here too the look comes before the save.
            if try await upload.hasUpload() { throw VFSError.alreadyExists(publication.final) }
            details.isDirectPartial = true
        }
        try await work.save(details)
        do {
            return try await call()
        } catch {
            if isTemporary || details.isDirectPartial {
                details.tempName = nil
                details.isDirectPartial = false
                try? await work.save(details)
            }
            throw error
        }
    }

    /// Removes the temporary file that this item has made, in this run or an earlier one.
    private mutating func removeOwnTemporary() async throws {
        guard let tempName = details.tempName else { return }
        try await destination.removeIfPresent(publication.directory.appending(tempName))
        details.tempName = nil
        try await work.save(details)
    }

    private mutating func verifySize(of target: VFSPath, _ isTemporary: Bool, _ copied: UInt64?) async throws {
        try await verify(target, isTemporary) { copy in
            guard let size = copy.size, let copied else { return .copySizeUnknown }
            return size == copied ? nil : .copyHasWrongSize
        }
    }

    /// The least that a move needs to know before it removes the source. `problem` looks at the written entry.
    private mutating func verify(
        _ target: VFSPath, _ isTemporary: Bool, _ problem: @Sendable (Entry) -> VFSError?
    ) async throws {
        let entry = try await destination.stat(target, followSymlinks: false)
        guard let error = problem(entry) else { return }
        // A copy whose size is not known may be good. The others are of no use.
        if isTemporary, error != .copySizeUnknown { try? await removeOwnTemporary() }
        throw error
    }

    // MARK: Publishing

    private mutating func publish(_ replaces: Bool, atomically: Bool) async throws {
        if replaces, removesSource, let parent = from.parent,
            try await source.entryIfPresent(at: parent.appending(publication.tempName)) != nil
        {
            // Both sides are one folder, through two connections, two mount points or a link: the file would be
            // replaced by its copy, and then removed as the source.
            try? await removeOwnTemporary()
            throw VFSError.alreadyExists(publication.final)
        }
        // A pause does not stop what is left to do.
        try throwIfCancelled()
        // In a task of its own, which the cancellation of this one does not reach.
        details = try await Task { [publication, details, save = work.save] in
            try await publication.publish(replacing: replaces, atomically: atomically, details, save: save)
        }.value
    }

    private func throwIfCancelled() throws {
        if work.control.stop == .cancel { throw CancellationError() }
    }

    // MARK: Moving

    /// The copy has its final name. Removes the source if it is still what was copied.
    private mutating func removeSource() async throws {
        if details.step != .copied {
            details.step = .copied
            details.tempName = nil
            try await work.save(details)
        }
        do {
            // If it is gone, an earlier run has removed it.
            if let original = try await source.entryIfPresent(at: from) {
                try await checkCopy(of: original)
                try throwIfCancelled()
                try await source.removeIfPresent(from)
            }
        } catch {
            let isStopped = work.control.stop != nil || VFSError.isInterruption(error)
            if !isStopped, !details.warnings.contains(ItemWarning.sourceNotRemoved) {
                details.warnings.append(ItemWarning.sourceNotRemoved)
                try? await work.save(details)
            }
            throw error
        }
        details.warnings.removeAll { $0 == ItemWarning.sourceNotRemoved }
    }

    private func checkCopy(of original: Entry) async throws {
        guard let snapshot = details.sourceSnapshot, original.size == snapshot.size,
            original.modified == snapshot.modified
        else { throw VFSError.sourceChanged }
        let copy = try await destination.stat(publication.final, followSymlinks: false)
        guard copy.kind == original.kind, copy.symlinkTarget == original.symlinkTarget else {
            throw VFSError.sourceChanged
        }
        // The sizes of links differ between servers. Without a size at the source, the copy was checked against the
        // number of bytes when it was made.
        guard isLink || snapshot.size == nil || copy.size == snapshot.size else { throw VFSError.copyHasWrongSize }
    }
}

extension Snapshot {
    fileprivate init(_ entry: Entry) {
        self.init(size: entry.size, modified: entry.modified, etag: nil)
    }
}

extension Entry {
    /// Whether this can be `source` seen through another connection. For where no temporary file tells: a move that
    /// replaced a file by itself would then remove it. What is not known counts as the same, except a size that only
    /// this side lacks: then the copy cannot be verified, and the source stays.
    fileprivate func canBeSameFile(as source: Entry) -> Bool {
        guard let sourceSize = source.size else { return true }
        guard size == sourceSize else { return false }
        guard let modified, let other = source.modified, modified.zoneKnown, other.zoneKnown else { return true }
        // One side may round where the other cuts off.
        return abs(modified.seconds - other.seconds) <= max(modified.precision.seconds, other.precision.seconds)
    }
}
