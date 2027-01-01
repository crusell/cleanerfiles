import Foundation

/// One rule of a batch rename (transfers.md section 20.1, design-spec.md section 14). Each rule changes the name that
/// the rule before it gave. The extension is left alone unless Change Case is asked to change it.
public enum RenameRule: Equatable, Sendable {
    case replaceText(ReplaceText)
    case addText(AddText)
    case number(Number)
    case changeCase(ChangeCase)
    case date(InsertDate)
    case removeCharacters(RemoveCharacters)

    public struct ReplaceText: Equatable, Sendable {
        public var find: String
        public var replacement: String
        /// ICU syntax, with `$1` for a capture group in the replacement.
        public var isRegularExpression: Bool
        public var isCaseSensitive: Bool

        public init(
            find: String = "", replacement: String = "", isRegularExpression: Bool = false,
            isCaseSensitive: Bool = true
        ) {
            self.find = find
            self.replacement = replacement
            self.isRegularExpression = isRegularExpression
            self.isCaseSensitive = isCaseSensitive
        }
    }

    public struct AddText: Equatable, Sendable {
        public enum Side: Sendable, CaseIterable { case before, after }
        public var text: String
        public var side: Side

        public init(text: String = "", side: Side = .after) {
            self.text = text
            self.side = side
        }
    }

    /// Where a number or a date goes.
    public enum Position: Sendable, CaseIterable { case before, after, replace }

    public struct Number: Equatable, Sendable {
        public var start: Int
        /// The number is padded with zeros to this many digits.
        public var digits: Int
        public var position: Position
        /// Between the number and the name. Not used when the number replaces the name.
        public var separator: String

        public init(start: Int = 1, digits: Int = 3, position: Position = .after, separator: String = "-") {
            self.start = start
            self.digits = digits
            self.position = position
            self.separator = separator
        }
    }

    public struct ChangeCase: Equatable, Sendable {
        public enum Style: Sendable, CaseIterable { case lower, upper, title }
        public enum Part: Sendable, CaseIterable { case name, nameExtension, both }
        public var style: Style
        public var part: Part

        public init(style: Style = .lower, part: Part = .name) {
            self.style = style
            self.part = part
        }
    }

    public struct InsertDate: Equatable, Sendable {
        public enum Source: Sendable, CaseIterable { case modified, created }
        public var source: Source
        /// A date format pattern, read with a fixed POSIX locale.
        public var format: String
        public var position: Position

        public init(source: Source = .modified, format: String = "yyyy-MM-dd", position: Position = .before) {
            self.source = source
            self.format = format
            self.position = position
        }
    }

    public struct RemoveCharacters: Equatable, Sendable {
        public enum Side: Sendable, CaseIterable { case start, end }
        public var side: Side
        public var count: Int

        public init(side: Side = .start, count: Int = 1) {
            self.side = side
            self.count = count
        }
    }

    /// The type of a rule, for the pop-up that chooses it.
    public enum Kind: Sendable, CaseIterable {
        case replaceText, addText, number, changeCase, date, removeCharacters

        /// A new rule of this type.
        public var empty: RenameRule {
            switch self {
            case .replaceText: .replaceText(ReplaceText())
            case .addText: .addText(AddText())
            case .number: .number(Number())
            case .changeCase: .changeCase(ChangeCase())
            case .date: .date(InsertDate())
            case .removeCharacters: .removeCharacters(RemoveCharacters())
            }
        }
    }

    public var kind: Kind {
        switch self {
        case .replaceText: .replaceText
        case .addText: .addText
        case .number: .number
        case .changeCase: .changeCase
        case .date: .date
        case .removeCharacters: .removeCharacters
        }
    }

    /// Why a rule cannot be used. Its text is the app's own, never that of the system.
    public enum Problem: Equatable, Sendable {
        case unmatchedParenthesis
        case invalidRegularExpression
    }
}

/// What the rules need to know of an item.
public struct RenameItem: Equatable, Sendable {
    public let name: String
    public let isFolder: Bool
    public let modified: Date?
    public let created: Date?

    public init(name: String, isFolder: Bool = false, modified: Date? = nil, created: Date? = nil) {
        self.name = name
        self.isFolder = isFolder
        self.modified = modified
        self.created = created
    }
}

/// A name split into what the rules change and the extension, which they leave alone. A folder has no extension, and
/// neither has a name whose only dot is its first or last character.
struct NameParts: Equatable {
    var stem: String
    var nameExtension: String?

    init(_ name: String, isFolder: Bool) {
        guard !isFolder, let dot = name.lastIndex(of: "."), dot != name.startIndex,
            name.index(after: dot) != name.endIndex
        else {
            stem = name
            nameExtension = nil
            return
        }
        stem = String(name[..<dot])
        nameExtension = String(name[name.index(after: dot)...])
    }

    var joined: String { nameExtension.map { "\(stem).\($0)" } ?? stem }
}

/// The rules, ready to be applied to many names. Made where it is used, because a date formatter is not sendable.
struct CompiledRules {
    private enum Step {
        case plain(RenameRule.ReplaceText)
        case pattern(NSRegularExpression, template: String)
        case addText(RenameRule.AddText)
        case number(RenameRule.Number)
        case changeCase(RenameRule.ChangeCase)
        case date(RenameRule.InsertDate, DateFormatter)
        case removeCharacters(RenameRule.RemoveCharacters)
        /// A rule that cannot be used, kept so that the steps have the indexes of the rules.
        case skip
    }

    private let steps: [Step]
    /// By the index of the rule.
    let problems: [Int: RenameRule.Problem]

    /// The result of one item.
    struct Result: Equatable {
        let name: String
        /// The first Replace Text rule that found nothing in the name.
        let unmatchedRule: Int?
    }

    init(_ rules: [RenameRule], timeZone: TimeZone) {
        var steps: [Step] = []
        var problems: [Int: RenameRule.Problem] = [:]
        for (index, rule) in rules.enumerated() {
            switch rule {
            case .replaceText(let replace) where replace.isRegularExpression && !replace.find.isEmpty:
                do {
                    let options: NSRegularExpression.Options = replace.isCaseSensitive ? [] : [.caseInsensitive]
                    let expression = try NSRegularExpression(pattern: replace.find, options: options)
                    steps.append(.pattern(expression, template: replace.replacement))
                } catch {
                    problems[index] =
                        Self.hasUnmatchedParenthesis(replace.find) ? .unmatchedParenthesis : .invalidRegularExpression
                    steps.append(.skip)
                }
            case .replaceText(let replace): steps.append(.plain(replace))
            case .date(let date):
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = timeZone
                formatter.dateFormat = date.format
                steps.append(.date(date, formatter))
            case .addText(let add): steps.append(.addText(add))
            case .number(let number): steps.append(.number(number))
            case .changeCase(let change): steps.append(.changeCase(change))
            case .removeCharacters(let remove): steps.append(.removeCharacters(remove))
            }
        }
        self.steps = steps
        self.problems = problems
    }

    /// `index`: the place of the item in the pane's sort order, from 0.
    func apply(to item: RenameItem, at index: Int) -> Result {
        var parts = NameParts(item.name, isFolder: item.isFolder)
        var unmatched: Int?
        for (rule, step) in steps.enumerated() {
            switch step {
            case .plain(let replace):
                let options: String.CompareOptions = replace.isCaseSensitive ? [] : [.caseInsensitive]
                guard !replace.find.isEmpty, parts.stem.range(of: replace.find, options: options) != nil else {
                    if unmatched == nil { unmatched = rule }
                    continue
                }
                parts.stem = parts.stem.replacingOccurrences(
                    of: replace.find, with: replace.replacement, options: options)
            case .pattern(let expression, let template):
                guard let replaced = Self.replace(expression, in: parts.stem, with: template) else {
                    if unmatched == nil { unmatched = rule }
                    continue
                }
                parts.stem = replaced
            case .date(let date, let formatter):
                guard let when = date.source == .modified ? item.modified : item.created else { continue }
                parts.stem = Self.place(formatter.string(from: when), date.position, separator: "", in: parts.stem)
            case .addText(let add):
                parts.stem = add.side == .before ? add.text + parts.stem : parts.stem + add.text
            case .number(let number):
                let value = number.start + index
                let digits = String(value.magnitude)
                let padded = String(repeating: "0", count: max(number.digits - digits.count, 0)) + digits
                let text = (value < 0 ? "-" : "") + padded
                parts.stem = Self.place(text, number.position, separator: number.separator, in: parts.stem)
            case .changeCase(let change):
                if change.part != .nameExtension { parts.stem = Self.convert(parts.stem, change.style) }
                if change.part != .name {
                    parts.nameExtension = parts.nameExtension.map { Self.convert($0, change.style) }
                }
            case .removeCharacters(let remove):
                let count = max(remove.count, 0)
                parts.stem = String(remove.side == .start ? parts.stem.dropFirst(count) : parts.stem.dropLast(count))
            case .skip: break
            }
        }
        return Result(name: parts.joined, unmatchedRule: unmatched)
    }

    /// nil without a match. Some patterns take for ever on an ordinary name, as `(\w+\s?)*x` does, so a cancelled task
    /// stops in the middle of a match. Its result is never used.
    private static func replace(
        _ expression: NSRegularExpression, in text: String, with template: String
    ) -> String? {
        var matches: [NSTextCheckingResult] = []
        expression.enumerateMatches(
            in: text, options: .reportProgress, range: NSRange(text.startIndex..., in: text)
        ) { match, _, stop in
            if let match { matches.append(match) } else if Task.isCancelled { stop.pointee = true }
        }
        guard !matches.isEmpty else { return nil }
        let result = NSMutableString(string: text)
        // From the end, so that the ranges before stay right.
        for match in matches.reversed() {
            let replacement = expression.replacementString(for: match, in: text, offset: 0, template: template)
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }

    private static func place(
        _ text: String, _ position: RenameRule.Position, separator: String, in stem: String
    ) -> String {
        switch position {
        case .before: text + separator + stem
        case .after: stem + separator + text
        case .replace: text
        }
    }

    private static let posix = Locale(identifier: "en_US_POSIX")

    private static func convert(_ text: String, _ style: RenameRule.ChangeCase.Style) -> String {
        switch style {
        case .lower: return text.lowercased(with: posix)
        case .upper: return text.uppercased(with: posix)
        case .title:
            // Not `capitalized`, whose words also end at an apostrophe or a digit.
            var result = ""
            var startsWord = true
            for character in text {
                result +=
                    startsWord ? String(character).uppercased(with: posix) : String(character).lowercased(with: posix)
                startsWord = character.isWhitespace || character == "-" || character == "_"
            }
            return result
        }
    }

    /// Whether the brackets `(` and `)` do not pair up, outside character classes and escapes.
    private static func hasUnmatchedParenthesis(_ pattern: String) -> Bool {
        var depth = 0
        var isEscaped = false
        var inClass = false
        for character in pattern {
            if isEscaped {
                isEscaped = false
                continue
            }
            switch character {
            case "\\": isEscaped = true
            case "[": inClass = true
            case "]": inClass = false
            case "(" where !inClass: depth += 1
            case ")" where !inClass:
                depth -= 1
                if depth < 0 { return true }
            default: break
            }
        }
        return depth != 0
    }
}
