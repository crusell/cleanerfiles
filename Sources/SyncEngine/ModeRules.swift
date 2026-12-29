import EngineProtocol
import VFS

/// The codes of `SyncPlanEntry.reason`; the UI turns them into text.
package enum PlanReason: String, Sendable, CaseIterable {
    case destinationNewer  // skipped by one-way
    case destinationWasNewer  // overwritten by Mirror
    case orderUnclear  // conflict; Mirror copies
    case containsExcluded, nameEncoding
    case linksUnsupported, linkTargetUnknown, notCopyable
}

/// What a mode does with a difference (transfers.md sections 18.1, 18.3 step 7 and 18.5).
struct ModeRules: Sendable {
    enum Side: Sendable { case left, right }

    private let mode: SyncSpec.Mode
    private let left: Capabilities
    private let right: Capabilities
    /// Nil for two-way.
    let destination: Side?

    init(spec: SyncSpec, left: Capabilities, right: Capabilities) {
        mode = spec.mode
        self.left = left
        self.right = right
        destination = spec.destination
    }

    /// The side that Mirror deletes from; nil in the other modes.
    var deletingSide: Side? { mode == .mirror ? destination : nil }

    /// Sets action, reason and isConflict from the difference. `obstacle` is why Mirror must not delete the destination
    /// item: `.containsExcluded` or `.nameEncoding`.
    func decide(_ entry: inout SyncPlanEntry, obstacle: PlanReason?) {
        entry.action = .skip
        entry.reason = ""
        entry.isConflict = false
        switch entry.difference {
        case .identical:
            break
        case .caseCollision, .unreadable:
            entry.isConflict = true
        case .leftOnly:
            decideOneSided(&entry, on: .left, obstacle: obstacle)
        case .rightOnly:
            decideOneSided(&entry, on: .right, obstacle: obstacle)
        case .leftNewer:
            decideNewer(&entry, on: .left)
        case .rightNewer:
            decideNewer(&entry, on: .right)
        case .differentUndetermined:
            if let destination, mode == .mirror {
                copy(&entry, from: opposite(destination), .orderUnclear)
            } else {
                entry.reason = PlanReason.orderUnclear.rawValue
                entry.isConflict = true
            }
        case .typeMismatch:
            guard let destination, mode == .mirror else {
                entry.isConflict = true
                return
            }
            if let obstacle {
                entry.reason = obstacle.rawValue
                entry.isConflict = true
            } else {
                // A copy action here means: delete the destination item, then copy.
                copy(&entry, from: opposite(destination))
            }
        }
    }

    private func decideOneSided(_ entry: inout SyncPlanEntry, on side: Side, obstacle: PlanReason?) {
        guard side == destination else {
            copy(&entry, from: side)
            return
        }
        guard mode == .mirror else { return }
        if let obstacle {
            entry.reason = obstacle.rawValue
            // Excluded items are meant to stay; a name in another encoding may be the source's own.
            entry.isConflict = obstacle == .nameEncoding
        } else {
            entry.action = side == .left ? .deleteLeft : .deleteRight
        }
    }

    private func decideNewer(_ entry: inout SyncPlanEntry, on newer: Side) {
        if newer != destination {
            copy(&entry, from: newer)
        } else if mode == .mirror {
            copy(&entry, from: opposite(newer), .destinationWasNewer)
        } else {
            entry.reason = PlanReason.destinationNewer.rawValue
        }
    }

    private func opposite(_ side: Side) -> Side { side == .left ? .right : .left }

    /// Copies, unless the item cannot be copied: then nothing is deleted for it either.
    private func copy(_ entry: inout SyncPlanEntry, from side: Side, _ reason: PlanReason? = nil) {
        guard let item = side == .left ? entry.left : entry.right else { return }
        let receiving = side == .left ? right : left
        if item.kind == .symlink, !receiving.symlinks {
            entry.reason = PlanReason.linksUnsupported.rawValue
        } else if item.kind == .other {
            entry.reason = PlanReason.notCopyable.rawValue
        } else if entry.difference == .typeMismatch, item.kind == .symlink, item.comparableTarget == nil {
            // The deletion would succeed and the copy fail.
            entry.reason = PlanReason.linkTargetUnknown.rawValue
            entry.isConflict = true
        } else {
            entry.action = side == .left ? .copyToRight : .copyToLeft
            entry.reason = reason?.rawValue ?? ""
        }
    }
}

extension SyncSpec {
    /// The side that is written to; nil for two-way.
    var destination: ModeRules.Side? { mode == .twoWay ? nil : direction == .leftToRight ? .right : .left }
}

extension SyncPlan.Counts {
    static func counting(_ entries: [SyncPlanEntry]) -> SyncPlan.Counts {
        var counts = SyncPlan.Counts()
        for entry in entries { counts.add(entry) }
        return counts
    }

    private mutating func add(_ entry: SyncPlanEntry) {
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
