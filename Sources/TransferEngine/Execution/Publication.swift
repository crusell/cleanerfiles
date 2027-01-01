import EngineProtocol
import VFS

/// What `Publication.settle(moveOf:)` has found.
enum MoveOutcome {
    /// The final name is as it was before the replacement.
    case notMoved
    /// The move is complete but for `old`.
    case moved
    /// The move counts as done, but by the weak proof only (`Entry.canBeRenamedCopy`), so `old` stays.
    case movedUnproven
}

/// The last step of a copy that was written under a temporary name (transfers.md section 6.3), or a move that replaces
/// a file where no rename does (section 6.5).
struct Publication: Sendable {
    let fileSystem: any FileSystem
    let directory: VFSPath
    let final: VFSPath
    let tempName: FileName
    /// What gets the final name.
    let temporary: VFSPath
    /// `temporary` is the source of a move.
    private let isMove: Bool
    /// The replaced file, while the new one takes its place.
    let old: VFSPath

    /// `incoming` is the source of a move that is not copied.
    init(of final: VFSPath, on fileSystem: any FileSystem, incoming: VFSPath? = nil) throws {
        // The root is always there.
        guard let directory = final.parent, let name = final.components.last else {
            throw VFSError.alreadyExists(final)
        }
        self.fileSystem = fileSystem
        self.directory = directory
        self.final = final
        tempName = name.partName
        temporary = try incoming ?? directory.appending(tempName)
        isMove = incoming != nil
        old = try directory.appending(name.oldName)
    }

    /// The item has written nothing under its temporary name (`Snapshot.unwritten`), so what has content there is not its
    /// own: another Mac uses the same name for the same file. Nor is what comes there later, if there is nothing.
    func ownsTemporary(_ details: ItemDetails) async throws -> Bool {
        guard let tempName = details.tempName else { return false }
        guard details.sourceSnapshot == .unwritten else { return true }
        let partial = try await fileSystem.entryIfPresent(at: directory.appending(tempName))
        return partial?.kind == .file && partial?.size == 0
    }

    /// Gives the complete temporary file its final name. Returns the details that are then true.
    ///
    /// Not to be cancelled: without an atomic rename the final name is empty for a moment.
    func publish(
        replacing: Bool, atomically: Bool, _ details: ItemDetails,
        save: @Sendable (ItemDetails) async throws -> Void
    ) async throws -> ItemDetails {
        var details = details
        if replacing, !atomically {
            // Before the step is saved, after which a file with this name counts as our own.
            if try await fileSystem.entryIfPresent(at: old) != nil { throw VFSError.alreadyExists(old) }
            details.step = .replacing
            try await save(details)
            try await exchange(&details, save: save)
            if try await !removeOld() { details.warnings.append(ItemWarning.replacedFileNotRemoved) }
            details.step = .none
        } else {
            try await fileSystem.rename(temporary, to: final, overwrite: replacing)
        }
        details.tempName = nil
        return details
    }

    /// If it fails, the old file is back, or the step stays `replacing` so that `settle` can bring it back.
    private func exchange(
        _ details: inout ItemDetails, save: @Sendable (ItemDetails) async throws -> Void
    ) async throws {
        var isUndone = true
        do {
            try await fileSystem.rename(final, to: old, overwrite: false)
            do {
                if isMove, try await fileSystem.entryIfPresent(at: temporary) == nil {
                    // It went with the old file, so both are one.
                    throw ConflictOutcome.skip(warning: ItemWarning.sameFile)
                }
                try await fileSystem.rename(temporary, to: final, overwrite: false)
            } catch {
                let cause = error
                do {
                    try await fileSystem.rename(old, to: final, overwrite: false)
                } catch {
                    isUndone = false
                    // An outcome would end the item, and the file would keep the name of the old one.
                    if cause is ConflictOutcome { throw error }
                }
                throw cause
            }
        } catch {
            if isUndone, !Self.leavesStateUnknown(error) {
                details.step = .none
                // The error of the rename says more than that of a journal that cannot be written.
                try? await save(details)
            }
            throw error
        }
    }

    /// Puts right what an interrupted replacement has left, from the names that exist. True if the new file has its
    /// final name; then only `old` is left to remove. If false, the final name is as it was before the replacement.
    func settle() async throws -> Bool {
        let hasOld = try await fileSystem.entryIfPresent(at: old) != nil
        let hasFinal = try await fileSystem.entryIfPresent(at: final) != nil
        let hasTemporary = try await fileSystem.entryIfPresent(at: temporary) != nil
        if hasOld, !hasFinal {
            try await fileSystem.rename(old, to: final, overwrite: false)
            return false
        }
        // Somebody else has made a file under the final name meanwhile. No name can be given up.
        if hasOld, hasTemporary { throw VFSError.alreadyExists(final) }
        return hasFinal && !hasTemporary
    }

    /// The same for an interrupted move, `item`, whose source has the part of the temporary file.
    func settle(moveOf item: TransferItem) async throws -> MoveOutcome {
        let hasOld = try await fileSystem.entryIfPresent(at: old) != nil
        let current = try await fileSystem.entryIfPresent(at: final)
        if hasOld, current == nil {
            try await fileSystem.rename(old, to: final, overwrite: false)
            return .notMoved
        }
        if try await fileSystem.entryIfPresent(at: temporary) != nil {
            // As above: no name can be given up.
            if hasOld { throw VFSError.alreadyExists(final) }
            return .notMoved
        }
        // The source is gone. Only the file under the final name can say whether the move has taken it there.
        guard let current, let snapshot = item.sourceSnapshot, current.isFileOrLink,
            (current.kind == .symlink) == (item.item.kind == .symlink)
        else { throw VFSError.sourceChanged }
        if current.size == snapshot.size, current.modified == snapshot.modified { return .moved }
        // Without the old file beside it, what has the final name can be the old file.
        guard hasOld else { throw VFSError.sourceChanged }
        let capabilities = try await fileSystem.capabilities(at: directory)
        guard current.canBeRenamedCopy(of: snapshot, capabilities) else { throw VFSError.sourceChanged }
        return .movedUnproven
    }

    /// After `settle` has returned true, for a new file that is not what it should be. The old one gets its name back,
    /// and the new one its temporary name. False if the old one is gone; then nothing has changed.
    func takeBack() async throws -> Bool {
        guard try await fileSystem.entryIfPresent(at: old) != nil else { return false }
        // `settle` goes on from here if the second rename does not happen.
        try await fileSystem.rename(final, to: temporary, overwrite: false)
        try await fileSystem.rename(old, to: final, overwrite: false)
        return true
    }

    /// False if it cannot be removed. Throws if that is not known.
    func removeOld() async throws -> Bool {
        do {
            try await fileSystem.removeIfPresent(old, isDirectory: false)
            return true
        } catch {
            if Self.leavesStateUnknown(error) { throw error }
            return false
        }
    }

    /// The server may have done what it was asked for.
    static func leavesStateUnknown(_ error: any Error) -> Bool {
        if case VFSError.protocolViolation = error { return true }
        if error is ConflictOutcome { return false }
        return VFSError.isInterruption(error)
    }
}

extension Entry {
    /// The weak proof of a finished rename (transfers.md section 14.3), for where the size and the date are not those of
    /// `snapshot`, the source: a destination that can set no date can rename by copying, and the copy has a date of its
    /// own. Never for a folder. Nothing may be removed because of it. `capabilities` are those of the destination
    /// directory. The dates are compared to the second, which is all that some answers of a server have.
    func canBeRenamedCopy(of snapshot: Snapshot, _ capabilities: Capabilities) -> Bool {
        guard !capabilities.setModified, !capabilities.setModifiedOnWrite, isFileOrLink, let size,
            size == snapshot.size,
            let modified, modified.zoneKnown, let earlier = snapshot.modified, earlier.zoneKnown
        else { return false }
        return modified.seconds >= earlier.seconds
    }
}

extension TransferItem {
    /// A move by rename was interrupted while it replaced a file. Nothing was copied, so there is no temporary file.
    var isInterruptedExchange: Bool { item.action == .moveByRename && step == .replacing && tempName == nil }
}
