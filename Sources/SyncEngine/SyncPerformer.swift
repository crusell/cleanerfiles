import EngineProtocol
import TransferEngine
import VFS

/// Carries out the items of a sync, and leaves those of every other job to `DataPath` (transfers.md section 18.6).
///
/// It looks at both sides again before it does anything. An item that is not as it was compared is skipped with a
/// `SkipReason`, and in doubt it is not. Nothing asks the user: the plan was confirmed, and the deletions wait for everything
/// else.
package struct SyncPerformer: ItemPerformer {
    private let base: DataPath

    package init(_ base: DataPath = DataPath()) {
        self.base = base
    }

    package func perform(_ work: ItemWork) async throws -> ItemDetails {
        guard work.phase == .start, let sync = work.sync else { return try await base.perform(work) }
        var attempt = Attempt(base: base, work: work, sync: sync, item: work.item)
        return try await attempt.run()
    }

    package func removeMany(
        _ items: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> [JobItemID: VFSError] {
        try await base.removeMany(items, on: fileSystem)
    }

    package func discard(_ item: TransferItem, on destination: any FileSystem) async throws {
        try await base.discard(item, on: destination)
    }

    package func takeBack(
        _ item: TransferItem, _ cycle: [TransferItem], on fileSystem: any FileSystem
    ) async throws -> TakenBack {
        try await base.takeBack(item, cycle, on: fileSystem)
    }

    package func exclusions(of sync: SyncSpec) -> EntryFilter? {
        let exclusions = Exclusions(patterns: sync.exclude, includeHidden: sync.includeHidden)
        return { entry, directory in
            // What is on neither side was not compared.
            guard let (_, names) = sync.place(of: directory) else { return true }
            return exclusions.excludes(entry, in: names)
        }
    }
}

/// One run of an item.
private struct Attempt {
    let base: DataPath
    let work: ItemWork
    let sync: SyncSpec
    /// As the journal has it.
    var item: TransferItem

    /// Every outcome but a skip is one that the queue would ask about. Nothing that the item has written stays behind.
    mutating func run() async throws -> ItemDetails {
        do {
            return try await perform()
        } catch let outcome as ConflictOutcome {
            try work.control.throwIfStopped()
            if item.hasPartialData { try await discardPartialData() }
            if case .skip(.some) = outcome { throw outcome }
            throw ConflictOutcome.skipped(.changedSinceComparison)
        }
    }

    private mutating func perform() async throws -> ItemDetails {
        switch (item.item.action, item.expectation) {
        case (.copy, let expectation?): try await copy(expectation)
        // A folder that was looked at before, or something in one.
        case (.copy, nil): try await carryOut(.skip)
        case (.delete, let expectation?), (.trash, let expectation?): try await delete(expectation)
        default: throw VFSError.unsupported(operation: "syncExecution")
        }
    }

    // MARK: Copying

    private mutating func copy(_ expectation: SyncExpectation) async throws -> ItemDetails {
        let source = try ComparedItem(work.source, item.item.source, of: sync, control: work.control)
        let target = try ComparedItem(work.destination, item.item.destination, of: sync, control: work.control)
        try await source.check(expectation.source)
        var replaced = expectation.other
        if let other = replaced, !SyncExpectation.isReplacedByFile(expectation.source.kind, other.kind) {
            try await checkReadable(source, expectation.source.kind, for: target)
            _ = try await remove(
                target, other, toTrash: sync.trashLocalDeletions && target.location.fileSystem == .local)
            // From here on it is a copy to a free name, also after a crash.
            var details = ItemDetails(item)
            details.expectation?.other = nil
            details.expectation?.removal = nil
            try await save(details)
            replaced = nil
        } else {
            let isAsSeen = { (entry: Entry?) in
                if let entry, let replaced { replaced.matches(entry) } else { entry == nil && replaced == nil }
            }
            var existing = try await target.look()
            if existing != nil, !isAsSeen(existing), work.isRepeat || item.step != .none {
                // It can be what an earlier run has written. `DataPath` finds that out, and replaces nothing.
                return try await carryOut(.skip)
            }
            if item.step == .replacing {
                // The old file gets its name back before it is judged.
                try await discardPartialData()
                existing = try await target.look()
            }
            guard isAsSeen(existing) else { throw ConflictOutcome.skipped(.changedSinceComparison) }
            // The final name has what it had before.
            if item.step == .published { item.step = .none }
        }
        if expectation.source.kind == .directory { throw NeedsExpansion() }
        return try await carryOut(replaced == nil ? .skip : .overwrite)
    }

    /// Before the item at the destination goes, so that it does not go for nothing. What is in a folder was read already.
    private func checkReadable(_ source: ComparedItem, _ kind: Entry.Kind, for target: ComparedItem) async throws {
        let path = target.location.path
        let capabilities = try await target.fileSystem.capabilities(at: path.parent ?? path)
        if capabilities.readOnly { throw VFSError.readOnly }
        switch kind {
        case .directory: break
        case .file:
            let bytes = try await source.fileSystem.openRead(source.location.path, offset: 0)
            do { _ = try await bytes.read(upTo: 1) } catch {
                await bytes.close()
                throw error
            }
            await bytes.close()
        case .symlink:
            guard capabilities.symlinks, try await source.look()?.comparableTarget != nil else {
                throw ConflictOutcome.skipped(.overrideRefused)
            }
        case .other: throw ConflictOutcome.skipped(.overrideRefused)
        }
    }

    /// Lets `DataPath` perform the item. It never asks about a name that is taken with `.skip`, but always about partial
    /// data. The item's own is then given up once.
    private mutating func carryOut(_ policy: ConflictPolicy) async throws -> ItemDetails {
        do {
            return try await performBase(policy)
        } catch let outcome as ConflictOutcome {
            guard case .ask(.partialExists, _, _, _, _) = outcome, item.hasPartialData else { throw outcome }
            try work.control.throwIfStopped()
            try await discardPartialData()
            return try await performBase(policy)
        }
    }

    private mutating func performBase(_ policy: ConflictPolicy) async throws -> ItemDetails {
        let saved = SavedItem(item)
        var next = work.performing(item) { [save = work.save] details in
            try await save(details)
            await saved.apply(details)
        }
        next.spec.conflictPolicy = policy
        do {
            return try await base.perform(next)
        } catch {
            item = await saved.item
            throw error
        }
    }

    private mutating func discardPartialData() async throws {
        guard let destination = work.destination else { throw VFSError.unsupported(operation: "syncExecution") }
        try await base.discard(item, on: destination)
        var details = ItemDetails(item)
        details.tempName = nil
        details.step = .none
        details.isDirectPartial = false
        details.uploadID = nil
        details.distrustsPartialData = false
        details.conflict = nil
        try await save(details)
    }

    private mutating func save(_ details: ItemDetails) async throws {
        try await work.save(details)
        item.apply(details)
    }

    // MARK: Deleting

    private mutating func delete(_ expectation: SyncExpectation) async throws -> ItemDetails {
        let counterpart = try ComparedItem(
            work.counterpart, expectation.counterpart, of: sync, control: work.control)
        try await counterpart.check(expectation.other, withContents: false)
        let deleted = try ComparedItem(work.source, item.item.source, of: sync, control: work.control)
        let path = try await remove(deleted, expectation.source, toTrash: item.item.action == .trash)
        var details = ItemDetails(item)
        details.resultPath = path
        return details
    }

    /// Returns where the item is in the Trash, if that is known. An error of the Trash never leads to a removal for good.
    ///
    /// `SyncExpectation.removal` is saved before, also for a file, where it is empty. So only an item that this one has begun
    /// to remove may be gone.
    private mutating func remove(
        _ target: ComparedItem, _ seen: SyncExpectation.Seen, toTrash: Bool
    ) async throws -> VFSPath? {
        let items: [SyncExpectation.Removable]
        let earlier = item.expectation?.removal
        if let earlier {
            guard let rest = try await target.checkRest(seen, of: earlier) else { return nil }
            items = rest
        } else {
            items = try await target.check(seen)
        }
        // Before anything is saved.
        let goesToTrash = toTrash ? try await target.goesToTrash() : false
        let isDirectory = seen.kind == .directory
        if isDirectory {
            // Somebody is changing it.
            if try await work.isBeingFilled(target.location) {
                throw ConflictOutcome.skipped(.changedSinceComparison)
            }
            try await work.willReplaceFolder(target.location)
        }
        if earlier == nil {
            var details = ItemDetails(item)
            details.expectation?.removal = items
            try await save(details)
        }
        try work.control.throwIfStopped()
        let path = target.location.path
        guard goesToTrash else {
            try await target.remove(items, isDirectory: isDirectory)
            return nil
        }
        do { return try await target.fileSystem.trash(path) } catch VFSError.notFound { return nil }
    }
}

/// What `DataPath` has saved of an item that it has not finished.
private actor SavedItem {
    private(set) var item: TransferItem

    init(_ item: TransferItem) {
        self.item = item
    }

    func apply(_ details: ItemDetails) { item.apply(details) }
}

extension ItemWork {
    fileprivate func performing(
        _ item: TransferItem, save: @escaping @Sendable (ItemDetails) async throws -> Void
    ) -> ItemWork {
        ItemWork(
            item: item, phase: phase, spec: spec, source: source, destination: destination, control: control,
            save: save, rememberedChoices: rememberedChoices, collidesWithSibling: collidesWithSibling,
            isBeingFilled: isBeingFilled, isMadeByOther: isMadeByOther, willReplaceFolder: willReplaceFolder,
            isWrittenByOther: isWrittenByOther, hasSkippedChildren: hasSkippedChildren,
            hasFailedChildren: hasFailedChildren, quarantinesDownloads: quarantinesDownloads,
            resumesAutomatically: resumesAutomatically, hasTwoSessions: hasTwoSessions, sync: sync,
            counterpart: counterpart)
    }
}
