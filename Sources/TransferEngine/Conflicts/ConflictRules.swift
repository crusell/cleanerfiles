import EngineProtocol
import VFS

/// What to do with an item whose name at the destination is taken.
package enum ConflictAction: Sendable, Equatable {
    case ask, skip, skipUnclearDate, keepBoth, replace, merge, replaceFolder, startOver
    /// Go on from what is there. Where that is not possible, it means `ask`.
    case resume
}

/// The tables of transfers.md sections 9.1 to 9.5.
package enum ConflictRules {
    package static func kind(of source: JobItem.Kind, onto existing: Entry.Kind, collides: Bool) -> ConflictKind {
        if collides { return .caseCollision }
        return switch (source, existing) {
        case (.file, .file), (.file, .symlink), (.symlink, .file), (.symlink, .symlink): .fileExists
        case (.directory, .directory): .directoryExists
        default: .typeMismatch
        }
    }

    /// What `resolveConflict` accepts. `resume` only if the conflict says so too.
    package static func decisions(for kind: ConflictKind) -> Set<ConflictDecision> {
        switch kind {
        case .fileExists: [.skip, .keepBoth, .replace, .replaceIfNewer, .stop]
        case .directoryExists: [.skip, .keepBoth, .merge, .replaceFolder, .stop]
        case .typeMismatch: [.skip, .keepBoth, .replace, .stop]
        case .caseCollision: [.skip, .keepBoth, .stop]
        case .partialExists: [.skip, .startOver, .resume, .stop]
        case .remoteChanged: [.replace, .skip, .stop]
        }
    }

    /// `order` is the date of the source compared with that of the existing entry.
    package static func action(
        for kind: ConflictKind, policy: ConflictPolicy, decision: ConflictDecision?, remembered: ConflictDecision?,
        isTopLevel: Bool, order: TimeOrder
    ) -> ConflictAction {
        // Folders below a merged folder merge without a further question (section 9.4), so an answer that was given
        // for another folder is not theirs.
        let isNested = kind == .directoryExists && !isTopLevel
        let valid = decisions(for: kind)
        let choice = [decision, isNested ? nil : remembered].compactMap { $0 }.first { valid.contains($0) }

        if let choice {
            return switch choice {
            case .skip: .skip
            case .keepBoth: .keepBoth
            case .replace: .replace
            case .replaceIfNewer: replaceIfNewer(order)
            case .merge: .merge
            case .replaceFolder: .replaceFolder
            case .startOver: .startOver
            case .resume: .resume
            // Stop cancels the job, so nothing is done to the item.
            case .stop: .ask
            }
        }

        // No policy decides about partial data, or about a remotely edited file, which has a policy of its own.
        if kind == .partialExists || kind == .remoteChanged { return .ask }

        switch policy {
        case .skip: return .skip
        case .keepBoth: return .keepBoth
        case .ask, .resume, .overwrite, .overwriteIfNewer:
            if isNested { return .merge }
            // A type mismatch and a case collision are never resolved by an overwrite policy.
            return switch (kind, policy) {
            case (.fileExists, .overwrite): .replace
            case (.fileExists, .overwriteIfNewer): replaceIfNewer(order)
            case (.fileExists, .resume): .resume
            // Never `replaceFolder`, which only the user can choose.
            case (.directoryExists, .overwrite), (.directoryExists, .overwriteIfNewer): .merge
            default: .ask
            }
        }
    }

    private static func replaceIfNewer(_ order: TimeOrder) -> ConflictAction {
        switch order {
        case .newer: .replace
        case .older, .equal: .skip
        case .undetermined: .skipUnclearDate
        }
    }
}
