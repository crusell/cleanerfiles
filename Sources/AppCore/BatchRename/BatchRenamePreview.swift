import Foundation
import VFS

/// What is wrong with the new name of one item (transfers.md section 20.1). Any of them disables Rename.
public enum BatchRenameProblem: Hashable, Sendable {
    /// Another item of the batch gets the same name, compared under the folder's rule for case. Names that differ only
    /// in their Unicode form count as the same, because the engine refuses such pairs.
    case duplicate
    /// An item of the folder that is not renamed away has the name, whether the pane shows it or not.
    case existsInFolder
    case empty
    /// `.` or `..`.
    case reserved
    /// `/` or NUL.
    case invalidCharacter(Character)
    /// Longer than 255 bytes in UTF-8.
    case tooLong
    /// The old name has bytes that cannot be read as text, and the new one would have U+FFFD for good in their place.
    case unreadable
}

/// One row of the preview.
public struct BatchRenameRow: Equatable, Sendable, Identifiable {
    /// The place of the item in the pane's sort order.
    public let id: Int
    public let oldName: FileName
    public let newName: String
    /// The first Replace Text rule, counted from 0, that found nothing in the name.
    public let unmatchedRule: Int?
    public var problem: BatchRenameProblem?

    public var isUnchanged: Bool { newName.utf8.elementsEqual(oldName.display.utf8) }
}

/// The preview of a batch rename, as a pure function of the items in the pane's sort order, the rules and the folder.
public struct BatchRenamePreview: Equatable, Sendable {
    public private(set) var rows: [BatchRenameRow]
    /// By the index of the rule.
    public let ruleProblems: [Int: RenameRule.Problem]
    /// False while only some rows are there, and until problems have been looked for.
    public let isComplete: Bool

    /// Counted once, when the problems are looked for.
    public private(set) var changedCount = 0
    public private(set) var problemCount = 0
    public private(set) var duplicateCount = 0
    public private(set) var takenCount = 0

    public static let empty = BatchRenamePreview(rows: [], ruleProblems: [:], isComplete: false)

    init(rows: [BatchRenameRow], ruleProblems: [Int: RenameRule.Problem], isComplete: Bool) {
        self.rows = rows
        self.ruleProblems = ruleProblems
        self.isComplete = isComplete
    }

    /// Whether Rename can be chosen.
    public var canApply: Bool { isComplete && ruleProblems.isEmpty && problemCount == 0 && changedCount > 0 }

    /// The new names of the items in `range` only, without problems: what the visible rows need first.
    static func rows(
        _ items: ArraySlice<(FileName, RenameItem)>, rules: CompiledRules
    ) -> [BatchRenameRow] {
        var rows: [BatchRenameRow] = []
        rows.reserveCapacity(items.count)
        for index in items.indices {
            // A result that a newer one has replaced is not finished.
            if index % 512 == 0, Task.isCancelled { return rows }
            let (name, item) = items[index]
            let result = rules.apply(to: item, at: index)
            rows.append(
                BatchRenameRow(id: index, oldName: name, newName: result.name, unmatchedRule: result.unmatchedRule))
        }
        return rows
    }

    /// `folder`: every entry of the folder, hidden ones included. Checks for cancellation between the steps.
    static func compute(
        items: [(FileName, RenameItem)], rules: [RenameRule], folder: [FileName], caseSensitive: Bool,
        timeZone: TimeZone
    ) -> BatchRenamePreview? {
        let compiled = CompiledRules(rules, timeZone: timeZone)
        let rows = Self.rows(items[...], rules: compiled)
        if Task.isCancelled { return nil }
        var preview = BatchRenamePreview(rows: rows, ruleProblems: compiled.problems, isComplete: true)
        preview.findProblems(in: folder, caseSensitive: caseSensitive)
        return Task.isCancelled ? nil : preview
    }

    /// Marks each row whose new name cannot be used.
    mutating func findProblems(in folder: [FileName], caseSensitive: Bool) {
        (changedCount, problemCount, duplicateCount, takenCount) = (0, 0, 0, 0)
        let comparison = NameComparison(caseSensitive: caseSensitive)
        let renamed = Set(rows.lazy.filter { !$0.isUnchanged }.map(\.oldName))
        // Those that keep their names keep them taken.
        var taken = Set<String>()
        for name in folder where !renamed.contains(name) { taken.insert(comparison.key(name.display)) }
        var counts: [String: Int] = [:]
        var keys: [String?] = []
        keys.reserveCapacity(rows.count)
        for row in rows {
            guard !row.isUnchanged else {
                keys.append(nil)
                continue
            }
            let key = comparison.key(row.newName)
            counts[key, default: 0] += 1
            keys.append(key)
        }
        for index in rows.indices {
            guard let key = keys[index] else { continue }
            let name = rows[index].newName
            let problem: BatchRenameProblem? =
                if let problem = Self.problem(with: name) {
                    problem
                } else if Self.losesBytes(of: rows[index].oldName, in: name) {
                    .unreadable
                } else if counts[key, default: 0] > 1 {
                    .duplicate
                } else if taken.contains(key) {
                    .existsInFolder
                } else {
                    nil
                }
            rows[index].problem = problem
            changedCount += 1
            if problem != nil { problemCount += 1 }
            if problem == .duplicate { duplicateCount += 1 }
            if problem == .existsInFolder { takenCount += 1 }
        }
    }

    private static func losesBytes(of old: FileName, in new: String) -> Bool {
        // Only then is U+FFFD in `display` not what the name itself says.
        new.unicodeScalars.contains("\u{FFFD}") && old.display.unicodeScalars.contains("\u{FFFD}")
            && !old.raw.elementsEqual(old.display.utf8)
    }

    private static func problem(with name: String) -> BatchRenameProblem? {
        if name.isEmpty { return .empty }
        if name == "." || name == ".." { return .reserved }
        // By bytes, because a slash with a combining mark after it is another character.
        if name.utf8.contains(UInt8(ascii: "/")) { return .invalidCharacter("/") }
        if name.utf8.contains(0) { return .invalidCharacter("\0") }
        return name.utf8.count > 255 ? .tooLong : nil
    }
}
