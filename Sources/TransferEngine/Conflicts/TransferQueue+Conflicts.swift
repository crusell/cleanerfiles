import EngineProtocol
import VFS

/// Items whose name at the destination is taken (transfers.md section 9). The performer finds that out and throws a
/// `ConflictOutcome`; the queue keeps the question, the answer and what follows from it.
///
/// The journal does not keep the two entries of a question. To ask it again, the item starts again.
extension TransferQueue {
    /// The answer to a conflict (transfers.md sections 9.1 to 9.3). Does nothing if the item no longer waits for one.
    /// Throws `unsupported` for a decision that does not fit the kind of the conflict.
    package func resolveConflict(_ resolution: ConflictResolution) throws {
        let decision = resolution.decision
        guard let record = try activeJob(resolution.jobID), let item = record.items[resolution.itemID],
            item.item.state == .needsDecision, let conflict = item.item.conflict
        else { return }
        let kind = conflict.kind
        guard ConflictRules.decisions(for: kind).contains(decision), conflict.accepts(decision) else {
            throw VFSError.unsupported(operation: "resolveConflict")
        }
        if decision == .stop { return try cancel(resolution.jobID) }
        try change(record) { change in
            var answered: Set = [item.item.id]
            if resolution.applyToAll {
                change.job.rememberedChoices[kind] = decision
                // Those that cannot go on from their partial data still ask.
                answered.formUnion(
                    (record.openConflicts[kind] ?? []).filter {
                        record.items[$0]?.item.conflict?.accepts(decision) == true
                    })
            }
            for id in answered { try change.answer(id, with: decision) }
        }
        schedule()
    }

    /// Asks every open question again with fresh entries: after the app has connected again, and for `M2-T18` after a
    /// restart.
    package func raiseConflictsAgain() throws {
        if let haltError { throw haltError }
        for record in active.values {
            try change(record) { change in
                for id in record.openConflicts.values.joined() { try change.update(id) { $0.state = .pending } }
            }
        }
        schedule()
    }
}

extension TransferQueue {
    /// What `ItemWork.isBeingFilled` answers. A folder that has been made holds no claim while its children are copied,
    /// so the items are asked. One that has not started yet does not count: it finds what is there then.
    func isBeingFilled(_ folder: Location, besides id: JobItemID) throws -> Bool {
        if let haltError { throw haltError }
        let key = ClaimKey(folder)
        return active.values.contains { record in
            record.items.values.contains { item in
                let hasStarted =
                    item.item.state == .running || item.item.state == .awaitingChildren
                    || !item.item.state.isTerminal && item.hasPartialData
                return hasStarted && item.item.id != id && item.target.map { key.holds(ClaimKey($0)) } == true
            }
        }
    }

    /// What `ItemWork.isMadeByOther` answers.
    func isMade(_ folder: Location, besides id: JobItemID) throws -> Bool {
        if let haltError { throw haltError }
        return active.values.contains { $0.madeFolders[folder]?.contains { $0 != id } == true }
    }

    /// What `ItemWork.isWrittenByOther` answers. Of a job from the journal only an item that has copied something can
    /// know the file.
    func isWritten(byOtherThan id: JobItemID, of job: JobID) throws -> Bool {
        if let haltError { throw haltError }
        guard let record = active[job], let item = record.items[id], let target = item.target else { return true }
        guard let writers = record.writers else { return item.item.bytesDone == 0 }
        return writers[ClaimKey(target)].map { $0 != id } ?? false
    }
}

extension ConflictOutcome {
    /// Of the item when its run is saved, as far as the performer can know it.
    var state: JobItem.State {
        switch self {
        case .ask: .needsDecision
        case .skip: .skipped
        case .rename: .pending
        }
    }
}

extension JobChange {
    /// Takes over what the performer has found at the destination. Does nothing if the item has ended.
    mutating func settle(_ id: JobItemID, _ outcome: ConflictOutcome, isConnected: Bool) throws {
        guard let item = liveItem(id) else { return }
        let again: JobItem.State = job.job.state == .paused ? .paused : .pending
        switch outcome {
        case .skip(let warning):
            try skip(id, warning: warning)
        case .rename(let path):
            try moveDescendants(of: id, from: item.target?.path.components.count ?? 0, to: path)
            try update(id) {
                $0.resultPath = path
                // The answer was for the temporary file of the other name.
                $0.conflict = $0.conflict?.without(.partialExists)
                $0.state = again
            }
        case .ask(let kind, let source, let destination, let canResume):
            guard isConnected else { return try update(id) { $0.state = .waitingForConnection } }
            var conflict = JobItem.ItemConflict(
                kind: kind, decision: nil, canResume: canResume, earlier: item.item.conflict?.answer(besides: kind))
            // A performer that has this answer and asks all the same would go on asking for ever.
            if let choice = job.rememberedChoices[kind], conflict.accepts(choice),
                item.item.conflict?.decision(for: kind) != choice
            {
                conflict.decision = choice
                return try update(id) {
                    $0.conflict = conflict
                    $0.state = again
                }
            }
            try update(id) {
                $0.conflict = conflict
                $0.state = .needsDecision
            }
            raised.append(
                Conflict(
                    jobID: job.job.id, itemID: id, kind: kind, source: source, destination: destination, remaining: 0,
                    canResume: canResume))
        }
    }

    /// Of an item that waits for it. It starts again, or is skipped. One that has partial data starts again also to be
    /// skipped, because only its performer can delete that.
    fileprivate mutating func answer(_ id: JobItemID, with decision: ConflictDecision) throws {
        let isOver = decision == .skip && liveItem(id)?.hasCopiedPart != true
        try update(id) {
            $0.conflict?.decision = decision
            if !isOver { $0.state = .pending }
        }
        if isOver { try skip(id) }
    }

    /// Skips an item, and with it everything below it. What the lister has not found yet, it leaves out. Does nothing if
    /// the item has ended.
    private mutating func skip(_ id: JobItemID, warning: String? = nil) throws {
        try update(id) {
            $0.state = .skipped
            if let warning { $0.warnings.append(warning) }
        }
        for child in record.children[id] ?? [] { try skip(child) }
    }

    /// The directory gets the new path `target`, and what is below it goes there too. None of that has started yet.
    /// `depth` is the length of the path that they have in common now.
    private mutating func moveDescendants(of id: JobItemID, from depth: Int, to target: VFSPath) throws {
        for child in record.children[id] ?? [] {
            guard let destination = liveItem(child)?.item.destination else { continue }
            let path = try VFSPath(components: target.components + destination.path.components.dropFirst(depth))
            try update(child) { $0.destination = Location(fileSystem: destination.fileSystem, path: path) }
            try moveDescendants(of: child, from: depth, to: target)
        }
    }
}

extension TransferItem {
    /// It has written a part of its copy, or all of it.
    fileprivate var hasCopiedPart: Bool { tempName != nil || isDirectPartial }
}
