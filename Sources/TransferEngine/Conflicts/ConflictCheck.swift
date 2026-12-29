import EngineProtocol
import VFS

/// Judges what already has a name that a copied or moved item needs (transfers.md sections 9.1 to 9.7).
struct ConflictCheck: Sendable {
    /// What the item does with what is there. Every other answer is thrown as a `ConflictOutcome`.
    enum Resolution: Sendable, Equatable {
        /// A file or link takes the place of a file or link. `ifNewer`: only while the source is the newer one.
        case replace(ifNewer: Bool)
        /// It is removed as a whole before the item takes its place (`ReplacedEntry`).
        case remove
        case merge
    }

    let work: ItemWork
    let destination: any FileSystem
    /// Of the folder that the item writes into.
    let capabilities: Capabilities
    let source: Entry
    /// The temporary name, if the item could go on from a file that somebody else has left there.
    var resumable: VFSPath? = nil

    /// What to do with `existing`, which has the name that the item is to get. `conflict` is the item's, as it is now:
    /// a decision counts only for the kind that it was made for.
    func resolution(onto existing: Entry, _ conflict: JobItem.ItemConflict?) async throws -> Resolution {
        // Keep both was decided before, and somebody else has taken the name since.
        if work.item.item.resultPath != nil { throw try await Self.keepBoth(work, on: destination) }

        let collides = try await work.collidesWithSibling(!capabilities.caseSensitive)
        let kind = ConflictRules.kind(of: work.item.item.kind, onto: existing.kind, collides: collides)
        let action = { action(for: kind, conflict?.decision(for: kind), $0) }
        switch action(TimeOrder(of: source.modified, comparedTo: existing.modified)) {
        // Nothing starts over or goes on here: that is for partial files, and `canContinue`.
        case .ask, .startOver, .resume: throw ConflictOutcome.ask(kind, source: source, destination: existing)
        case .skip: throw ConflictOutcome.skip(warning: nil)
        case .skipUnclearDate: throw ConflictOutcome.skip(warning: ItemWarning.dateUnclear)
        case .keepBoth:
            if try await isMovedOntoItself(existing) { throw ConflictOutcome.skip(warning: ItemWarning.sameFile) }
            throw try await Self.keepBoth(work, on: destination)
        case .replace: return kind == .fileExists ? .replace(ifNewer: action(.older) != .replace) : .remove
        case .replaceFolder: return .remove
        case .merge: return .merge
        }
    }

    /// Whether the policy `resume` goes on at the end of `existing`, which nobody says is a part of the source. If not, it
    /// is judged like any other. A move is, because it would remove the only file that is known to be whole.
    func canContinue(_ existing: Entry, _ details: ItemDetails) async throws -> Bool {
        let item = work.item
        // After a crash its end can be missing or wrong.
        guard !details.distrustsPartialData,
            action(for: .fileExists, details.conflict?.decision(for: .fileExists), .undetermined) == .resume,
            item.item.action == .copy,
            !item.removeSourceAfter, item.item.resultPath == nil, source.kind == .file, existing.kind == .file,
            capabilities.resumeWrite, !capabilities.sinkPublishesAtomically, let size = source.size,
            // The item itself can have ended after the last byte. What is left then is to finish the file.
            let length = existing.size, length < size || length == size && details.step == .continuing,
            // Otherwise an earlier run can have written the first part of another version.
            isSourceUnchanged(details), try await !work.isWrittenByOther(),
            try await !work.collidesWithSibling(!capabilities.caseSensitive), try await canReadOn()
        else { return false }
        return true
    }

    /// Before the item has written to the file, the snapshot is that of the lister, which can know the date less exactly than `stat`, or not.
    private func isSourceUnchanged(_ details: ItemDetails) -> Bool {
        guard let earlier = details.sourceSnapshot else { return true }
        let current = Snapshot(source)
        if details.step == .continuing { return earlier.isSameVersion(as: current) }
        guard earlier.size == current.size else { return false }
        return [.equal, .undetermined].contains(TimeOrder(of: current.modified, comparedTo: earlier.modified))
    }

    /// Whether the item can go on from a partial file that it has not written (transfers.md section 7.2).
    private func canResume(_ partial: Entry, _ details: ItemDetails) async throws -> Bool {
        let current = Snapshot(source)
        guard !details.distrustsPartialData, capabilities.resumeWrite, partial.kind == .file, isPrivateEnough(partial),
            let length = partial.size,
            Resume.offset(length: length, earlier: current, current: current) != nil,
            TimeOrder(of: partial.modified, comparedTo: source.modified) == .newer
        else { return false }
        return try await canReadOn()
    }

    /// Whether nobody else can write to it, or read it who could not read a new file. The mode of a new file is that of the
    /// source, or the usual one if permissions are not kept (security.md section 4.3).
    private func isPrivateEnough(_ partial: Entry) -> Bool {
        guard let mode = partial.permissions?.mode else { return true }
        let isLocal = destination.id == .local && work.source?.id == .local
        let kept = isLocal || work.spec.preservePermissions ? source.permissions?.mode : nil
        return mode & 0o077 & ~((kept ?? 0o644) & 0o055) == 0
    }

    private func canReadOn() async throws -> Bool {
        let (origin, from) = try work.requiredSource
        return try await origin.capabilities(at: from.parent ?? from).resumeRead
    }

    /// The partial file of somebody else, if the user has chosen to go on from it and that is possible.
    func partialToTakeOver(_ details: ItemDetails) async throws -> Entry? {
        guard let resumable, partialAction(details, isOldFile: false) == .resume,
            let partial = try await destination.entryIfPresent(at: resumable),
            try await canResume(partial, details)
        else { return nil }
        return partial
    }

    /// The same as `resolution(onto:_:)` for a file or link that needs `old`, or `temporary`, or both to take the
    /// place of `existing`. What has one of them is asked about before `existing` is. An item that is skipped or gets
    /// another name does not need them.
    func resolution(
        onto existing: Entry, needing old: VFSPath?, temporary: VFSPath? = nil, upload: Resume? = nil,
        _ details: inout ItemDetails
    ) async throws -> Resolution {
        let answer: Result<Resolution, any Error>
        do {
            answer = .success(try await resolution(onto: existing, details.conflict))
        } catch let outcome as ConflictOutcome {
            guard case .ask = outcome else { throw outcome }
            answer = .failure(outcome)
        }
        if let old { try await clear(old, isOldFile: true, &details) }
        // The last one: the answer to go on from it stays with the item, and an item has only one about such a file.
        if let temporary { try await clear(temporary, &details) }
        if let upload { try await clear(upload, &details) }
        return try answer.get()
    }

    /// The same as for a partial file, for an unfinished upload of somebody else to the final name.
    func clear(_ upload: Resume, _ details: inout ItemDetails) async throws {
        guard !details.isDirectPartial, let size = try await upload.uploadLength(),
            let name = upload.publication.final.components.last
        else { return }
        // It has no date, so nothing shows that it is a part of the source as it is now.
        _ = try startsOver(from: .unfinishedUpload(name, size), canResume: false, details)
        try await upload.dropUpload()
        details.dropDecision(about: .partialExists)
        try await work.save(details)
    }

    /// Looks for a partial file of somebody else at `path`, which is a temporary name. Returns when the name is free:
    /// only the user can decide to remove such a file. It also returns if the user wants to go on from it, and then the
    /// file stays for `partialToTakeOver`.
    func clear(_ path: VFSPath, isOldFile: Bool = false, _ details: inout ItemDetails) async throws {
        guard let partial = try await destination.entryIfPresent(at: path) else { return }
        let canResume = path == resumable ? try await canResume(partial, details) : false
        guard try startsOver(from: partial, canResume: canResume, isOldFile: isOldFile, details) else { return }
        try await remove(partial, at: path, about: .partialExists, &details)
    }

    /// Whether `partial` is to be given up; false if the item goes on from it. Every other answer is thrown.
    func startsOver(
        from partial: Entry, canResume: Bool, isOldFile: Bool = false, _ details: ItemDetails
    ) throws -> Bool {
        switch partialAction(details, isOldFile: isOldFile) {
        case .startOver: return true
        case .resume where canResume: return false
        case .skip: throw ConflictOutcome.skip(warning: nil)
        default:
            throw ConflictOutcome.ask(
                .partialExists, source: source, destination: partial, canResume: canResume, isAboutOldFile: isOldFile)
        }
    }

    private func partialAction(_ details: ItemDetails, isOldFile: Bool) -> ConflictAction {
        action(for: .partialExists, details.conflict?.partialDecision(aboutOldFile: isOldFile), .undetermined)
    }

    /// Removes what was decided to be given up. The decision is used up with that, and the journal says so before
    /// anything is created: what appears there later is judged anew.
    func remove(
        _ entry: Entry, at path: VFSPath, about kind: ConflictKind = .fileExists, _ details: inout ItemDetails
    ) async throws {
        try await ReplacedEntry(work: work, fileSystem: destination, path: path, kind: entry.kind).remove()
        details.dropDecision(about: kind)
        try await work.save(details)
    }

    /// A move whose two paths lead to one file, `existing`, through two connections or two mount points. With another
    /// number it would only rename the file. `checkLocations` sees one path, and this what the paths do not show.
    func isMovedOntoItself(_ existing: Entry) async throws -> Bool {
        let (origin, from) = try work.requiredSource
        guard work.item.item.action == .moveByRename || work.item.removeSourceAfter, existing.kind == source.kind,
            source.kind == .directory || source.isFileOrLink && existing.canBeSameFile(as: source),
            let to = work.item.target?.path, canBeOneName(from, to), let start = from.parent, let end = to.parent
        else { return false }
        let shown = try start.appending(work.markerName)
        do {
            return try await FolderMarker.within(end, on: destination, named: work.markerName) {
                try await origin.entryIfPresent(at: shown) != nil
            }
        } catch {
            // Such as a folder that takes files only, or a server that takes no name with a dot. Not known counts as no:
            // then a new name is the worst that can happen, or each child of a folder is judged by itself.
            if work.isEnded(by: error) { throw error }
            return false
        }
    }

    /// Whether the last names of `from` and `to` lead to one file if their folders are one. A form of Unicode that
    /// differs may or may not count, so it does.
    func canBeOneName(_ from: VFSPath, _ to: VFSPath) -> Bool {
        guard let from = from.components.last, let to = to.components.last else { return false }
        return from.isEquivalent(to: to) || !capabilities.caseSensitive && FoldedName(from) == FoldedName(to)
    }

    /// A file system that ignores case can keep the spelling of the file that was replaced at `path`, `existing`. The
    /// incoming one wins (transfers.md section 9.5). If that fails, the file is complete all the same.
    func correctSpelling(at path: VFSPath, after existing: Entry) async {
        guard !capabilities.caseSensitive, let name = path.components.last, existing.name != name,
            let now = try? await destination.entryIfPresent(at: path)?.name, now != name,
            FoldedName(now) == FoldedName(name), let kept = try? path.parent?.appending(now)
        else { return }
        try? await destination.rename(kept, to: path, overwrite: false)
    }

    private func action(
        for kind: ConflictKind, _ decision: ConflictDecision?, _ order: TimeOrder
    ) -> ConflictAction {
        ConflictRules.action(
            for: kind, policy: work.spec.conflictPolicy, decision: decision,
            remembered: work.rememberedChoices[kind], isTopLevel: work.item.parentItemID == nil, order: order)
    }

    /// The first free name. The numbers count from the name that the item had first.
    private static func keepBoth(_ work: ItemWork, on destination: any FileSystem) async throws -> ConflictOutcome {
        guard let path = work.item.item.destination?.path, let directory = path.parent,
            let name = path.components.last
        else { throw VFSError.itemIncomplete }
        for number in KeepBoth.numbers {
            try work.throwIfStopRequested()
            let numbered = try directory.appending(name.numbered(number))
            if try await destination.entryIfPresent(at: numbered) == nil { return .rename(to: numbered) }
        }
        throw VFSError.alreadyExists(path)
    }

    /// Throws if the item would go to where it comes from. Only a copy can be meant to stand beside its original.
    static func checkLocations(of work: ItemWork) async throws {
        let item = work.item
        guard item.item.source == item.target else { return }
        guard item.item.action == .copy, !item.removeSourceAfter, work.spec.conflictPolicy == .keepBoth else {
            throw ConflictOutcome.skip(warning: ItemWarning.sameFile)
        }
        throw try await keepBoth(work, on: try work.requiredDestination.fileSystem)
    }
}

extension Entry {
    var isFileOrLink: Bool { kind == .file || kind == .symlink }

    /// The stored parts of an upload, which `stat` does not show.
    static func unfinishedUpload(_ name: FileName, _ size: UInt64) -> Entry {
        Entry(name: name, kind: .file, size: size, isHidden: false, backendSpecific: [:])
    }
}
