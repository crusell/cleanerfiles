import EngineProtocol
import VFS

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
