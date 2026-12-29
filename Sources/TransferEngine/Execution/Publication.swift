import VFS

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

    /// The same for an interrupted move, `item`, whose source has the part of the temporary file. True if the move is
    /// complete but for `old`.
    func settle(moveOf item: TransferItem) async throws -> Bool {
        let hasOld = try await fileSystem.entryIfPresent(at: old) != nil
        let current = try await fileSystem.entryIfPresent(at: final)
        if hasOld, current == nil {
            try await fileSystem.rename(old, to: final, overwrite: false)
            return false
        }
        if try await fileSystem.entryIfPresent(at: temporary) != nil {
            // As above: no name can be given up.
            if hasOld { throw VFSError.alreadyExists(final) }
            return false
        }
        // The source is gone. Only the file under the final name can say whether the move has taken it there.
        guard let current, let snapshot = item.sourceSnapshot, current.isFileOrLink,
            (current.kind == .symlink) == (item.item.kind == .symlink), current.size == snapshot.size,
            current.modified == snapshot.modified
        else { throw VFSError.sourceChanged }
        return true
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
            try await fileSystem.removeIfPresent(old)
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

extension TransferItem {
    /// A move by rename was interrupted while it replaced a file. Nothing was copied, so there is no temporary file.
    var isInterruptedExchange: Bool { item.action == .moveByRename && step == .replacing && tempName == nil }
}
