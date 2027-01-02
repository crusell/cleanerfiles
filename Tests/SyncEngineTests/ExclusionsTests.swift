import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import SyncEngine

@Suite(.tags(.unit), .timeLimit(.minutes(2)))
struct Unit_Sync_Exclusions {
    struct Row: Sendable, CustomTestStringConvertible {
        var pattern: String
        /// Paths below the root; the last name is the entry.
        var matches: [String]
        var misses: [String]
        var testDescription: String { String(reflecting: pattern) }

        init(_ pattern: String, matches: [String] = [], misses: [String] = []) {
            self.pattern = pattern
            self.matches = matches
            self.misses = misses
        }
    }

    private static func entry(_ name: FileName, isHidden: Bool = false) -> Entry {
        Entry(name: name, kind: .file, isHidden: isHidden, backendSpecific: [:])
    }

    private static func excludes(_ exclusions: Exclusions, _ path: String) -> Bool {
        let names = path.split(separator: "/").map { FileName(raw: Data($0.utf8)) }
        return exclusions.excludes(entry(names[names.count - 1]), in: Array(names.dropLast()))
    }

    private static func check(_ row: Row, _ exclusions: Exclusions) {
        for path in row.matches {
            #expect(excludes(exclusions, path), "\(String(reflecting: path)) is not excluded")
        }
        for path in row.misses {
            #expect(!excludes(exclusions, path), "\(String(reflecting: path)) is excluded")
        }
    }

    // MARK: - The two lists

    @Test func theDefaultList() {
        #expect(Exclusions.defaultPatterns == [".DS_Store", ".git", "node_modules", "*.tmp"])
    }

    @Test(arguments: [
        Row(".DS_Store", matches: [".DS_Store", "a/b/.DS_Store"], misses: ["DS_Store", ".DS_Store2", "a.DS_Store"]),
        Row(".git", matches: [".git", "a/.git"], misses: ["git", ".gitignore", "a.git"]),
        Row("node_modules", matches: ["node_modules", "a/node_modules"], misses: ["node_module", "my_node_modules"]),
        Row("*.tmp", matches: ["a.tmp", ".tmp", "d/e.f.tmp"], misses: ["a.tmp1", "atmp", "tmp"]),
    ])
    func defaultPatterns(row: Row) {
        #expect(Exclusions.defaultPatterns.contains(row.pattern))
        Self.check(row, Exclusions(patterns: [row.pattern], includeHidden: true))
        Self.check(row, Exclusions(patterns: Exclusions.defaultPatterns, includeHidden: true))
    }

    static let fixed = [
        Row(
            ".*.cfmpart", matches: [".a.cfmpart", "d/.a.b.cfmpart"], misses: ["a.cfmpart", ".a.cfmparts", ".cfmpart"]),
        Row(".*.cfmold", matches: [".a.cfmold", "d/.a.cfmold"], misses: ["a.cfmold", ".a.cfmolder", ".cfmold"]),
        Row(".cfm-*", matches: [".cfm-", ".cfm-123", "d/.cfm-x"], misses: ["cfm-123", ".cfm", ".cfmx"]),
        Row(".Trashes", matches: [".Trashes", "d/.Trashes"], misses: ["Trashes", ".Trash", ".Trashes2"]),
        Row(".Spotlight-V100", matches: [".Spotlight-V100"], misses: [".Spotlight-V10", "Spotlight-V100"]),
        Row(".fseventsd", matches: [".fseventsd"], misses: ["fseventsd", ".fseventsd.log"]),
        Row(".TemporaryItems", matches: [".TemporaryItems"], misses: ["TemporaryItems", ".TemporaryItem"]),
    ]

    @Test func theFixedList() {
        #expect(Exclusions.fixedPatterns == Self.fixed.map(\.pattern))
    }

    /// Without any pattern of the user.
    @Test(arguments: fixed)
    func fixedPatterns(row: Row) {
        Self.check(row, Exclusions(patterns: [], includeHidden: true))
    }

    // MARK: - Globs

    @Test(arguments: [
        // Case and Unicode form.
        Row("Read.Me", matches: ["read.me", "READ.ME"], misses: ["readme"]),
        Row("caf\u{E9}*", matches: ["cafe\u{301}", "CAFE\u{301}.txt", "CAF\u{C9}"], misses: ["cafe"]),
        Row("cafe\u{301}", matches: ["caf\u{E9}", "CAF\u{C9}"], misses: ["cafe"]),
        Row("?", matches: ["a", "\u{E9}", "e\u{301}", "\u{DF}", "👨‍👩‍👧"], misses: ["ab"]),
        Row("stra\u{DF}e", matches: ["STRA\u{1E9E}E"], misses: ["strae"]),
        // `*` and `?`.
        Row("a*", matches: ["a", "abc"], misses: ["ba"]),
        Row("a*b*c", matches: ["abc", "aXbYc", "abbcbc"], misses: ["acb", "abcd"]),
        Row("a?c", matches: ["abc", "a.c"], misses: ["ac", "abbc"]),
        Row("*", matches: ["a", ".hidden", "d/e"]),
        Row("**.o", matches: ["a.o"], misses: ["a.c"]),
        // Classes.
        Row("[abc].o", matches: ["a.o", "B.o"], misses: ["d.o", "ab.o", "[abc].o"]),
        Row("x[0-9]", matches: ["x0", "x9"], misses: ["xa", "x"]),
        Row("[A-C]*", matches: ["apple", "Cherry"], misses: ["date"]),
        Row("[a-cx-z]", matches: ["b", "y"], misses: ["d", "-"]),
        Row("[!a]", matches: ["b", "\u{E9}"], misses: ["a", "A"]),
        Row("[^0-9]", matches: ["a"], misses: ["5"]),
        Row("[]]", matches: ["]"], misses: ["a"]),
        Row("[a-]", matches: ["a", "-"], misses: ["b"]),
        Row("[-a]", matches: ["a", "-"], misses: ["b"]),
        Row("[z-a]", misses: ["a", "z", "m"]),
        Row("[\u{E9}]", matches: ["e\u{301}", "\u{C9}"], misses: ["e"]),
        // An unclosed `[` is itself.
        Row("a[b", matches: ["a[b", "A[B"], misses: ["ab"]),
        Row("[", matches: ["["], misses: ["a"]),
        Row("[]", matches: ["[]"], misses: ["]"]),
        Row("[!]", matches: ["[!]"], misses: ["a"]),
        Row("*[0-9", matches: ["x[0-9"], misses: ["x5"]),
        // Paths.
        Row("build/out", matches: ["build/out", "BUILD/Out"], misses: ["out", "a/build/out", "build/out/x", "build"]),
        Row("a/*", matches: ["a/b"], misses: ["a", "a/b/c", "x/b"]),
        Row("a*c", matches: ["abc", "d/abc"], misses: ["ab/c"]),
        Row("a/*c", matches: ["a/bc"], misses: ["a/b/c"]),
        Row("*/*.o", matches: ["d/a.o"], misses: ["a.o", "c/d/a.o"]),
        Row("caf\u{E9}/x", matches: ["CAFE\u{301}/x"], misses: ["cafe/x"]),
        Row("/foo", matches: ["foo"], misses: ["a/foo", "foo/a"]),
        Row("/a/b", matches: ["a/b"], misses: ["b", "x/a/b"]),
        Row("node_modules/", matches: ["node_modules", "a/node_modules"], misses: ["a"]),
        Row("node_modules//", matches: ["a/node_modules"]),
        Row("a/b/", matches: ["a/b"], misses: ["x/a/b"]),
        Row("/foo/", matches: ["foo"], misses: ["a/foo"]),
        // Spaces around a pattern.
        Row("  *.log \t", matches: ["a.log"], misses: ["a.log "]),
        Row(" foo/ ", matches: ["a/foo"]),
        Row("a b", matches: ["a b"], misses: ["ab"]),
    ])
    func globs(row: Row) {
        Self.check(row, Exclusions(patterns: [row.pattern], includeHidden: true))
    }

    @Test(arguments: ["", " ", "   ", "/", "//", " / ", "/ /"])
    func anEmptyPatternMatchesNothing(pattern: String) {
        let exclusions = Exclusions(patterns: [pattern], includeHidden: true)
        for path in ["a", " ", "a/b", " / "] {
            #expect(!Self.excludes(exclusions, path))
        }
    }

    /// A server may hold names in another encoding; they are matched by what the user sees.
    @Test func aNameThatIsNotUTF8() {
        let name = FileName(raw: Data([0x61, 0xFF, 0x2E, 0x74, 0x6D, 0x70]))
        func excludes(_ pattern: String) -> Bool {
            Exclusions(patterns: [pattern], includeHidden: true).excludes(Self.entry(name), in: [])
        }
        #expect(excludes("*.tmp"))
        #expect(excludes("a?.tmp"))
        #expect(excludes("a\u{FFFD}.tmp"))
        #expect(!excludes("a.tmp"))
    }

    // MARK: - Hidden entries

    @Test(arguments: [true, false])
    func includeHidden(included: Bool) {
        let exclusions = Exclusions(patterns: [], includeHidden: included)
        let name = FileName(raw: Data("a".utf8))
        #expect(exclusions.excludes(Self.entry(name, isHidden: true), in: []) == !included)
        #expect(!exclusions.excludes(Self.entry(name), in: []))
        // The flag decides, not the dot.
        #expect(!exclusions.excludes(Self.entry(FileName(raw: Data(".a".utf8))), in: []))
    }

    // MARK: - Folders on one side only

    private static let modes: [(SyncSpec.Mode, SyncSpec.Direction)] = [
        (.oneWay, .leftToRight), (.oneWay, .rightToLeft), (.twoWay, .leftToRight), (.mirror, .leftToRight),
        (.mirror, .rightToLeft),
    ]

    /// The contents of the only entry, with the folder on the left and then on the right. Mirror gives a folder on the
    /// destination that holds an excluded item no contents, so they are nil there.
    private static func contents(
        of children: [TreeNode], _ mode: SyncSpec.Mode, _ direction: SyncSpec.Direction, exclude: [String]
    ) async throws -> [SyncPlanEntry.Contents?] {
        let (full, empty) = (try await Side([folder("only", children)]), try await Side())
        var contents: [SyncPlanEntry.Contents?] = []
        for (left, right) in [(full, empty), (empty, full)] {
            let result = try await compare(left, right, mode, direction, exclude: exclude)
            contents.append(try #require(result.entries.first).contents)
        }
        return contents
    }

    @Test("What is excluded in a folder is counted apart, at every depth and in every mode", arguments: modes)
    func excludedInAFolder(mode: SyncSpec.Mode, direction: SyncSpec.Direction) async throws {
        let children = [
            file("a", size: 2, time(noon)),
            // Excluded files that are newer, next to the others and further down.
            file("b.tmp", size: 100, time(noon + 500)),
            folder(
                "deep",
                [
                    file("c", size: 3, time(noon + 60)), file(".DS_Store", time(noon + 600)),
                    // What is below it is not counted.
                    folder("node_modules", [file("d", time(noon + 700)), folder("e", [file("f")])]),
                    folder("deeper", [file("g", size: 4, time(noon + 30)), link("h.tmp", to: "g")]),
                ]),
        ]
        let expected = SyncPlanEntry.Contents(
            items: 5, bytes: 9, excluded: 4, newest: Self.listed(noon + 60))
        let found = try await Self.contents(of: children, mode, direction, exclude: Exclusions.defaultPatterns)
        let isKept = (mode == .mirror && direction == .rightToLeft, mode == .mirror && direction == .leftToRight)
        #expect(found == [isKept.0 ? nil : expected, isKept.1 ? nil : expected])

        // Without the patterns all of them count.
        let all = SyncPlanEntry.Contents(items: 12, bytes: 112, excluded: 0, newest: Self.listed(noon + 700))
        #expect(try await Self.contents(of: children, mode, direction, exclude: []) == [all, all])
    }

    /// As the tree in memory lists the time that `time` gives.
    private static func listed(_ seconds: Int64) -> Timestamp { time(seconds, .nanosecond) }

    @Test("The newest time is that of a file, and nil where no file has one", arguments: modes)
    func newestInAFolder(mode: SyncSpec.Mode, direction: SyncSpec.Direction) async throws {
        let withoutFiles = [folder("a", [link("b", to: "x")])]
        let found = try await Self.contents(of: withoutFiles, mode, direction, exclude: [])
        #expect(found == [SyncPlanEntry.Contents(items: 2), SyncPlanEntry.Contents(items: 2)])

        var left = try await Side([folder("only", [file("a"), file("b", time(noon - 5))])])
        left.listed = { _, entries in
            entries.map { $0.name.display == "a" ? $0.with(size: $0.size) : $0 }
        }
        let result = try await compare(left, try await Side(), mode, direction)
        #expect(
            result.entries.map(\.contents)
                == [SyncPlanEntry.Contents(items: 2, bytes: 2, newest: Self.listed(noon - 5))])
    }

    @Test("A folder in the way of a file has the same numbers")
    func folderOppositeFile() async throws {
        let aFolder = try await Side([folder("a", [file("x", size: 3), file(".DS_Store", time(noon + 1))])])
        let aFile = try await Side([file("a")])
        let expected = SyncPlanEntry.Contents(items: 1, bytes: 3, excluded: 1, newest: Self.listed(noon))
        for (left, right) in [(aFolder, aFile), (aFile, aFolder)] {
            for mode in [SyncSpec.Mode.oneWay, .twoWay, .mirror] {
                let result = try await compare(left, right, mode, exclude: Exclusions.defaultPatterns)
                #expect(result.entries.map(\.contents) == [expected])
            }
        }
    }

    /// The check before the execution counts with the same function, and looks at the folders that it is given.
    @Test func everyFolderIsVisitedOnce() async throws {
        let side = try await Side([
            folder("only", [file("x.tmp"), file("a"), folder(".git", [file("b")]), folder("c", [file("d")])])
        ])
        let compared = ComparedSide(
            fileSystem: side, location: Location(fileSystem: .connection(UUID()), path: .root))
        var visited: [String] = []
        let contents = try await folderContents(
            of: path("only").components,
            exclusions: Exclusions(patterns: Exclusions.defaultPatterns, includeHidden: true),
            list: { try await compared.list($0) },
            visit: { directory, entries in
                let names = entries.map(\.name.display).sorted().joined(separator: " ")
                visited.append(directory.map(\.display).joined(separator: "/") + ": " + names)
            })
        #expect(visited == ["only: a c", "only/c: d"])
        #expect(
            contents == SyncPlanEntry.Contents(items: 3, bytes: 2, excluded: 2, newest: Self.listed(noon)))
    }

    // MARK: - Speed

    @Test(.timeLimit(.minutes(1)))
    func manyStarsDoNotBacktrack() {
        let exclusions = Exclusions(patterns: ["*a*a*a*a*a*b"], includeHidden: true)
        let time = ContinuousClock().measure {
            #expect(!Self.excludes(exclusions, String(repeating: "a", count: 255)))
            #expect(!Self.excludes(exclusions, String(repeating: "\u{E4}a", count: 127)))
        }
        #expect(time < .seconds(1))
    }

    @Test func twoTreesOfAHundredThousandNames() {
        let exclusions = Exclusions(patterns: Exclusions.defaultPatterns + ["build/out"], includeHidden: false)
        let directory = [FileName(raw: Data("build".utf8))]
        let entries = (0..<200_000).map { index in
            let stem = index.isMultiple(of: 10) ? "r\u{E4}kning" : "document"
            return Self.entry(FileName(raw: Data("\(stem)-\(index).txt".utf8)))
        }
        var excluded = 0
        let time = ContinuousClock().measure {
            for entry in entries where exclusions.excludes(entry, in: directory) { excluded += 1 }
        }
        print("Unit_Sync_Exclusions: 200,000 names took \(time)")
        #expect(excluded == 0)
        #expect(time < .seconds(20))
    }
}
