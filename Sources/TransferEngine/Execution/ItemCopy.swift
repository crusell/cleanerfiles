import EngineProtocol
import VFS

/// Copies one file or symbolic link, and removes the source if it is a move (transfers.md sections 6.1 to 6.5).
///
/// At every moment the final name holds the complete old file or the complete new one. Only in the middle of a
/// replacement without an atomic rename is it empty, and the step `replacing` is saved before. What has the final name
/// already is judged by `ConflictCheck`.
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

    /// Returns the details to save with the end of the item. `details` are those of now, if they are no longer what the
    /// item has.
    package func run(from details: ItemDetails? = nil) async throws -> ItemDetails {
        let (source, from) = try work.requiredSource
        let (destination, to) = try work.requiredDestination
        try await ConflictCheck.checkLocations(of: work)
        var attempt = Attempt(
            work: work, removesSource: removesSource, chunkSize: chunkSize, source: source, from: from,
            destination: destination, publication: try Publication(of: to, on: destination),
            details: details ?? ItemDetails(work.item))
        try await attempt.run()
        return attempt.details
    }

    /// Deletes what a cancelled item has left at its destination.
    package static func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        guard let final = item.target?.path else { return }
        if item.wasInterrupted { await FolderMarker.removeLeftBehind(by: item, on: destination) }
        // The temporary name of a batch rename holds the file itself, and no copy of it.
        if item.step == .renamedToTemp { return }
        if item.isInterruptedExchange, let source = item.item.source?.path {
            let exchange = try Publication(of: final, on: destination, incoming: source)
            // Not on the weak proof: then the old file stays.
            if try await exchange.settle(moveOf: item) == .moved {
                try await destination.removeIfPresent(exchange.old, isDirectory: false)
            }
            return
        }
        let publication = try Publication(of: final, on: destination)
        let capabilities = try await destination.capabilities(at: publication.directory)
        if item.isDirectPartial {
            try await Resume(publication: publication, capabilities: capabilities).dropUpload(item.uploadID)
        }
        if capabilities.sinkPublishesAtomically { return }
        if item.step == .replacing, try await publication.settle() {
            // There is no source here to compare a doubtful file with, so the old one stays.
            let isDoubtful = item.distrustsPartialData && destination.id == .local
            let isTakenBack = try await isDoubtful ? publication.takeBack() : false
            if !isTakenBack {
                try await destination.removeIfPresent(publication.old, isDirectory: false)
            }
        }
        if let tempName = item.tempName, try await publication.ownsTemporary(ItemDetails(item)) {
            try await destination.removeIfPresent(publication.directory.appending(tempName), isDirectory: false)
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

    /// What to do with what has the final name. Nil if the name is free.
    var resolution: ConflictCheck.Resolution?
    /// `alreadyExists` then means that something has appeared since the look at the name.
    var hasLookedFree = false
    /// The old file is being put aside. If that fails, the names say what is whose (`Publication.settle`).
    var isExchanging = false
    /// Where the source folder shows our temporary file if it is the destination folder too. Nil if that is no proof.
    var proofOfOneFolder: VFSPath?
    /// The file with the final name that the policy `resume` goes on from. It stays the user's: nothing deletes it.
    var continued: Entry?
    var ownData = OwnData.unjudged

    /// What the item has written, as far as this run knows.
    enum OwnData {
        /// It can be from an earlier run.
        case unjudged
        /// It is from this run, or was decided about in it.
        case judged
        /// The item goes on from the partial file of somebody else, but has not opened it yet. Until then the journal
        /// has only the answer, so nothing deletes that file.
        case takenOver
        /// The question is about it, so it waits for the answer too.
        case askedAbout
    }

    /// The file under the final name is not the copy that the journal says it is. No policy may leave it there without
    /// a word.
    var isDamaged = false

    var isLink: Bool { work.item.item.kind == .symlink }

    /// After a power loss a file on this Mac can have its name, its size and its date without its content, because
    /// nothing waits for the disk. A server has answered `finish`, so its file is not read back.
    var isDoubtful: Bool { details.distrustsPartialData && destination.id == .local }

    mutating func run() async throws {
        let wasCopied = details.step == .copied
        // Then it is asked about like any other.
        if details.tempName != nil, try await !publication.ownsTemporary(details) {
            details.tempName = nil
            try await work.save(details)
        }
        if try await !isPublished() {
            try await copyOrRaiseConflict()
        } else {
            // Those of a link are not counted.
            if !isLink { work.control.bytesDone = details.sourceSnapshot?.size ?? work.control.bytesDone }
            if !wasCopied { try await finishInterrupted() }
        }
        if removesSource { try await removeSource() }
        if work.edit != nil {
            details.resultSnapshot = Snapshot(try await destination.stat(publication.final, followSymlinks: false))
        }
    }

    /// Whether an earlier run has given the new file its final name.
    private mutating func isPublished() async throws -> Bool {
        if details.step == .copied {
            // Without its source nothing can be compared any more: an earlier run has removed it.
            guard isDoubtful, !isLink, try await source.entryIfPresent(at: from) != nil else { return true }
            if try await hasContentOfSource() { return true }
            giveUpDamaged()
            return false
        }
        if details.step == .published {
            let capabilities = try await destination.capabilities(at: publication.directory)
            let publishes = capabilities.sinkPublishesAtomically
            // `finish` takes the parts, and the rename of a move the temporary file.
            let unpublished =
                if publishes {
                    try await resume(capabilities).ownPartial(details)
                } else if removesSource {
                    try await destination.entryIfPresent(at: publication.temporary)
                } else { Entry?.none }
            if unpublished != nil {
                // The final name is as it was.
                details.step = .none
                try await work.save(details)
                return false
            }
            let isComplete =
                if publishes, removesSource || mayReplaceFile && !details.wasServerSide {
                    // The object can be that of somebody else, or the old one. The copy by a server replaces nothing.
                    try await isPublishedFileSame()
                } else {
                    try await removesSource ? isMoveRenamed() : isPublishedFileComplete()
                }
            details.step = .none
            if isComplete {
                details.tempName = nil
                details.forgetUpload()
            } else if isDoubtful {
                giveUpDamaged()
            } else {
                // The decision was about the file that this one has replaced. A sink that publishes may not have replaced
                // it yet, unless its upload is gone: then `finish` was done, or the store has dropped the upload for that
                // of somebody else. Where `finish` has answered, the decision is gone already.
                if !publishes || details.uploadID != nil { details.dropDecision() }
                try await work.save(details)
            }
            return isComplete
        }
        guard details.step == .replacing else {
            return try await isLink ? isLinkMade() : isPublishedWithoutAnswer()
        }
        var isPublished = try await publication.settle()
        if isPublished, isDoubtful {
            if try await !hasContentOfSource() {
                guard try await publication.takeBack() else {
                    giveUpDamaged()
                    return false
                }
                isPublished = false
            }
        } else if isPublished, removesSource, try await destination.entryIfPresent(at: publication.old) == nil,
            try await !hasContentOfSource()
        {
            // Without the old file beside it, this can be the old file: somebody can have deleted the temporary one.
            details.tempName = nil
            details.dropDecision()
            isPublished = false
        }
        // This step comes after `finish`, so a server has all of the file.
        if destination.id != .local { details.distrustsPartialData = false }
        if isPublished {
            if try await !publication.removeOld() { details.warnings.append(ItemWarning.replacedFileNotRemoved) }
            details.tempName = nil
        }
        details.step = .none
        // Before the temporary file goes: with the old step, its absence would say that the old file is the new one.
        if !isPublished { try await work.save(details) }
        return isPublished
    }

    /// The file is judged like any other, and copied again. The journal hears of it only when that is decided: until
    /// then the next run has to find it out once more.
    private mutating func giveUpDamaged() {
        details.step = .none
        details.tempName = nil
        // It was about the file that this one has replaced.
        details.dropDecision()
        isDamaged = true
    }

    /// Whether the final name has what the source has now, whatever the job asks to be verified.
    private mutating func hasContentOfSource() async throws -> Bool {
        guard let original = try await source.entryIfPresent(at: from, followSymlinks: work.isForCache),
            let copy = try await destination.entryIfPresent(at: publication.final), copy.kind == original.kind
        else { return false }
        let isSame: Bool
        if isLink {
            isSame = copy.symlinkTarget != nil && copy.symlinkTarget == original.symlinkTarget
        } else if original.kind != .file || copy.size != original.size && copy.size != nil && original.size != nil {
            isSame = false
        } else {
            let capabilities = try await destination.capabilities(at: publication.directory)
            work.control.isVerifying = true
            defer { work.control.isVerifying = false }
            isSame = try await verification(of: publication.final, capabilities).isSameContent()
        }
        if isSame { details.distrustsPartialData = false }
        return isSame
    }

    /// An earlier run of a copy has made the link, and its answer was lost. A link with the same target is as good as
    /// that one, because nothing is removed or replaced for it. Never for a move.
    private mutating func isLinkMade() async throws -> Bool {
        guard work.isRepeat, !removesSource,
            let target = try await source.entryIfPresent(at: from)?.symlinkTarget, !target.contains("\u{FFFD}"),
            try await destination.entryIfPresent(at: publication.final)?.symlinkTarget == target
        else { return false }
        // The link that was to be replaced can have had this target too.
        try await removeOwnTemporary()
        return true
    }

    /// The rename that publishes was done, and its answer was lost: the temporary file is gone, and the final name has a
    /// file that is the copy as far as can be told. Never for a move, which would remove its source for what can be
    /// somebody else's.
    private mutating func isPublishedWithoutAnswer() async throws -> Bool {
        guard work.isRepeat, !removesSource, work.item.item.kind == .file, details.tempName == publication.tempName,
            try await destination.entryIfPresent(at: publication.temporary) == nil,
            let published = try await destination.entryIfPresent(at: publication.final), published.kind == .file
        else { return false }
        if try await isCopy(published, needsDate: mayReplaceFile) {
            details.tempName = nil
            return true
        }
        isDamaged = isDoubtful
        return false
    }

    /// The temporary file of a move was complete and is gone. Its rename has taken it to the final name, unless somebody
    /// has removed it. Where no date tells, or the file that was to be replaced can still be there, the content does,
    /// because the source goes for this.
    private mutating func isMoveRenamed() async throws -> Bool {
        guard let published = try await destination.entryIfPresent(at: publication.final), published.kind == .file
        else { return false }
        if !mayReplaceFile, try await isCopy(published, needsDate: true) { return true }
        return try await hasContentOfSource()
    }

    /// `needsDate` if a file of the same size proves nothing by itself.
    private mutating func isCopy(_ published: Entry, needsDate: Bool) async throws -> Bool {
        guard published.size != nil, published.size == details.sourceSnapshot?.size,
            let original = try await unchangedSource()
        else { return false }
        let capabilities = try await destination.capabilities(at: publication.directory)
        let isLocal = source.id == .local && destination.id == .local
        if isLocal || work.spec.preserveModified, capabilities.setModifiedOnWrite || capabilities.setModified {
            // A date that is set only after the rename is missing here, and then the file is judged like any other.
            guard published.modified?.zoneKnown == true, original.modified?.zoneKnown == true,
                published.canBeSameFile(as: original)
            else { return false }
        } else if needsDate {
            // It can as well be the old file: an earlier run can have deleted the temporary one.
            return false
        }
        return try await isPublishedFileComplete()
    }

    /// Something other than a new question allows the copy to take the place of a file.
    private var mayReplaceFile: Bool {
        details.conflict?.decisions.isEmpty == false || work.rememberedChoices[.fileExists] != nil
            || work.spec.conflictPolicy == .overwrite || work.spec.conflictPolicy == .overwriteIfNewer
    }

    // MARK: Conflicts

    /// Looking for a name and taking it are two calls. A name that is taken in between is judged once like one that was
    /// taken before.
    private mutating func copyOrRaiseConflict() async throws {
        do {
            // Also if the partial data is gone by now.
            if details.conflict?.decision(for: .partialExists) == .skip { throw ConflictOutcome.skip(warning: nil) }
            do { try await copyAndVerify() } catch VFSError.alreadyExists where hasLookedFree {
                try await copyAndVerify()
            }
        } catch let outcome as ConflictOutcome where ownData != .askedAbout {
            // The item can end with this, or go on under another name.
            details.warnings.removeAll { $0 == ItemWarning.attributesDropped }
            try await startOver()
            throw outcome
        } catch let error as VFSError where error.meansDiskFull && !isExchanging {
            // The item loses its claim when it has failed, and its data would fill the disk. If this fails, the journal
            // still says what is there.
            try? await startOver()
            throw error
        }
    }

    /// Data that is not what was read is written once more, from zero (transfers.md section 10).
    private mutating func copyAndVerify() async throws {
        do { return try await copy() } catch let error as VFSError where error.isMismatch { try await startOver() }
        do { try await copy() } catch let error as VFSError where error.isMismatch {
            details.verification = .failed
            try await startOver()
            try await work.save(details)
            throw error
        }
    }

    /// Whether the edited file `entry` takes the place of `existing`, which the server has now (transfers.md section 19). False
    /// if the server has the same already. Every other answer is thrown.
    private mutating func replacesEdited(
        _ existing: Entry?, _ baseline: Snapshot, _ policy: RemoteChangePolicy, with entry: Entry
    ) async throws -> Bool {
        if let existing {
            // Its content is never what was edited.
            if !existing.isFileOrLink { throw VFSError.isADirectory(publication.final) }
            if existing.kind == .file, baseline.isStill(Snapshot(existing)) { return true }
        }
        let decision = details.conflict?.decision(for: .remoteChanged)
        if decision == .skip { throw ConflictOutcome.skip(warning: nil) }
        let now = existing.map(Snapshot.init)
        if policy == .overwrite { return true }
        // Not for what somebody has saved since the user was asked. `resultSnapshot` is what the question was about.
        if decision == .replace,
            now == nil || now == details.resultSnapshot
                || details.resultSnapshot?.isStill(now!) == true
        {
            return true
        }
        // An earlier upload can have ended before anybody heard of it.
        if existing?.kind == .file, try await hasContentOfSource() {
            try await startOver()
            details.sourceSnapshot = Snapshot(entry)
            return false
        }
        details.resultSnapshot = now
        try await work.save(details)
        throw ConflictOutcome.ask(.remoteChanged, source: entry, destination: existing)
    }

    /// Judges what has the final name. Nil if nothing has it any more.
    private mutating func judge(
        _ existing: Entry, _ check: ConflictCheck
    ) async throws -> ConflictCheck.Resolution? {
        let capabilities = check.capabilities
        let publishes = capabilities.sinkPublishesAtomically
        let needsOld = !publishes && !capabilities.atomicRename && existing.isFileOrLink
        let needsTemporary = !publishes && details.tempName == nil
        // The final name itself is opened, and that would follow a link.
        let isRefused = publishes && (isLink || existing.kind == .symlink)
        let resolution: ConflictCheck.Resolution
        do {
            resolution = try await check.resolution(
                onto: existing, needing: needsOld ? publication.old : nil,
                temporary: needsTemporary ? publication.temporary : nil, &details)
        } catch let outcome as ConflictOutcome where isDamaged && existing.kind == .file {
            // Otherwise the next run would find it out again and drop the answer.
            try await work.save(details)
            if case .skip = outcome {
                throw ConflictOutcome.ask(.fileExists, source: check.source, destination: existing)
            }
            throw outcome
        }
        guard publishes else { return resolution }
        if isRefused { throw VFSError.alreadyExists(publication.final) }
        if resolution == .remove {
            try await giveUp(existing, check)
            return nil
        }
        if removesSource, existing.canBeSameFile(as: check.source) { throw VFSError.alreadyExists(publication.final) }
        return resolution
    }

    private mutating func giveUp(_ existing: Entry, _ check: ConflictCheck) async throws {
        hasLookedFree = true
        try await check.remove(existing, at: publication.final, &details)
    }

    /// A long copy leaves time for a newer file to appear. False if the final name is free by now.
    private mutating func isStillToBeReplaced(_ check: ConflictCheck) async throws -> Bool {
        guard resolution == .replace(ifNewer: true) else { return true }
        guard let existing = try await destination.entryIfPresent(at: publication.final) else {
            details.dropDecision()
            return false
        }
        guard case .replace = try await check.resolution(onto: existing, details.conflict) else {
            // Not a file any more.
            hasLookedFree = true
            throw VFSError.alreadyExists(publication.final)
        }
        return true
    }

    // MARK: Copying

    private mutating func copy() async throws {
        isExchanging = false
        let capabilities = try await destination.capabilities(at: publication.directory)
        if capabilities.readOnly { throw VFSError.readOnly }
        if isLink, !capabilities.symlinks { throw ConflictOutcome.skip(warning: ItemWarning.symlinkSkipped) }
        let existing = try await destination.entryIfPresent(at: publication.final)
        hasLookedFree = existing == nil
        // The answer about an edited file counts also when that is gone.
        if existing == nil, work.edit == nil {
            let before = details.conflict
            details.dropDecision()
            // A question about partial data keeps what the journal has.
            if details.conflict != before { try await work.save(details) }
        }

        let entry = try await source.stat(from, followSymlinks: work.isForCache)
        // Opening a link would read its target.
        guard (entry.kind == .symlink) == isLink else { throw VFSError.sourceChanged }
        if let edit = work.edit, try await !replacesEdited(existing, edit.baseline, edit.policy, with: entry) { return }
        let check = ConflictCheck(
            work: work, destination: destination, capabilities: capabilities, source: entry,
            resumable: mayTakeOver(capabilities) ? publication.temporary : nil)
        resolution = nil
        continued = nil
        if let existing {
            if try await check.canContinue(existing, details) {
                continued = existing
            } else {
                resolution = try await judge(existing, check)
            }
        }
        var offset = continued?.size
        let replaces = if case .replace = resolution { true } else { continued != nil }
        // A link appears at once and complete, so it needs a temporary name only to replace something.
        let isTemporary = isLink ? resolution != nil : !capabilities.sinkPublishesAtomically && continued == nil
        let target = isTemporary ? publication.temporary : publication.final

        let snapshot = Snapshot(entry)
        if continued == nil, !isLink, !copiesWithin(isTemporary, replaces, capabilities) {
            offset = try await offsetInPartialData(snapshot, check)
        }
        // What the source folder shows before this run makes its temporary file proves nothing, so the look comes before.
        proofOfOneFolder = nil
        if replaces, isTemporary, check.canBeOneName(from, publication.final),
            let shown = try from.parent?.appending(publication.tempName)
        {
            // The partial file of an earlier run can be what shows there.
            var isShown = try await offset == nil ? true : source.entryIfPresent(at: shown) != nil
            if isShown {
                offset = nil
                try await startOver(capabilities)
                isShown = try await source.entryIfPresent(at: shown) != nil
            }
            if !isShown { proofOfOneFolder = shown }
        } else if offset == nil || continued != nil {
            try await startOver(capabilities)
        }
        // Not the one from discovery: this describes the bytes that are copied now. And not before the data of an
        // earlier version is gone: the journal must never have the two together.
        details.sourceSnapshot = snapshot
        details.wasServerSide = false
        details.verification = .notRun
        details.warnings.removeAll { $0 == ItemWarning.attributesDropped }
        var attributes: PreservedAttributes?
        if isLink {
            // A target that is no valid text arrives with replacement characters, and would be lost by a move.
            guard let text = entry.symlinkTarget, !text.unicodeScalars.contains("\u{FFFD}") else {
                throw VFSError.linkTargetUnknown
            }
            let destination = self.destination
            try await create(isTemporary, check) {
                do {
                    try await destination.createSymlink(at: target, target: text)
                } catch VFSError.unsupported(operation: "createSymlink") {
                    // Only the request shows it: SFTP has links, but SFTPGo makes none. Another operation in the error
                    // means that nothing can be made there, which is a failure.
                    throw ConflictOutcome.skip(warning: ItemWarning.symlinkSkipped)
                }
            }
            if removesSource {
                try await verifyLink(target, isTemporary, text)
            }
        } else {
            var preserved = try await preservedAttributes(of: entry, for: capabilities)
            // The look at the source folder can be answered from the cache of a mount.
            if work.edit != nil, let existing, existing.kind == .file { preserved.keepPermissions(of: existing) }
            if removesSource, let existing, replaces,
                !isTemporary || check.canBeOneName(from, publication.final) && existing.canBeSameFile(as: entry)
            {
                preserved.leaveNewDate()
            }
            let copied = try await copyBytes(
                of: entry, to: target, isTemporary, replaces, check, preserved, from: offset)
            // The journal has this before the file gets its name, for the run after an interruption. A clone has the date.
            if preserved.isIncomplete, !(details.wasServerSide && destination.id == .local) {
                details.warn(ItemWarning.attributesDropped)
            }
            if !isTemporary { try await notePublished() }
            try await verify(target, mayRemove: !isTemporary, copied, isResumed: offset != nil, capabilities)
            if !isTemporary { details.step = .none }
            attributes = preserved
        }
        if isTemporary { try await publish(over: existing, check) }
        if replaces, let existing { await check.correctSpelling(at: publication.final, after: existing) }
        if let attributes { await finish(with: attributes) }
    }

    private func preservedAttributes(of entry: Entry, for capabilities: Capabilities) async throws
        -> PreservedAttributes
    {
        let attributes = try await PreservedAttributes(
            modified: entry.modified, isDirectory: false, work, for: capabilities, entry: { entry })
        guard let attributes else { throw VFSError.notFound(from) }
        return attributes
    }

    /// An interruption is a warning too: the next run would find the complete file and take it for somebody else's.
    private mutating func finish(with attributes: PreservedAttributes) async {
        do {
            try await attributes.apply(
                to: publication.final, on: destination, work, isServerSide: details.wasServerSide, &details)
        } catch {
            details.warn(ItemWarning.attributesDropped)
        }
    }

    /// The run that gave the file its final name ended before it had set the rest.
    private mutating func finishInterrupted() async throws {
        do {
            guard let entry = try await unchangedSource() else { return }
            let capabilities = try await destination.capabilities(at: publication.directory)
            var attributes = try await preservedAttributes(of: entry, for: capabilities)
            // What was replaced has gone, so nothing else can tell any more whether it can have been the source.
            if details.warnings.contains(ItemWarning.attributesDropped) { attributes.leaveNewDate() }
            await finish(with: attributes)
        } catch {
            if work.isEnded(by: error) { throw error }
            details.warn(ItemWarning.attributesDropped)
        }
    }

    /// Nil if it is not what was copied any more.
    private func unchangedSource() async throws -> Entry? {
        guard let entry = try await source.entryIfPresent(at: from, followSymlinks: work.isForCache),
            entry.kind == .file,
            details.sourceSnapshot?.isSameVersion(as: Snapshot(entry)) == true
        else { return nil }
        return entry
    }

    /// The file has its final name, and the next run then knows whose it is. The upload is gone, and a later one is not
    /// ours. A decision to replace has been carried out: it was about the file that is gone.
    private mutating func notePublished() async throws {
        let before = details
        details.step = .published
        details.forgetUpload()
        // The answer to go on at the end of a file counts until that file is verified.
        if continued == nil { details.dropDecision() }
        if details != before { try await work.save(details) }
    }

    /// The sink was publishing the file, or had, and the run ended before it was verified. So the file has to be there
    /// with its size, whatever the job asks to be verified. False if it has to be judged like any other: it is not
    /// removed here, because it can be somebody else's by now.
    private mutating func isPublishedFileComplete() async throws -> Bool {
        if isDoubtful { return try await isPublishedFileSame() }
        guard let published = try await destination.entryIfPresent(at: publication.final), published.kind == .file
        else { return false }
        if let size = published.size, let expected = details.sourceSnapshot?.size, size != expected { return false }
        let capabilities = try await destination.capabilities(at: publication.directory)
        do {
            try await verify(
                publication.final, mayRemove: false, details.sourceSnapshot?.size, isResumed: false, capabilities)
        } catch VFSError.notFound {
            return false
        } catch let error as VFSError where error.isMismatch {
            return false
        }
        return true
    }

    /// This compares more than any verification does.
    private mutating func isPublishedFileSame() async throws -> Bool {
        guard try await hasContentOfSource() else { return false }
        details.verification = work.spec.verification == .none && !removesSource ? .notRun : .passed
        return true
    }

    /// Where the item goes on: in its own partial data, or in a file that the user lets it take over. Nil if it is to
    /// start over. Asks if the user has to decide, and uses the answer up (transfers.md section 7.2).
    private mutating func offsetInPartialData(_ snapshot: Snapshot, _ check: ConflictCheck) async throws -> UInt64? {
        if details.tempName == nil, let partial = try await check.partialToTakeOver(details) {
            ownData = .takenOver
            return partial.size
        }
        let isJudged = ownData != .unjudged
        if !isJudged { ownData = .judged }
        guard details.tempName != nil || details.isDirectPartial else { return nil }
        let resume = resume(check.capabilities)
        let own = try await resume.continuable(details, snapshot, of: source, at: from)
        var offset = own?.size
        var partial: Entry?
        if isJudged {
            // There is nothing to ask about what this run has made.
        } else if offset == nil {
            if work.spec.conflictPolicy == .ask { partial = try await resume.outdated(details, snapshot) }
        } else if !work.resumesAutomatically || details.conflict?.partialDecision(aboutOldFile: false) != nil {
            partial = own
        }
        if let partial {
            do {
                if try check.startsOver(from: partial, canResume: offset != nil, details) { offset = nil }
            } catch {
                if case ConflictOutcome.ask = error { ownData = .askedAbout }
                throw error
            }
        }
        details.dropDecision(about: .partialExists)
        return offset
    }

    /// Whether the item could go on from a temporary file that somebody else has left.
    private func mayTakeOver(_ capabilities: Capabilities) -> Bool {
        // As for `canContinue`: a move would remove the only file that is known to be whole.
        !removesSource && !isLink && !capabilities.sinkPublishesAtomically && !copiesWithin(true, true, capabilities)
    }

    private func resume(_ capabilities: Capabilities) -> Resume {
        Resume(publication: publication, capabilities: capabilities)
    }

    /// Removes what an earlier run of this item has left, or this one so far. Without `capabilities` it asks for them,
    /// if it needs any.
    private mutating func startOver(_ known: Capabilities? = nil) async throws {
        try await removeOwnTemporary()
        if details.isDirectPartial {
            let capabilities =
                if let known { known } else { try await destination.capabilities(at: publication.directory) }
            try await resume(capabilities).dropUpload(details.uploadID)
            details.forgetUpload()
            details.distrustsPartialData = false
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
        of entry: Entry, to target: VFSPath, _ isTemporary: Bool, _ replaces: Bool, _ check: ConflictCheck,
        _ attributes: PreservedAttributes, from offset: UInt64?
    ) async throws -> UInt64? {
        let capabilities = check.capabilities
        if copiesWithin(isTemporary, replaces, capabilities) {
            let (destination, from, control) = (self.destination, self.from, work.control)
            let copy: @Sendable () async throws -> Void = {
                try await destination.copyWithinFileSystem(from, to: target) { bytes in
                    control.didCopy(upTo: bytes)
                    control.holdWhilePaused()
                }
            }
            do {
                if isTemporary {
                    try await create(isTemporary, check, copy)
                    details.wasServerSide = true
                } else {
                    // The copy has the final name at once, so the journal has all of this before.
                    details.wasServerSide = true
                    details.distrustsPartialData = false
                    try await work.journalled(.published, &details) { _ in try await copy() }
                }
                // Only now: a clone reports nothing, and the holes of a sparse file are not counted.
                control.bytesDone = entry.size ?? control.bytesDone
                return entry.size
            } catch VFSError.unsupported {
                control.bytesDone = 0
                details.wasServerSide = false
            }
        }
        // With one session for both sides a file cannot be read and written at the same time.
        if source.id == destination.id, capabilities.doesOneThingAtATime, !work.hasTwoSessions {
            throw VFSError.unsupported(operation: "copy within one connection")
        }
        if let offset {
            let step = details.step
            do {
                return try await stream(entry, to: target, isTemporary, replaces, check, attributes, from: offset)
            } catch VFSError.unsupported {
                if let continued {
                    if work.control.bytesDone == offset {
                        // Nothing was written in this run.
                        details.step = step
                        try await work.save(details)
                    }
                    throw ConflictOutcome.ask(.fileExists, source: entry, destination: continued)
                }
                // It cannot go on from there after all. That is no failed attempt (protocols.md section 2.8).
                try await startOver(capabilities)
            }
        }
        return try await stream(entry, to: target, isTemporary, replaces, check, attributes, from: nil)
    }

    private mutating func stream(
        _ entry: Entry, to target: VFSPath, _ isTemporary: Bool, _ replaces: Bool, _ check: ConflictCheck,
        _ attributes: PreservedAttributes, from offset: UInt64?
    ) async throws -> UInt64 {
        let capabilities = check.capabilities
        let start = offset ?? 0
        // An offset is never beyond the size.
        if let size = entry.size, size - start >= Self.sizeThatNeedsSpaceCheck, capabilities.freeSpace,
            try await destination.freeSpace(at: publication.directory) < size - start
        {
            throw VFSError.insufficientSpace
        }
        let keepsUpload = resume(capabilities).keepsUpload
        let mode = offset.map { .resume(at: $0) } ?? (replaces && !isTemporary ? .truncate : WriteOptions.Mode.create)
        let options = attributes.adding(
            to: WriteOptions(
                mode: mode, expectedSize: entry.size, permissions: work.isForCache ? 0o600 : nil,
                isDownload: work.isDownload,
                uploadID: offset == nil ? nil : details.uploadID))
        let destination = self.destination
        if offset != nil {
            details.distrustsPartialData = false
            if continued != nil { details.step = .continuing }
            try await work.save(details)
            work.control.bytesDone = start
        }
        // What follows the last byte is not watched for a stall: a server can work for minutes then, and the backends
        // have their own timeouts.
        work.control.isStreaming = true
        defer { work.control.isStreaming = false }
        let input = try await source.openRead(from, offset: start)
        var isReading = true
        do {
            let output: any ByteSink
            if offset != nil {
                // Not with `create`: if this fails, the partial data is still there and still ours.
                do { output = try await destination.openWrite(target, options: options) } catch VFSError
                    .permissionDenied
                    where ownData == .takenOver
                {
                    // The file of another user. Every retry would end like this, so it counts as refused.
                    throw VFSError.unsupported(operation: "resume")
                }
            } else {
                output = try await create(isTemporary, check, keepsUpload: keepsUpload) {
                    try await destination.openWrite(target, options: options)
                }
            }
            do {
                try await noteUpload(of: output)
                if ownData == .takenOver {
                    // From here on it is the item's own.
                    ownData = .judged
                    details.tempName = publication.tempName
                    details.dropDecision(about: .partialExists)
                    try await work.save(details)
                }
                let count =
                    try await start
                    + TransferEngine.copyBytes(
                        from: input, to: output, chunkSize: chunkSize, control: work.control,
                        sinkHasOwnLimits: keepsUpload,
                        afterWrite: { try await noteUpload(of: output) })
                work.control.isStreaming = false
                if offset != nil {
                    // A connection that does one thing at a time cannot answer while the file is open.
                    await input.close()
                    isReading = false
                    try await checkResumed(count, mayReplace: isTemporary || replaces)
                } else if let size = entry.size, count < size, removesSource || work.spec.verification != .none {
                    // The source ended early. Before `finish`, which can replace a file. More bytes are no error: a log
                    // grows while it is read.
                    throw VFSError.copyHasWrongSize
                }
                // The last chunk boundary is past, and `finish` can publish.
                try throwIfCancelled()
                if !isTemporary { _ = try await isStillToBeReplaced(check) }
                let hasAttributes =
                    if isTemporary || continued != nil {
                        try await Self.finish(output)
                    } else {
                        try await finishJournalled(output, attributes)
                    }
                if !hasAttributes { details.warn(ItemWarning.attributesDropped) }
                if isReading { await input.close() }
                return count
            } catch {
                work.control.isStreaming = false
                await output.abort()
                await noteLeft(by: output)
                throw error
            }
        } catch {
            work.control.isStreaming = false
            if isReading { await input.close() }
            throw error
        }
    }

    /// Without the id nobody could go on with the upload or drop it, so the journal has it before the next byte is sent.
    private mutating func noteUpload(of output: any ByteSink) async throws {
        guard details.isDirectPartial, details.uploadID == nil, let id = await output.uploadID else { return }
        var known = details
        known.uploadID = id
        try await work.save(known)
        details = known
    }

    /// What an aborted sink has kept. After `finish` the id stays: that its upload is gone tells the next run something.
    private mutating func noteLeft(by output: any ByteSink) async {
        let before = details
        if await output.leavesGap { details.distrustsPartialData = true }
        if details.isDirectPartial, details.step != .published { details.uploadID = await output.uploadID }
        if details != before { try? await work.save(details) }
    }

    /// `finish` gives the file its final name. The journal has that before, because the answer can be lost.
    private mutating func finishJournalled(
        _ output: any ByteSink, _ attributes: PreservedAttributes
    ) async throws -> Bool {
        // The next run does not know what a move has replaced, and so not that the date was to stay new.
        if attributes.isIncomplete { details.warn(ItemWarning.attributesDropped) }
        return try await work.journalled(.published, &details) { _ in try await Self.finish(output) }
    }

    /// False if the file is complete, but without its date or its permissions.
    private static func finish(_ output: any ByteSink) async throws -> Bool {
        do {
            try await output.finish()
            return true
        } catch let error as VFSError where error == .attributesNotSet { return false }
    }

    /// Before the end of a copy that went on from partial data. Except for a wrong size, an error leaves that data to the
    /// next run, which sees what has changed.
    private func checkResumed(_ count: UInt64, mayReplace: Bool) async throws {
        let entry = try await source.stat(from, followSymlinks: work.isForCache)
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
    /// are kept. If only the answer is missing, the file can be there, and it is empty.
    private mutating func create<Created: Sendable>(
        _ isTemporary: Bool, _ check: ConflictCheck, keepsUpload: Bool = false,
        _ call: @Sendable () async throws -> Created
    ) async throws -> Created {
        if details.step == .continuing { details.step = .none }
        if isTemporary {
            var check = check
            // The item could not go on from it after all, so the user has to decide again.
            if ownData == .takenOver { check.resumable = nil }
            // The call finds it too. But if the item is cancelled meanwhile, the name cannot be forgotten any more, and
            // `discard` would delete the file.
            try await check.clear(publication.temporary, &details)
            details.dropDecision(about: .partialExists)
            details.tempName = publication.tempName
        } else if keepsUpload {
            details.dropDecision(about: .partialExists)
            details.isDirectPartial = true
        }
        // What was in doubt is gone by now, and what follows is new.
        details.distrustsPartialData = false
        try await work.save(details)
        do {
            return try await call()
        } catch let error as VFSError
            where isTemporary && !isLink && [.connectionLost, .timedOut, .cancelled].contains(error)
        {
            details.sourceSnapshot = .unwritten
            try? await work.save(details)
            throw error
        } catch {
            if isTemporary || details.isDirectPartial {
                details.tempName = nil
                details.forgetUpload()
                try? await work.save(details)
                if isTemporary, case VFSError.alreadyExists = error {
                    // Somebody has made one since the look, and nothing of ours is there.
                    hasLookedFree = true
                    try await check.clear(publication.temporary, &details)
                }
            }
            throw error
        }
    }

    /// Removes the temporary file that this item has made, in this run or an earlier one.
    private mutating func removeOwnTemporary() async throws {
        guard let tempName = details.tempName else { return }
        // Asked again: another Mac can have begun to write to an empty one meanwhile.
        if try await publication.ownsTemporary(details) {
            try await destination.removeIfPresent(publication.directory.appending(tempName), isDirectory: false)
        }
        details.tempName = nil
        details.distrustsPartialData = false
        try await work.save(details)
    }

    private func verification(of target: VFSPath, _ capabilities: Capabilities) -> Verification {
        Verification(
            source: source, from: from, destination: destination, target: target,
            targetChecksums: capabilities.checksums, chunkSize: chunkSize, control: work.control)
    }

    /// Of a move, and of a copy that went on from partial data, at least the size is checked. What differs is deleted.
    private mutating func verify(
        _ target: VFSPath, mayRemove: Bool, _ copied: UInt64?, isResumed: Bool, _ capabilities: Capabilities
    ) async throws {
        let asked = work.spec.verification
        work.control.isVerifying = true
        defer { work.control.isVerifying = false }
        do {
            details.verification = try await verification(of: target, capabilities).check(
                asked == .none && (removesSource || isResumed) ? .size : asked, copied: copied,
                isServerSide: details.wasServerSide, needsSize: removesSource)
        } catch let error as VFSError where error.isMismatch {
            // The file system has copied what was there by then, which can be more than there was before.
            if details.wasServerSide, !removesSource, try await unchangedSource() == nil {
                details.verification = .downgraded(reason: Verification.Downgrade.sourceChanged.rawValue)
                return
            }
            details.step = continued == nil ? .none : .continuing
            if continued != nil {
                // With the step `published` the next run would look at the file again, and drop the answer about it.
                details.distrustsPartialData = true
                try await work.save(details)
            } else if mayRemove {
                try await destination.removeIfPresent(target, isDirectory: false)
            }
            throw error
        }
    }

    /// The least that a move needs to know before it removes the source.
    private mutating func verifyLink(_ target: VFSPath, _ isTemporary: Bool, _ text: String) async throws {
        if try await destination.stat(target, followSymlinks: false).symlinkTarget == text {
            details.verification = .passed
            return
        }
        if isTemporary { try? await removeOwnTemporary() }
        throw VFSError.copyHasWrongTarget
    }

    // MARK: Publishing

    private mutating func publish(over existing: Entry?, _ check: ConflictCheck) async throws {
        var replaces = false
        if case .replace = resolution {
            if let proofOfOneFolder, try await source.entryIfPresent(at: proofOfOneFolder) != nil {
                // Both sides are one file, through two connections, two mount points or a link: it would be replaced by
                // its copy, and by a move then removed as the source.
                throw ConflictOutcome.skip(warning: ItemWarning.sameFile)
            }
            replaces = try await isStillToBeReplaced(check)
        }
        // A pause does not stop what is left to do.
        try throwIfCancelled()
        // Only now, so that a copy that fails leaves it.
        if resolution == .remove, let existing { try await giveUp(existing, check) }
        if !replaces { hasLookedFree = true }
        isExchanging = replaces && !check.capabilities.atomicRename
        let publish: @Sendable (ItemDetails) async throws -> ItemDetails = {
            [publication, replaces, atomically = check.capabilities.atomicRename, save = work.save] details in
            // In a task of its own, which the cancellation of this one does not reach.
            try await Task {
                try await publication.publish(replacing: replaces, atomically: atomically, details, save: save)
            }.value
        }
        do {
            // A copy needs no proof that the file is its own, because nothing is removed for it.
            let needsProof = removesSource && !isLink && !isExchanging
            details = try await needsProof ? work.journalled(.published, &details, publish) : publish(details)
        } catch VFSError.alreadyExists(let path) where replaces && path == publication.old {
            // Nothing has been changed yet: somebody has made a file with that name since the look.
            hasLookedFree = true
            throw VFSError.alreadyExists(path)
        }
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
        var hasCopy = true
        do {
            // If it is gone, an earlier run has removed it.
            if let original = try await source.entryIfPresent(at: from) {
                do { try await checkCopy(of: original) } catch let error as VFSError {
                    hasCopy = !error.meansNoCopy
                    throw error
                }
                try throwIfCancelled()
                try await source.removeIfPresent(from, isDirectory: false)
            }
        } catch {
            let isStopped = work.control.stop != nil || VFSError.isInterruption(error)
            if !isStopped {
                let before = details
                details.warn(ItemWarning.sourceNotRemoved)
                // Otherwise every later run would end here again. The next one copies anew, and asks about what has the
                // name: a decision to replace was about the file that the copy has replaced.
                if !hasCopy {
                    details.step = .none
                    details.dropDecision()
                }
                if details != before { try? await work.save(details) }
            }
            throw error
        }
        details.warnings.removeAll { $0 == ItemWarning.sourceNotRemoved }
    }

    /// Throws an error that `meansNoCopy` if the final name does not have a copy of `original`.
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

extension ItemDetails {
    /// It is finished or dropped, or was never started. The next one for the name can be anybody's.
    fileprivate mutating func forgetUpload() {
        isDirectPartial = false
        uploadID = nil
    }
}

extension Snapshot {
    package init(_ entry: Entry) {
        self.init(size: entry.size, modified: entry.modified, etag: nil)
    }
}

extension Entry {
    /// Whether this can be `source` seen through another connection. For where no temporary file tells: a move that
    /// replaced a file by itself would then remove it. What is not known counts as the same, except a size that only
    /// this side lacks: then the copy cannot be verified, and the source stays.
    func canBeSameFile(as source: Entry) -> Bool {
        guard let sourceSize = source.size else { return true }
        guard size == sourceSize else { return false }
        guard let modified, let other = source.modified, modified.zoneKnown, other.zoneKnown else { return true }
        // One side may round where the other cuts off.
        return abs(modified.seconds - other.seconds) <= max(modified.precision.seconds, other.precision.seconds)
    }
}
