import VFS

/// The last step of a copy that was written under a temporary name (transfers.md section 6.3).
struct Publication: Sendable {
    let fileSystem: any FileSystem
    let directory: VFSPath
    let final: VFSPath
    let tempName: FileName
    let temporary: VFSPath
    /// The replaced file, while the new one takes its place.
    let old: VFSPath

    init(of final: VFSPath, on fileSystem: any FileSystem) throws {
        // The root is always there.
        guard let directory = final.parent, let name = final.components.last else {
            throw VFSError.alreadyExists(final)
        }
        self.fileSystem = fileSystem
        self.directory = directory
        self.final = final
        tempName = name.partName
        temporary = try directory.appending(tempName)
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
                try await fileSystem.rename(temporary, to: final, overwrite: false)
            } catch {
                do { try await fileSystem.rename(old, to: final, overwrite: false) } catch { isUndone = false }
                throw error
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
    private static func leavesStateUnknown(_ error: any Error) -> Bool {
        if case VFSError.protocolViolation = error { return true }
        return VFSError.isInterruption(error)
    }
}
