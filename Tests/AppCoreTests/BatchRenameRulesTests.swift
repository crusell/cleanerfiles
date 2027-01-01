import Foundation
import Testing
import VFS

@testable import AppCore

/// The rules and problems of design-spec.md section 14 and transfers.md section 20.1, as pure functions.
@Suite(.tags(.unit, .app))
struct Unit_App_BatchRename {
    private static let utc = TimeZone(identifier: "UTC")!

    private func newNames(
        _ names: [String], _ rules: [RenameRule], folders: Set<String> = [], dates: [Date?] = []
    ) -> [String] {
        let compiled = CompiledRules(rules, timeZone: Self.utc)
        return names.enumerated().map { index, name in
            let date = index < dates.count ? dates[index] : nil
            let item = RenameItem(name: name, isFolder: folders.contains(name), modified: date, created: date)
            return compiled.apply(to: item, at: index).name
        }
    }

    private func preview(
        _ names: [String], _ rules: [RenameRule], others: [String] = [], caseSensitive: Bool = false
    ) throws -> BatchRenamePreview {
        let items = names.map { (name($0), RenameItem(name: $0)) }
        return try #require(
            BatchRenamePreview.compute(
                items: items, rules: rules, folder: (names + others).map(name), caseSensitive: caseSensitive,
                timeZone: Self.utc))
    }

    // MARK: - Rules

    struct Example: Sendable, CustomTestStringConvertible {
        let rule: RenameRule
        let before: [String]
        let after: [String]
        var testDescription: String { "\(rule)" }
    }

    static let examples: [Example] = [
        // Replace Text
        Example(
            rule: .replaceText(.init(find: "IMG_", replacement: "launch-")),
            before: ["IMG_4410.JPG", "team photo.jpg"],
            after: ["launch-4410.JPG", "team photo.jpg"]),
        Example(
            rule: .replaceText(.init(find: "img_", replacement: "x", isCaseSensitive: false)), before: ["IMG_1.jpg"],
            after: ["x1.jpg"]),
        Example(
            rule: .replaceText(.init(find: "img_", replacement: "x")), before: ["IMG_1.jpg"], after: ["IMG_1.jpg"]),
        Example(
            rule: .replaceText(.init(find: #"IMG_(\d+)"#, replacement: "photo $1", isRegularExpression: true)),
            before: ["IMG_4410.JPG"], after: ["photo 4410.JPG"]),
        Example(
            rule: .replaceText(.init(find: "JPG", replacement: "png")), before: ["JPG.JPG"], after: ["png.JPG"]),
        // Add Text
        Example(
            rule: .addText(.init(text: "Holiday-", side: .before)), before: ["001.jpg"], after: ["Holiday-001.jpg"]),
        Example(
            rule: .addText(.init(text: " (old)", side: .after)), before: ["a.txt", "b"],
            after: ["a (old).txt", "b (old)"]),
        // Number
        Example(
            rule: .number(.init(start: 1, digits: 3, position: .after, separator: "-")), before: ["a.jpg", "b.jpg"],
            after: ["a-001.jpg", "b-002.jpg"]),
        Example(
            rule: .number(.init(start: 9, digits: 2, position: .before, separator: " ")), before: ["a", "b"],
            after: ["09 a", "10 b"]),
        Example(
            rule: .number(.init(start: 1, digits: 3, position: .replace, separator: "-")), before: ["x.jpg", "y.png"],
            after: ["001.jpg", "002.png"]),
        Example(
            rule: .number(.init(start: 998, digits: 3, position: .replace)), before: ["a", "b", "c"],
            after: ["998", "999", "1000"]),
        // Change Case
        Example(
            rule: .changeCase(.init(style: .lower, part: .both)), before: ["IMG_4410.JPG"], after: ["img_4410.jpg"]),
        Example(rule: .changeCase(.init(style: .upper, part: .name)), before: ["read me.txt"], after: ["READ ME.txt"]),
        Example(
            rule: .changeCase(.init(style: .lower, part: .nameExtension)), before: ["Photo.JPG"], after: ["Photo.jpg"]),
        Example(
            rule: .changeCase(.init(style: .title, part: .name)), before: ["the QUICK-brown_fox don't 2nd.txt"],
            after: ["The Quick-Brown_Fox Don't 2nd.txt"]),
        Example(rule: .changeCase(.init(style: .upper, part: .name)), before: ["istanbul"], after: ["ISTANBUL"]),
        // Remove Characters
        Example(rule: .removeCharacters(.init(side: .start, count: 4)), before: ["IMG_4410.JPG"], after: ["4410.JPG"]),
        Example(
            rule: .removeCharacters(.init(side: .end, count: 2)), before: ["report-v2.pdf"], after: ["report-.pdf"]),
        Example(rule: .removeCharacters(.init(side: .end, count: 20)), before: ["ab.txt"], after: [".txt"]),
    ]

    @Test("Each rule changes names as the design spec says", arguments: examples)
    func rule(_ example: Example) {
        #expect(newNames(example.before, [example.rule]) == example.after)
    }

    @Test("The extension stays, a folder has none, and a dot at the start or end is no extension")
    func extensions() {
        let rule = RenameRule.addText(.init(text: "!", side: .after))
        #expect(
            newNames(["a.b.c", ".hidden", "trailing.", "Photos.app"], [rule], folders: ["Photos.app"])
                == ["a.b!.c", ".hidden!", "trailing.!", "Photos.app!"])
    }

    @Test("Date inserts the modification or creation date in the POSIX format, in the given time zone")
    func date() throws {
        let when = try #require(ISO8601DateFormatter().date(from: "2026-12-31T23:30:00Z"))
        #expect(newNames(["a.jpg"], [.date(.init())], dates: [when]) == ["2026-12-31a.jpg"])
        #expect(
            newNames(["a.jpg"], [.date(.init(format: "yyyyMMdd-", position: .before))], dates: [when])
                == ["20261231-a.jpg"])
        #expect(newNames(["a.jpg"], [.date(.init(position: .replace))], dates: [when]) == ["2026-12-31.jpg"])
        let stockholm = CompiledRules([.date(.init())], timeZone: TimeZone(identifier: "Europe/Stockholm")!)
        #expect(stockholm.apply(to: RenameItem(name: "a", modified: when), at: 0).name == "2027-01-01a")
        #expect(newNames(["a.jpg"], [.date(.init())], dates: [nil]) == ["a.jpg"], "Without a date nothing changes")
    }

    @Test("Rules compose in list order, as in the mockup")
    func compose() {
        let rules: [RenameRule] = [
            .replaceText(.init(find: "IMG_", replacement: "launch-")),
            .number(.init(start: 1, digits: 3, position: .after, separator: "-")),
            .changeCase(.init(style: .lower, part: .both)),
        ]
        let names = [
            "IMG_4410.JPG", "IMG_4411.JPG", "IMG_4412.JPG", "IMG_4413.HEIC", "team photo.jpg", "IMG_4410 copy.JPG",
        ]
        #expect(
            newNames(names, rules) == [
                "launch-4410-001.jpg", "launch-4411-002.jpg",
                "launch-4412-003.jpg", "launch-4413-004.heic", "team photo-005.jpg", "launch-4410 copy-006.jpg",
            ])
        #expect(newNames(["a"], rules.reversed()) == ["a-001"], "In the other order the case comes first")
    }

    @Test("A Replace Text rule that finds nothing is named in the row")
    func unmatched() throws {
        let rules: [RenameRule] = [
            .number(.init()), .replaceText(.init(find: "IMG_", replacement: "x")),
            .replaceText(.init(find: "zzz", replacement: "y")),
        ]
        let rows = try preview(["IMG_1.jpg", "team.jpg"], rules).rows
        #expect(rows.map(\.unmatchedRule) == [2, 1])
    }

    @Test("A regular expression that does not compile is a problem of its rule, with the app's own reason")
    func badPattern() throws {
        let unmatched = try preview(["a"], [.replaceText(.init(find: "(a", isRegularExpression: true))])
        #expect(unmatched.ruleProblems == [0: .unmatchedParenthesis] && !unmatched.canApply)
        let other = try preview(
            ["a"], [.number(.init()), .replaceText(.init(find: "a{2,1}", isRegularExpression: true))])
        #expect(other.ruleProblems == [1: .invalidRegularExpression] && !other.canApply)
        let escaped = try preview(
            ["a(b"], [.replaceText(.init(find: #"\(|[(]"#, replacement: "-", isRegularExpression: true))])
        #expect(escaped.ruleProblems.isEmpty && escaped.rows.map(\.newName) == ["a-b"])
    }

    // MARK: - Problems

    @Test("Two items that get the same name are duplicates, as in the mockup")
    func duplicates() throws {
        let result = try preview(
            ["IMG_4410.JPG", "IMG_4411.JPG", "IMG_4413.HEIC"],
            [.replaceText(.init(find: #"IMG_\d+"#, replacement: "launch", isRegularExpression: true))])
        #expect(result.rows.map(\.problem) == [.duplicate, .duplicate, nil] && !result.canApply)
    }

    @Test("Names compare under the folder's rule for case")
    func caseRule() throws {
        let rules: [RenameRule] = [.changeCase(.init(style: .upper, part: .name))]
        #expect(try preview(["a", "b"], rules, others: ["A"]).rows.map(\.problem) == [.existsInFolder, nil])
        #expect(
            try preview(["a", "b"], rules, others: ["A"], caseSensitive: true).rows.map(\.problem) == [
                .existsInFolder, nil,
            ])
        #expect(try preview(["a", "b"], rules, others: ["a2"], caseSensitive: true).canApply)
        // "Ab1" becomes "Ab" and "c" becomes "ab".
        let clash: [RenameRule] = [
            .replaceText(.init(find: "1", replacement: "")), .replaceText(.init(find: "c", replacement: "ab")),
        ]
        #expect(try preview(["Ab1", "c"], clash).rows.map(\.problem) == [.duplicate, .duplicate])
        #expect(try preview(["Ab1", "c"], clash, caseSensitive: true).rows.map(\.problem) == [nil, nil])
        let caseOnly = try preview(["readme.txt"], rules)
        #expect(caseOnly.canApply, "A change of case only is no clash with the item's own old name")
    }

    @Test("Names that differ only in Unicode form are the same name, in the batch and in the folder")
    func unicodeForm() throws {
        let composed = "\u{E9}"  // é
        let decomposed = "e\u{301}"
        let toComposed = RenameRule.replaceText(.init(find: "x", replacement: composed))
        let toDecomposed = RenameRule.replaceText(.init(find: "y", replacement: decomposed))
        let inBatch = try preview(["x", "y"], [toComposed, toDecomposed], caseSensitive: true)
        #expect(inBatch.rows.map(\.problem) == [.duplicate, .duplicate])
        let inFolder = try preview(["x"], [toComposed], others: [decomposed], caseSensitive: true)
        #expect(inFolder.rows.map(\.problem) == [.existsInFolder])
    }

    @Test("Hidden items count, an item that keeps its name keeps it taken, and a swap is fine")
    func folder() throws {
        let hidden = try preview(["a"], [.replaceText(.init(find: "a", replacement: ".secret"))], others: [".secret"])
        #expect(hidden.rows.map(\.problem) == [.existsInFolder])
        let kept = try preview(["a", "ab"], [.replaceText(.init(find: "b", replacement: ""))])
        #expect(kept.rows.map(\.problem) == [nil, .existsInFolder] && kept.rows[0].isUnchanged)
        let swap = try preview(
            ["a", "b"],
            [
                .replaceText(.init(find: "^(.)$", replacement: "$1", isRegularExpression: true)),
                .replaceText(.init(find: "a", replacement: "B")), .replaceText(.init(find: "b", replacement: "a")),
                .changeCase(.init(style: .lower)),
            ], caseSensitive: true)
        #expect(swap.rows.map(\.newName) == ["b", "a"] && swap.canApply)
    }

    @Test("Empty, . and .., a slash, NUL and more than 255 bytes are refused")
    func invalid() throws {
        func problem(_ replacement: String) throws -> BatchRenameProblem? {
            try preview(["x"], [.replaceText(.init(find: "x", replacement: replacement))]).rows[0].problem
        }
        #expect(try problem("") == .empty)
        #expect(try problem(".") == .reserved)
        #expect(try problem("..") == .reserved)
        #expect(try problem("a/b") == .invalidCharacter("/"))
        #expect(try problem("a\0b") == .invalidCharacter("\0"))
        #expect(try problem(String(repeating: "a", count: 255)) == nil)
        #expect(try problem(String(repeating: "å", count: 128)) == .tooLong, "256 bytes")
    }

    @Test("A name that is not text may lose its unreadable bytes only if they are replaced on purpose")
    func unreadable() throws {
        func problem(_ old: FileName, _ rule: RenameRule) throws -> BatchRenameProblem? {
            let preview = BatchRenamePreview.compute(
                items: [(old, RenameItem(name: old.display))], rules: [rule], folder: [old], caseSensitive: true,
                timeZone: Self.utc)
            return try #require(preview).rows[0].problem
        }
        let latin1 = FileName(raw: Data([0x63, 0x61, 0x66, 0xE9]))
        #expect(try problem(latin1, .addText(.init(text: "-old"))) == .unreadable)
        #expect(try problem(latin1, .replaceText(.init(find: "\u{FFFD}", replacement: "é"))) == nil)
        #expect(try problem(name("caf\u{FFFD}"), .addText(.init(text: "-old"))) == nil, "The name says so itself")
    }

    @Test("A regular expression that takes for ever stops when a newer rule replaces it", .timeLimit(.minutes(1)))
    func endlessPattern() async {
        let item = RenameItem(name: String(repeating: "a", count: 60))
        let rule = RenameRule.replaceText(.init(find: #"(\w+\s?)*x"#, isRegularExpression: true))
        let matching = Task.detached {
            _ = CompiledRules([rule], timeZone: Self.utc).apply(to: item, at: 0)
        }
        try? await Task.sleep(for: .milliseconds(50))
        matching.cancel()
        await matching.value
    }

    @Test("Every match is replaced, with its own groups, also by a longer text")
    func severalMatches() {
        let rule = RenameRule.replaceText(
            .init(find: #"(\d)(\w)"#, replacement: "$2--$1", isRegularExpression: true))
        #expect(newNames(["1a é2b.txt"], [rule]) == ["a--1 éb--2.txt"])
    }

    @Test("Unchanged items are left out and do not count as problems, and no change at all disables Rename")
    func unchanged() throws {
        let none = try preview(["a", "b"], [.replaceText(.init(find: "z", replacement: "y"))])
        #expect(none.changedCount == 0 && none.problemCount == 0 && !none.canApply)
    }
}
