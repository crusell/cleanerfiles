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

    /// What to do with `existing`, which has the name that the item is to get. `conflict` is the item's, as it is now:
    /// a decision counts only for the kind that it was made for.
    func resolution(onto existing: Entry, _ conflict: JobItem.ItemConflict?) async throws -> Resolution {
        // Keep both was decided before, and somebody else has taken the name since.
        if work.item.item.resultPath != nil { throw try await Self.keepBoth(work, on: destination) }

        let collides = try await work.collidesWithSibling(!capabilities.caseSensitive)
        let kind = ConflictRules.kind(of: work.item.item.kind, onto: existing.kind, collides: collides)
        let action = { action(for: kind, conflict, $0) }
        switch action(TimeOrder(of: source.modified, comparedTo: existing.modified)) {
        // Nothing starts over here: that is for partial files.
        case .ask, .startOver: throw ConflictOutcome.ask(kind, source: source, destination: existing)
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

    /// The same for a file or link that needs the temporary `names` to take the place of `existing`. What has one of
    /// them is asked about before `existing` is: later, two conflicts of one item would ask in turns for ever. An item
    /// that is skipped or gets another name does not need them.
    func resolution(
        onto existing: Entry, needing names: [VFSPath], upload: Resume? = nil, _ details: inout ItemDetails
    ) async throws -> Resolution {
        let answer: Result<Resolution, any Error>
        do {
            answer = .success(try await resolution(onto: existing, details.conflict))
        } catch ConflictOutcome.ask(let kind, let source, let destination) {
            answer = .failure(ConflictOutcome.ask(kind, source: source, destination: destination))
        }
        for name in names { try await clear(name, &details) }
        if let upload { try await clear(upload, &details) }
        return try answer.get()
    }

    /// The same as for a partial file, for an unfinished upload of somebody else to the final name.
    func clear(_ upload: Resume, _ details: inout ItemDetails) async throws {
        guard !details.isDirectPartial, let size = try await upload.uploadLength(),
            let name = upload.publication.final.components.last
        else { return }
        try checkStartOver(
            Entry(name: name, kind: .file, size: size, isHidden: false, backendSpecific: [:]), details)
        try await upload.dropUpload()
        details.conflict = nil
        try await work.save(details)
    }

    /// Looks for a partial file of somebody else at `path`, which is a temporary name. Returns when the name is free:
    /// only the user can decide to remove such a file.
    func clear(_ path: VFSPath, _ details: inout ItemDetails) async throws {
        guard let partial = try await destination.entryIfPresent(at: path) else { return }
        try checkStartOver(partial, details)
        try await remove(partial, at: path, &details)
    }

    /// Returns only if `partial` is to be given up.
    private func checkStartOver(_ partial: Entry, _ details: ItemDetails) throws {
        switch action(for: .partialExists, details.conflict, .undetermined) {
        case .startOver: return
        case .skip: throw ConflictOutcome.skip(warning: nil)
        default: throw ConflictOutcome.ask(.partialExists, source: source, destination: partial)
        }
    }

    /// Removes what was decided to be given up. The decision is used up with that, and the journal says so before
    /// anything is created: what appears there later is judged anew.
    func remove(_ entry: Entry, at path: VFSPath, _ details: inout ItemDetails) async throws {
        try await ReplacedEntry(work: work, fileSystem: destination, path: path, kind: entry.kind).remove()
        details.conflict = nil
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
        for kind: ConflictKind, _ conflict: JobItem.ItemConflict?, _ order: TimeOrder
    ) -> ConflictAction {
        ConflictRules.action(
            for: kind, policy: work.spec.conflictPolicy, decision: conflict?.kind == kind ? conflict?.decision : nil,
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

extension ItemDetails {
    /// What the user has decided about has gone, and the decision with it: what appears under the name later is judged
    /// anew. A decision about a partial file is for another name.
    mutating func dropDecision() {
        if conflict?.kind != .partialExists { conflict = nil }
    }
}

extension Entry {
    var isFileOrLink: Bool { kind == .file || kind == .symlink }
}
