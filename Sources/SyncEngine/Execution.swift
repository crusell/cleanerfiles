import EngineProtocol
import TransferEngine
import VFS

/// Codes in `JobItem.warnings`; the UI turns them into text.
package enum SkipReason: String, Sendable, CaseIterable {
    /// An item that has changed, appeared or disappeared on either side since the comparison.
    case changedSinceComparison
    /// Something that the sync leaves alone is now in a folder that was to be copied or deleted as a whole.
    case excludedItemAppeared
    /// The user has chosen an action that could lose something, or that is not possible.
    case overrideRefused
}

extension ConflictOutcome {
    static func skipped(_ reason: SkipReason) -> ConflictOutcome { .skip(warning: reason.rawValue) }
}

/// Turns a confirmed plan into the items of one job (transfers.md section 18.6).
package enum SyncExecution {
    /// The folders to copy come first, then files and links, then the deletions. An entry that is skipped makes no item.
    ///
    /// `spec.operation` is `.syncExecution` with the id of `plan`. Throws `unsupported("syncExecution")` for another plan,
    /// an index that the plan does not have, or two overrides of one entry.
    package static func job(
        for plan: SyncPlan, entries: [SyncPlanEntry], spec: JobSpec
    ) throws -> (spec: JobSpec, items: [PlannedItem]) {
        let invalid = VFSError.unsupported(operation: "syncExecution")
        guard case .syncExecution(let id, let overrides) = spec.operation, id == plan.id else { throw invalid }
        var chosen: [Int: SyncPlanEntry.Action] = [:]
        for override in overrides {
            guard chosen.updateValue(override.action, forKey: override.entryIndex) == nil else { throw invalid }
        }
        var folders: [PlannedItem] = []
        var others: [PlannedItem] = []
        var deletions: [PlannedItem] = []
        for entry in entries {
            let action = chosen.removeValue(forKey: entry.index) ?? entry.action
            guard let step = Step(entry, action, plan.spec) else { continue }
            let item = try step.item
            if step.isDeletion {
                deletions.append(item)
            } else if item.kind == .directory {
                folders.append(item)
            } else {
                others.append(item)
            }
        }
        guard chosen.isEmpty else { throw invalid }
        var spec = spec
        // What nobody has decided about overwrites nothing. `SyncPerformer` decides for each item.
        spec.conflictPolicy = .skip
        spec.preserveModified = plan.spec.preserveModified
        return (spec, folders + others + deletions)
    }
}

/// What is done for one entry.
private struct Step {
    let entry: SyncPlanEntry
    let sync: SyncSpec
    let isDeletion: Bool
    /// The side that has what is copied or deleted.
    let origin: ModeRules.Side

    /// Nil if nothing is done.
    init?(_ entry: SyncPlanEntry, _ action: SyncPlanEntry.Action, _ sync: SyncSpec) {
        switch action {
        case .skip: return nil
        case .copyToRight: (isDeletion, origin) = (false, .left)
        case .copyToLeft: (isDeletion, origin) = (false, .right)
        case .deleteLeft: (isDeletion, origin) = (true, .left)
        case .deleteRight: (isDeletion, origin) = (true, .right)
        }
        self.entry = entry
        self.sync = sync
    }

    private var source: Entry? { origin == .left ? entry.left : entry.right }
    private var other: Entry? { origin == .left ? entry.right : entry.left }

    private func location(on side: ModeRules.Side) throws -> Location {
        let root = side == .left ? sync.left : sync.right
        let names = side == .left ? entry.relativePath : entry.rightPath ?? entry.relativePath
        return Location(
            fileSystem: root.fileSystem, path: try VFSPath(components: root.path.components + names))
    }

    var item: PlannedItem {
        get throws {
            let from = try location(on: origin)
            let to = try location(on: origin == .left ? .right : .left)
            let usesTrash = sync.trashLocalDeletions && from.fileSystem == .local
            let action: JobItem.Action = isDeletion ? usesTrash ? .trash : .delete : .copy
            let kind: JobItem.Kind =
                switch source?.kind ?? entry.kind {
                case .directory: .directory
                case .symlink: .symlink
                case .file, .other: .file
                }
            guard let source, isAllowed(source) else {
                return PlannedItem(
                    kind: kind, action: action, source: from, skipReason: SkipReason.overrideRefused.rawValue)
            }
            let expectation = SyncExpectation(
                source: SyncExpectation.Seen(source, of: entry),
                // Of the counterpart of a deletion only matters that it is what it was. What is in it stays.
                other: other.map { SyncExpectation.Seen($0, of: isDeletion ? nil : entry) },
                counterpart: isDeletion ? to : nil)
            return PlannedItem(
                kind: kind, action: action, source: from, destination: isDeletion ? nil : to,
                size: isDeletion || source.kind != .file ? 0 : source.size ?? 0, expectation: expectation)
        }
    }

    /// The plan itself never has an action that is not.
    private func isAllowed(_ source: Entry) -> Bool {
        if entry.difference == .unreadable || entry.error != nil { return false }
        let reason = PlanReason(rawValue: entry.reason)
        if !isDeletion {
            if source.kind == .other || [.linksUnsupported, .notCopyable, .linkTargetUnknown].contains(reason) {
                return false
            }
        }
        let removed = isDeletion ? source : SyncExpectation.isReplacedByFile(source.kind, other?.kind) ? nil : other
        guard let removed else { return true }
        if [.containsExcluded, .nameEncoding].contains(reason) { return false }
        // A folder onto a folder would lose what only the other one has, and each item in them has its own entry. Such a
        // folder has no contents, and neither has one that could not be read.
        return removed.kind != .directory || entry.contents?.excluded == 0
    }
}

extension SyncExpectation {
    /// Whether a file takes the place of a file. Anything else that is there is removed before the copy.
    static func isReplacedByFile(_ source: Entry.Kind, _ other: Entry.Kind?) -> Bool {
        source == .file && other == .file
    }
}

extension SyncExpectation.Seen {
    /// The contents of `planned` are about the only folder in it.
    init(_ entry: Entry, of planned: SyncPlanEntry?) {
        let folder = entry.kind == .directory ? planned : nil
        self.init(
            kind: entry.kind, snapshot: Snapshot(compared: entry),
            linkTarget: entry.comparableTarget == nil ? nil : entry.symlinkTarget,
            contents: folder?.contents, contentsDigest: folder?.contentsDigest)
    }

    /// Whether `entry` is what was seen, as far as it can be told without what is in a folder.
    func matches(_ entry: Entry) -> Bool {
        guard kind == entry.kind else { return false }
        // Its size and its date change with what is in it.
        if kind == .directory { return true }
        if let linkTarget, let target = entry.comparableTarget, Array(linkTarget.utf8) != target { return false }
        return snapshot.isSame(as: Snapshot(compared: entry))
    }
}

extension Snapshot {
    /// With the ETag, which the backends give for display.
    init(compared entry: Entry) {
        self.init(size: entry.size, modified: entry.modified, etag: entry.backendSpecific["etag"])
    }

    /// For two looks at one item of one side. In doubt it is another one.
    func isSame(as other: Snapshot) -> Bool {
        if let size, let otherSize = other.size, size != otherSize { return false }
        if let etag, let otherTag = other.etag, etag.strongTag != otherTag.strongTag { return false }
        if let modified, let otherModified = other.modified { return modified.isSame(as: otherModified) }
        // A listing can lack what a look at the one item has.
        return size == other.size
    }
}

extension String {
    /// Servers give a tag as a weak one at first, and not every answer has the quotation marks.
    fileprivate var strongTag: Substring {
        let tag = hasPrefix("W/") ? dropFirst(2) : self[...]
        return tag.count > 1 && tag.first == "\"" && tag.last == "\"" ? tag.dropFirst().dropLast() : tag
    }
}

extension Timestamp {
    /// Of one item of one side. Both come from the same clock, so that there is no tolerance unless one of them is from a
    /// listing with minutes or without a zone. FTP lists in a zone that it does not name, and `MDTM` answers in UTC.
    fileprivate func isSame(as other: Timestamp) -> Bool {
        if zoneKnown != other.zoneKnown {
            // Of a time with only a day nothing shows which part of the difference is the zone.
            if precision == .day || other.precision == .day {
                return [.equal, .undetermined].contains(order(comparedTo: other))
            }
            return FileComparison.isZoneOffset(self, other)
        }
        if isCoarse || other.isCoarse || !zoneKnown {
            return abs(nanoseconds(since: other)) <= tolerance(comparedTo: other)
        }
        guard precision == .nanosecond, other.precision == .nanosecond else { return seconds == other.seconds }
        return (seconds, nanoseconds) == (other.seconds, other.nanoseconds)
    }
}
