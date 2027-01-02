import VFS

// The rules of a sync that the engine and the app share: the app shows what the engine will do with a plan, and counts it
// as the engine does (transfers.md section 18).

/// The codes of `SyncPlanEntry.reason`; the UI turns them into text.
package enum PlanReason: String, Sendable, CaseIterable {
    case destinationNewer  // skipped by one-way
    case destinationWasNewer  // overwritten by Mirror
    case orderUnclear  // conflict; Mirror copies
    case containsExcluded, nameEncoding
    case linksUnsupported, linkTargetUnknown, notCopyable
}

/// Codes in `JobItem.warnings`; the UI turns them into text.
package enum SkipReason: String, Sendable, CaseIterable {
    /// An item that has changed, appeared or disappeared on either side since the comparison.
    case changedSinceComparison
    /// Something that the sync leaves alone is now in a folder that was to be copied or deleted as a whole.
    case excludedItemAppeared
    /// The user has chosen an action that could lose something, or that is not possible.
    case overrideRefused
    /// The synced folder has a Trash, and the disk of this item in it has none. The user was told that it goes to the Trash.
    case noTrash
}

extension SyncPlanEntry {
    /// Whether the engine carries out this action for the entry. `skip` is always allowed. False when the source is
    /// missing.
    package func allows(_ action: Action) -> Bool {
        let isDeletion: Bool
        let source: Entry?
        let other: Entry?
        switch action {
        case .skip: return true
        case .copyToRight: (isDeletion, source, other) = (false, left, right)
        case .copyToLeft: (isDeletion, source, other) = (false, right, left)
        case .deleteLeft: (isDeletion, source, other) = (true, left, right)
        case .deleteRight: (isDeletion, source, other) = (true, right, left)
        }
        guard let source, difference != .unreadable, error == nil else { return false }
        let reason = PlanReason(rawValue: reason)
        if !isDeletion {
            if source.kind == .other || [.linksUnsupported, .notCopyable, .linkTargetUnknown].contains(reason) {
                return false
            }
        }
        // A file takes the place of a file. Anything else that is there is removed before the copy.
        let removed = isDeletion ? source : source.kind == .file && other?.kind == .file ? nil : other
        guard let removed else { return true }
        if [.containsExcluded, .nameEncoding].contains(reason) { return false }
        // A folder onto a folder would lose what only the other one has, and each item in them has its own entry. Such a
        // folder has no contents, and neither has one that could not be read.
        return removed.kind != .directory || contents?.excluded == 0
    }
}

extension SyncPlan.Counts {
    package static func counting(_ entries: some Sequence<SyncPlanEntry>) -> SyncPlan.Counts {
        var counts = SyncPlan.Counts()
        for entry in entries { counts.add(entry) }
        return counts
    }

    package mutating func add(_ entry: SyncPlanEntry) {
        if entry.difference == .identical {
            identical += 1
        } else if entry.difference == .unreadable {
            error += 1
        } else if entry.isConflict {
            conflict += 1
        }
        let source: Entry?
        let destination: Entry?
        switch entry.action {
        case .skip:
            return
        case .deleteLeft:
            delete = Self.items(delete, with: entry.left, in: entry)
            return
        case .deleteRight:
            delete = Self.items(delete, with: entry.right, in: entry)
            return
        case .copyToRight:
            (source, destination) = (entry.left, entry.right)
        case .copyToLeft:
            (source, destination) = (entry.right, entry.left)
        }
        if entry.difference == .typeMismatch {
            delete = Self.items(delete, with: destination, in: entry)
            copy = Self.items(copy, with: source, in: entry)
        } else if destination == nil {
            copy = Self.items(copy, with: source, in: entry)
        } else {
            update += 1
        }
        let bytes: UInt64 =
            switch source?.kind {
            case .file: source?.size ?? 0
            case .directory: entry.contents?.bytes ?? 0
            default: 0
            }
        // A server can send any size.
        let (sum, isTooMuch) = bytesToCopy.addingReportingOverflow(bytes)
        bytesToCopy = isTooMuch ? .max : sum
    }

    /// `count`, the item, and what is in it if it is a directory.
    private static func items(_ count: Int, with item: Entry?, in entry: SyncPlanEntry) -> Int {
        let inside = item?.kind == .directory ? entry.contents?.items ?? 0 : 0
        let (first, isTooMuch) = count.addingReportingOverflow(1)
        let (sum, isStillTooMuch) = first.addingReportingOverflow(inside)
        return isTooMuch || isStillTooMuch ? .max : sum
    }
}
