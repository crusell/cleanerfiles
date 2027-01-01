import AppCore
import Foundation
import PaneUI
import VFS

/// The texts of Rename Items… (design-spec.md section 14). Names in sentences are escaped and isolated (security.md
/// section 4.2); reasons come from the case of the error, never from a server's text.
enum BatchRenameTexts {
    static func text(_ key: String.LocalizationValue) -> String {
        String(localized: key, bundle: .module)
    }

    static func title(_ count: Int) -> String {
        String(localized: "batchRename.title \(count)", bundle: .module)
    }

    /// The last two folders of the path, as in "Documents › Photos".
    static func subtitle(_ folder: Location) -> String {
        let names = folder.path.components.suffix(2).map { VisibleName.isolated($0.display) }
        let path = names.isEmpty ? "/" : names.joined(separator: " › ")
        return String(localized: "batchRename.subtitle \(path)", bundle: .module)
    }

    /// The name of the type of the rule.
    static func kind(_ rule: RenameRule) -> String {
        switch rule {
        case .replaceText: text("batchRename.kind.replaceText")
        case .addText: text("batchRename.kind.addText")
        case .number: text("batchRename.kind.number")
        case .changeCase: text("batchRename.kind.changeCase")
        case .date: text("batchRename.kind.date")
        case .removeCharacters: text("batchRename.kind.removeCharacters")
        }
    }

    static func side(_ side: RenameRule.AddText.Side) -> String {
        switch side {
        case .before: text("batchRename.position.before")
        case .after: text("batchRename.position.after")
        }
    }

    static func position(_ position: RenameRule.Position) -> String {
        switch position {
        case .before: text("batchRename.position.before")
        case .after: text("batchRename.position.after")
        case .replace: text("batchRename.position.replace")
        }
    }

    static func style(_ style: RenameRule.ChangeCase.Style) -> String {
        switch style {
        case .lower: text("batchRename.case.lower")
        case .upper: text("batchRename.case.upper")
        case .title: text("batchRename.case.title")
        }
    }

    static func part(_ part: RenameRule.ChangeCase.Part) -> String {
        switch part {
        case .name: text("batchRename.part.name")
        case .nameExtension: text("batchRename.part.extension")
        case .both: text("batchRename.part.both")
        }
    }

    static func source(_ source: RenameRule.InsertDate.Source) -> String {
        switch source {
        case .modified: text("batchRename.source.modified")
        case .created: text("batchRename.source.created")
        }
    }

    static func removeSide(_ side: RenameRule.RemoveCharacters.Side) -> String {
        switch side {
        case .start: text("batchRename.remove.start")
        case .end: text("batchRename.remove.end")
        }
    }

    static func ruleProblem(_ problem: RenameRule.Problem) -> String {
        switch problem {
        case .unmatchedParenthesis: text("batchRename.rule.unmatchedParenthesis")
        case .invalidRegularExpression: text("batchRename.rule.invalidRegularExpression")
        }
    }

    /// The note of a row: what went wrong in the job, else the problem, else the first rule that found nothing.
    static func note(_ row: BatchRenameRow, _ outcome: BatchRenameModel.Outcome?) -> String? {
        switch outcome {
        case .failed(let error): return error?.transferReason ?? text("batchRename.outcome.failed")
        case .cancelled: return text("batchRename.outcome.cancelled")
        case .renamed: return text("batchRename.outcome.renamed")
        case .waiting, nil: break
        }
        if let problem = row.problem { return Self.problem(problem) }
        if let rule = row.unmatchedRule {
            return String(localized: "batchRename.note.noMatch \(rule + 1)", bundle: .module)
        }
        return nil
    }

    static func problem(_ problem: BatchRenameProblem) -> String {
        switch problem {
        case .duplicate: text("batchRename.problem.duplicate")
        case .existsInFolder: text("batchRename.problem.existsInFolder")
        case .empty: text("batchRename.problem.empty")
        case .reserved: text("batchRename.problem.reserved")
        case .invalidCharacter(let character):
            String(
                localized: "batchRename.problem.invalidCharacter \(character == "\0" ? "NUL" : String(character))",
                bundle: .module)
        case .tooLong: text("batchRename.problem.tooLong")
        }
    }

    /// What the footer says is wrong, and how to fix it. nil when nothing is.
    @MainActor static func problem(in model: BatchRenameModel) -> String? {
        if let error = model.submitError {
            let reason = error.transferReason ?? text("batchRename.outcome.failed")
            return String(localized: "batchRename.footer.notStarted \(reason)", bundle: .module)
        }
        if case .ended = model.phase, model.failedCount > 0 {
            return String(localized: "batchRename.footer.failed \(model.failedCount)", bundle: .module)
        }
        guard model.phase == .editing else { return nil }
        let preview = model.preview
        if let rule = preview.ruleProblems.keys.min() {
            return String(localized: "batchRename.footer.rule \(rule + 1)", bundle: .module)
        }
        guard preview.isComplete else { return nil }
        let rows = preview.rows
        let duplicates = rows.count { $0.problem == .duplicate }
        if duplicates > 0 { return String(localized: "batchRename.footer.duplicate \(duplicates)", bundle: .module) }
        let taken = rows.count { $0.problem == .existsInFolder }
        if taken > 0 { return String(localized: "batchRename.footer.existsInFolder \(taken)", bundle: .module) }
        let invalid = preview.problemCount
        if invalid > 0 { return String(localized: "batchRename.footer.invalid \(invalid)", bundle: .module) }
        return nil
    }

    static func noConflicts(isUndoable: Bool) -> String {
        isUndoable ? text("batchRename.footer.ready.undoable") : text("batchRename.footer.ready")
    }

    static func apply(_ count: Int) -> String {
        String(localized: "batchRename.apply \(count)", bundle: .module)
    }

    static func retry(_ count: Int) -> String {
        String(localized: "batchRename.retry \(count)", bundle: .module)
    }

    static func renaming(_ done: Int, of total: Int) -> String {
        String(localized: "batchRename.renaming \(done) \(total)", bundle: .module)
    }
}
