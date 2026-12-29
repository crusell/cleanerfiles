import Foundation
import TestSupport
import Testing
import VFS

@testable import SCPBackend

// MARK: - The captured listings

/// Every listing in `Fixtures/shell-ls/`, without `.txt`. Its variant is the last part of the name.
private let corpus = [
    "chimera/dates.bsd", "chimera/dates.plain", "chimera/large.bsd", "chimera/large.plain", "chimera/names.bsd",
    "chimera/names.plain",
    "dropbear/dates.busybox", "dropbear/dates.plain", "dropbear/large.busybox", "dropbear/large.plain",
    "dropbear/names.busybox", "dropbear/names.recover",
    "gnu/dates.gnu", "gnu/large.gnu", "gnu/names-C.plain", "gnu/names-en_US.plain", "gnu/names-sv_SE.gnu",
    "gnu/names-sv_SE.plain", "gnu/names.gnu",
    "macos/dates.bsd", "macos/names.bsd",
    "openwrt/dates.busybox", "openwrt/dates.plain", "openwrt/large.busybox", "openwrt/large.plain",
    "openwrt/names.busybox", "openwrt/names.recover",
]

@Suite(.tags(.unit, .ssh))
struct Unit_SCP_ShellListing {
    @Test(arguments: corpus)
    func everyCapturedListing(_ file: String) throws {
        let folder = String(file.prefix { $0 != "/" })
        let isPlain = file.hasSuffix(".plain")
        let meta = try JSONDecoder().decode(Meta.self, from: Fixtures.data("shell-ls/\(folder)/meta.json"))
        let now = Date(timeIntervalSince1970: TimeInterval(meta.capturedAt))
        let text = try Fixtures.data("shell-ls/\(file).txt")
        var expected = try seeded(file, owner: String(meta.uid))

        // The records alone: each entry that the second pass is for, and no other.
        if file.hasSuffix(".recover") {
            var pass = RecoveryPass(held: [], format: .init(.busybox, now: now), lines: .init(limit: 1000))
            try pass.parse(text)
            let result = pass.finish(succeeded: true)
            expected.removeAll { row in
                row.kind != .symlink && row.name.allSatisfy { (0x20...0x7E).contains($0) && $0 != UInt8(ascii: "?") }
            }
            expectSame(result.entries, expected)
            #expect(result.unsafeNames == 0)
            #expect(!result.isIncomplete)
            return
        }

        let variant = try #require(ListingVariant(rawValue: String(file.split(separator: ".")[1])))
        var parser = ShellListingParser(variant, now: now)
        var entries = try parser.parse(text)
        let end = try parser.finish()
        entries += end.entries
        #expect((end.recovery != nil) == file.hasSuffix("names.busybox"))
        if var pass = end.recovery {
            try pass.parse(Fixtures.data("shell-ls/\(folder)/names.recover.txt"))
            let result = pass.finish(succeeded: true)
            #expect(result.unsafeNames == 0)
            #expect(!result.isIncomplete)
            entries += result.entries
        }
        #expect(entries.allSatisfy { $0.backendSpecific.isEmpty })
        #expect(entries.allSatisfy { $0.isHidden == ($0.name.raw.first == UInt8(ascii: ".")) })
        #expect(
            entries.allSatisfy { entry in
                entry.modified.map { isPlain ? [.minute, .day].contains($0.precision) : $0.precision == .second }
                    ?? false
            })

        if isPlain, file.contains("/names") {
            // The known limit of protocols.md section 5.5: a newline cuts a name, and what follows can be a line.
            expected.removeAll { $0.name.contains(UInt8(ascii: "\n")) }
            let names = Set(expected.map(\.name))
            let invented = entries.filter { !names.contains($0.name.raw) }.map(\.name.display)
            #expect(invented.sorted() == ["forged-B", "new", "tail", "z", "z", "z"])
            entries.removeAll { !names.contains($0.name.raw) }
            #expect(parser.unsafeNames == 1)  // the empty start of `\nfirst`
            #expect(parser.skippedLines == 5)
        } else {
            #expect(parser.unsafeNames == 0)
            #expect(parser.skippedLines == 0)
        }
        if file == "chimera/dates.plain", let index = expected.firstIndex(where: { $0.name == Data("plus60d".utf8) }) {
            // Another known limit: a BSD `ls` leaves the year out up to six months ahead.
            expected[index].seconds -= 365 * 86_400
        }
        expectSame(entries, expected)
    }

    /// A new file in a folder must be named in `corpus`.
    @Test func everyFileOfTheCorpusIsTested() throws {
        let root = try Fixtures.url("shell-ls").path
        var files: Set<String> = []
        // Finder leaves hidden files.
        for folder in try FileManager.default.contentsOfDirectory(atPath: root) where !folder.hasPrefix(".") {
            files.formUnion(
                try FileManager.default.contentsOfDirectory(atPath: "\(root)/\(folder)")
                    .filter { !$0.hasPrefix(".") }.map { "\(folder)/\($0)" })
        }
        let folders = Set(corpus.map { String($0.prefix { $0 != "/" }) })
        #expect(
            files
                == Set(corpus.map { "\($0).txt" }).union(
                    folders.flatMap { ["\($0)/expected.json", "\($0)/meta.json"] }))
    }

    // MARK: Fields

    @Test(
        arguments: [
            ("-rw-r--r--", .file, 0o644), ("-rwxrwxrwx+", .file, 0o777), ("----------.", .file, 0),
            ("drwxrwxrwt@", .directory, 0o1777), ("drwxrwx--T", .directory, 0o1770), ("-rwsr-sr-x", .file, 0o6755),
            ("-rwSr-Sr--", .file, 0o6644), ("prw-------", .other, 0o600), ("srwxr-xr-x", .other, 0o755),
            ("Drwxr-xr-x", .other, 0o755),
        ] as [(String, Entry.Kind, UInt16)])
    func modes(_ text: String, _ kind: Entry.Kind, _ mode: UInt16) throws {
        for variant in ListingVariant.allCases {
            let entry = try one(variant, line(variant, "a", mode: text, owner: "-2", group: "4294967294"))
            #expect(entry.kind == kind)
            #expect(entry.permissions == POSIXPermissions(mode: mode, owner: "-2", group: "4294967294"))
            #expect(entry.size == (kind == .directory ? nil : 5))
        }
    }

    @Test(arguments: [
        "-rw-r--r-", "-rw-r--r--++", "-rw-r--r--x", "-rx-r--r--", "-rw-r--r-s", "-rwtr--r--", "?rw-r--r--", "rw-r--r--",
    ])
    func brokenModesAreSkipped(_ mode: String) throws {
        for variant in ListingVariant.allCases {
            #expect(try isSkipped(variant, line(variant, "a", mode: mode)))
        }
    }

    @Test(arguments: ["259, 1", "  1,    3", "1,3", "0x10301", "0x3000002", "0xFFFFffffFFFFffff", "0"])
    func devicesHaveNoSize(_ number: String) throws {
        for variant in ListingVariant.allCases {
            for type in ["b", "c"] {
                let entry = try one(variant, line(variant, "a b", mode: "\(type)rw-rw-rw-", size: number))
                #expect(entry.kind == .other)
                #expect(entry.size == nil)
                #expect(entry.name.raw == Data("a b".utf8))
                #expect(entry.modified != nil)
            }
        }
    }

    @Test(arguments: ["1,", ",1", "1, x", "0x", "0xg", "5", "0x10000000000000000", "1, 18446744073709551616"])
    func brokenDeviceNumbersAreSkipped(_ number: String) throws {
        for variant in ListingVariant.allCases {
            #expect(try isSkipped(variant, line(variant, "a", mode: "crw-rw-rw-", size: number)))
        }
    }

    @Test func aNumberThatOverflowsIsSkipped() throws {
        let most = "18446744073709551615"
        let tooMuch = "18446744073709551616"
        for variant in ListingVariant.allCases {
            #expect(try one(variant, line(variant, "a", links: most, size: most)).size == .max)
            for broken in [tooMuch, "-1", "+1", "0x1", "1,1", "x"] {
                #expect(try isSkipped(variant, line(variant, "a", size: broken)))
                #expect(try isSkipped(variant, line(variant, "a", links: broken)))
            }
            #expect(try isSkipped(variant, line(variant, "a", owner: "root")))
            #expect(try isSkipped(variant, line(variant, "a", group: "-")))
        }
    }

    // MARK: Names and links

    @Test func escapesOfGNU() throws {
        for (quoted, name) in [
            (#""\a\b\f\n\r\t\v\\\"""#, "\u{7}\u{8}\u{C}\n\r\t\u{B}\\\""), (#""\1""#, "\u{1}"),
            (#""\101\60x\0618""#, "A0x18"),
            (#"" -> ""#, " -> "), (#""a?b""#, "a?b"),
        ] {
            #expect(try one(.gnu, line(.gnu, quoted: quoted)).name.raw == Data(name.utf8))
        }
        #expect(try one(.gnu, line(.gnu, quoted: #""\377""#)).name.raw == Data([0xFF]))
        for broken in [
            #""\x""#, #""\8""#, #""\400""#, #""a"#, #"a"#, #""a\""#, #""a" "#, #""a"b"#, #""a" -> "b""#, #" "a""#, "",
        ] {
            #expect(try isSkipped(.gnu, line(.gnu, quoted: broken)), "\(broken)")
        }
    }

    @Test func escapesOfBSD() throws {
        #expect(try one(.bsd, line(.bsd, quoted: #"\134\377 "\012"#)).name.raw == Data([0x5C, 0xFF, 0x20, 0x22, 0x0A]))
        for broken in [#"a\"#, #"a\1"#, #"a\01"#, #"a\018"#, #"a\400"#, #"a\n"#, #"a\\"#] {
            #expect(try isSkipped(.bsd, line(.bsd, quoted: broken)), "\(broken)")
        }
    }

    @Test func aBackslashIsPartOfARawName() throws {
        for variant in [ListingVariant.busybox, .plain] {
            #expect(try one(variant, line(variant, quoted: #"a\n\101""#)).name.raw == Data(#"a\n\101""#.utf8))
        }
    }

    @Test(
        arguments: [
            // The size, what stands behind the date, the name and the target.
            ("6", "l -> m -> t -> u", "l -> m", "t -> u"),
            ("1", "l -> m -> t -> u", "l -> m -> t", "u"),
            ("0", "self -> a -> b", "self", "a -> b"),  // in /proc
            ("9", "self -> a -> b", "self", "a -> b"),
            ("18446744073709551615", "l -> t", "l", "t"),
            ("0", "l -> ", "l", nil),
            ("1", " ->  -> t", " -> ", "t"),
        ] as [(String, String, String, String?)])
    func theSizeOfALinkFindsItsTarget(_ size: String, _ text: String, _ name: String, _ target: String?) throws {
        for variant in [ListingVariant.bsd, .busybox, .plain] {
            let entry = try one(variant, line(variant, quoted: text, mode: "lrwxrwxrwx", size: size))
            #expect(entry.kind == .symlink)
            #expect(entry.name.raw == Data(name.utf8))
            #expect(entry.symlinkTarget == target)
            #expect(entry.size == UInt64(size))
        }
    }

    /// The size counts the bytes themselves, not their escapes.
    @Test func escapedLinksAreDecodedBeforeTheyAreSplit() throws {
        let link = line(.bsd, quoted: #"a -> \303\251 -> \303\251"#, mode: "lrwxrwxrwx", size: "2")
        #expect(try one(.bsd, link).name.raw == Data("a -> é".utf8))
        #expect(try one(.bsd, link).symlinkTarget == "é")
    }

    @Test func linksOfGNUEndTheirNameWithAQuotationMark() throws {
        func link(_ text: String) -> String { line(.gnu, quoted: text, mode: "lrwxrwxrwx", size: "0") }
        let entry = try one(.gnu, link(#""a\" -> \"b" -> "c\" -> \377""#))
        #expect(entry.name.raw == Data(#"a" -> "b"#.utf8))
        #expect(entry.symlinkTarget == "c\" -> \u{FFFD}")
        #expect(try one(.gnu, link(#""a" -> """#)).symlinkTarget == nil)
        for broken in [#""a""#, #""a" -> "#, #""a" -> b"#, #""a" -> "b"#, #""a" -> "b"c"#, #""a"->"b""#] {
            #expect(try isSkipped(.gnu, link(broken)), "\(broken)")
        }
    }

    @Test func aLinkWithoutATargetIsSkipped() throws {
        for variant in ListingVariant.allCases {
            #expect(try isSkipped(variant, line(variant, "a", mode: "lrwxrwxrwx")))
        }
    }

    // MARK: Dates

    @Test(
        arguments: [
            (.gnu, "0", 0), (.gnu, "-2592000", -2_592_000), (.bsd, "-1", -1),
            (.gnu, "253402300799", 253_402_300_799), (.gnu, "253402300800", nil),
            (.gnu, "-62135596800", -62_135_596_800), (.gnu, "-62135596801", nil),
            (.gnu, "99999999999999999999", nil), (.bsd, "-99999999999999999999", nil),
            (.busybox, "2024-02-29 12:34:56 +0000", 1_709_210_096),
            (.busybox, "2024-02-29 14:04:56 +0130", 1_709_210_096),
            (.busybox, "2024-02-29 02:34:56 -1000", 1_709_210_096),
            (.busybox, "1969-12-31 23:59:59 +0000", -1), (.busybox, "2000-02-29 00:00:00 +0000", 951_782_400),
            (.busybox, "2023-02-29 12:00:00 +0000", nil), (.busybox, "2100-02-29 12:00:00 +0000", nil),
            (.busybox, "2023-13-01 12:00:00 +0000", nil), (.busybox, "2023-00-01 12:00:00 +0000", nil),
            (.busybox, "2023-04-31 12:00:00 +0000", nil), (.busybox, "2023-04-00 12:00:00 +0000", nil),
            (.busybox, "2023-04-01 24:00:00 +0000", nil), (.busybox, "2023-04-01 12:60:00 +0000", nil),
            (.busybox, "2023-04-01 12:00:60 +0000", nil), (.busybox, "2023-04-01 12:00:00 +0060", nil),
            (.busybox, "0001-01-01 00:00:00 +0000", -62_135_596_800), (.busybox, "0000-01-01 00:00:00 +0000", nil),
            (.busybox, "0001-01-01 00:00:00 +0100", nil), (.busybox, "9999-12-31 23:59:59 -0100", nil),
            (.busybox, "10000-01-01 00:00:00 +0000", nil), (.busybox, "+10000-01-01 00:00:00 +0000", nil),
            (.busybox, "99999999999999999999-01-01 00:00:00 +0000", nil),
        ] as [(ListingVariant, String, Int64?)])
    func datesToTheSecond(_ variant: ListingVariant, _ date: String, _ seconds: Int64?) throws {
        let entry = try one(variant, line(variant, "a", date: date))
        #expect(
            entry.modified
                == seconds.map { Timestamp(seconds: $0, nanoseconds: 0, precision: .second, zoneKnown: true) })
        #expect(entry.size == 5)
    }

    @Test(
        arguments: [
            ("2026-12-28 12:00:00", "Dec 28 12:00", "2026-12-28 12:00:00", .minute),
            ("2026-12-28 12:00:00", "dec 29 12:00", "2026-12-29 12:00:00", .minute),  // one day ahead
            ("2026-12-28 11:59:59", "DEC 29 12:00", "2025-12-29 12:00:00", .minute),  // and one second more
            ("2026-12-28 12:00:00", "Jan  1 00:00", "2026-01-01 00:00:00", .minute),
            ("2026-12-31 12:00:00", "Jan  1 06:00", "2027-01-01 06:00:00", .minute),
            ("2027-01-01 02:00:00", "Dec 31 23:00", "2026-12-31 23:00:00", .minute),
            ("2027-12-28 12:00:00", "Feb 29 12:00", "2024-02-29 12:00:00", .minute),
            ("2103-12-28 12:00:00", "Feb 29 12:00", "2096-02-29 12:00:00", .minute),
            ("2024-02-28 12:00:00", "Feb 29 12:00", "2024-02-29 12:00:00", .minute),
            ("2026-12-28 12:00:00", "Feb 30 12:00", nil, .minute),
            ("2026-12-28 12:00:00", "Feb  0 12:00", nil, .minute),
            ("2026-12-28 12:00:00", "Feb 20 24:00", nil, .minute),
            ("2026-12-28 12:00:00", "Feb 20 12:60", nil, .minute),
            ("2026-12-28 12:00:00", "Feb 29  2024", "2024-02-29 00:00:00", .day),
            ("2026-12-28 12:00:00", "Dec  2  1969", "1969-12-02 00:00:00", .day),
            ("2026-12-28 12:00:00", "Jan  1  2100", "2100-01-01 00:00:00", .day),
            ("2026-12-28 12:00:00", "Feb 29  2023", nil, .day), ("2026-12-28 12:00:00", "Jan  1  0000", nil, .day),
            ("2026-12-28 12:00:00", "Jan  1 10000", nil, .day),
        ] as [(String, String, String?, Timestamp.Precision)])
    func plainDates(_ now: String, _ date: String, _ meant: String?, _ precision: Timestamp.Precision) throws {
        let entry = try one(.plain, line(.plain, "a", date: date), now: utc(now))
        #expect(
            entry.modified
                == meant.map {
                    Timestamp(
                        seconds: Int64(utc($0).timeIntervalSince1970), nanoseconds: 0, precision: precision,
                        zoneKnown: true)
                })
    }

    @Test(arguments: [
        (ListingVariant.gnu, ["+5", "-", "1.5", "0x5", "Nov 14  2023", "2023-11-14 22:13:20 +0000"]),
        (.bsd, ["+5", "-", "1.5", "0x5", "Nov 14  2023"]),
        (
            .busybox,
            [
                "1700000000", "2023-11-14 22:13 +0000", "2023-11-14 22:13:20", "23-11-14 22:13:20 +0000",
                "2023-1-14 22:13:20 +0000", "2023-11-14-1 22:13:20 +0000", "2023-11-14 22:13:20 0000",
                "2023-11-14 22:13:20 +000", "2023-11-14 22:13:20 UTC", "2023/11/14 22:13:20 +0000",
            ]
        ),
        (
            .plain,
            [
                "1700000000", "14 Nov  2023", "Foo 14 10:00", "Nove 14 10:00", "Nov 14 10:0", "Nov 14 1:00",
                "Nov 123 10:00", "Nov 14   202", "Nov xx 10:00", "Nov 14 10:00:00",
            ]
        ),
    ])
    func dateFieldsOfAnotherFormAreSkipped(_ variant: ListingVariant, _ dates: [String]) throws {
        for date in dates {
            #expect(try isSkipped(variant, line(variant, "a", date: date)), "\(date)")
        }
    }

    // MARK: Whole listings

    /// What GNU `ls` prints for a folder that may be read but not entered.
    @Test func aFolderWithoutXIsNoListing() throws {
        let broken = #"-????????? ? ? ? ?            ? "a""# + "\n"
        var parser = ShellListingParser(.gnu, now: now)
        #expect(try parser.parse(Data(("total 0\nd????????? ? ? ? ? ? \".\"\n" + broken).utf8)).isEmpty)
        #expect(parser.skippedLines == 2)
        #expect(throwsViolation { _ = try parser.finish() })
    }

    @Test func theTotalIsDroppedAsTheFirstLineOnly() throws {
        for variant in ListingVariant.allCases {
            let good = line(variant, "a") + "\n"
            var result = try list(variant, "total 12\n" + good)
            #expect(result.skipped == 0)
            result = try list(variant, good + "total 12\n" + good)
            #expect(result.skipped == 1)
            #expect(result.entries.count == 2)
            for broken in ["total\n", "total x\n", "total 1 2\n", "Total 1\n"] {
                #expect(try list(variant, broken + good).skipped == 1)
            }
        }
    }

    @Test func emptyAndCutLinesAreSkipped() throws {
        for variant in ListingVariant.allCases {
            let good = line(variant, "a") + "\n"
            #expect(try list(variant, good + "\n").skipped == 1)
            let cut = try list(variant, good + line(variant, "b"))
            #expect(cut.skipped == 1)
            #expect(cut.entries.map(\.name.display) == ["a"])
            #expect(try list(variant, "").entries.isEmpty)
        }
    }

    @Test func aListingSplitAtAnyByteIsTheSame() throws {
        for variant in ListingVariant.allCases {
            let bytes = Data(
                """
                total 3
                \(line(variant, ".", mode: "drwxr-xr-x"))
                \(line(variant, "a b"))
                nonsense
                \(line(variant, "a/b"))
                \(line(variant, "..."))
                \(line(variant, "cut"))
                """.utf8)
            for split in 0...bytes.count {
                var parser = ShellListingParser(variant, now: now)
                var entries = try parser.parse(bytes[..<split])
                entries += try parser.parse(bytes[split...])
                let end = try parser.finish()
                #expect((entries + end.entries).map(\.name.display) == ["a b", "..."])
                #expect(end.recovery == nil)
                #expect(parser.skippedLines == 2)
                #expect(parser.unsafeNames == 1)
            }
        }
    }

    @Test func halfOfTheLinesMayFail() throws {
        for variant in ListingVariant.allCases {
            let good = line(variant, "a") + "\n"
            #expect(try list(variant, good + "nonsense\n").skipped == 1)
            #expect(throwsViolation { _ = try list(variant, good + "nonsense\nnonsense\n") })
            #expect(throwsViolation { _ = try list(variant, good + "nonsense\nnonsense") })
            // Lines that are no entries count as read.
            let folder = line(variant, ".", mode: "drwxr-xr-x") + "\n"
            #expect(try list(variant, "total 0\n" + folder + "\n\n").skipped == 2)
        }
    }

    @Test func aListingWithTooManyLinesFails() throws {
        for variant in ListingVariant.allCases {
            for next in [
                line(variant, "a"), line(variant, "a?"), line(variant, "a/b"), line(variant, ".", mode: "drwxr-xr-x"),
                "total 1", "nonsense", "",
            ] {
                let text = Data((next + "\n").utf8)
                var parser = ShellListingParser(variant, now: now, limit: 3)
                _ = try parser.parse(text + text + text)
                #expect(throwsViolation { _ = try parser.parse(text) })
                #expect(throwsViolation { _ = try parser.finish() })
            }
        }
    }

    @Test func aLineOf32KiBIsTheLongest() throws {
        for variant in ListingVariant.allCases {
            let name = String(repeating: "x", count: 32 * 1024 - line(variant, "").utf8.count)
            #expect(try one(variant, line(variant, name)).name.display == name)
            for end in ["\n", ""] {
                var parser = ShellListingParser(variant, now: now)
                #expect(throwsViolation { _ = try parser.parse(Data((line(variant, name + "x") + end).utf8)) })
            }
        }
    }

    // MARK: The second pass

    @Test func aFolderWithoutQuestionMarksNeedsNoSecondPass() throws {
        let link = line(.busybox, quoted: "l -> t", mode: "lrwxrwxrwx", size: "1")
        let result = try list(.busybox, "\(link)\n\(line(.busybox, "é"))\n\(line(.busybox, "a"))\n")
        #expect(result.recovery == nil)
        #expect(Set(result.entries.map(\.name.display)) == ["l", "é", "a"])
        // One question mark, and the second pass repeats the certain ones too.
        for more in [line(.busybox, "?"), line(.busybox, quoted: "x -> ?", mode: "lrwxrwxrwx", size: "1")] {
            let result = try list(.busybox, "\(link)\n\(line(.busybox, "é"))\n\(line(.busybox, "a"))\n\(more)\n")
            #expect(result.entries.map(\.name.display) == ["a"])
            #expect(result.recovery?.finish(succeeded: true).entries.count == 3)
        }
        // The other variants say what they mean.
        #expect(try list(.plain, line(.plain, "a?") + "\n").entries.count == 1)
    }

    @Test func aRecordReplacesItsEntryAndIsRead() throws {
        var pass = try recovery(["a?b", "a?b", "?"], links: [("l", "t?")])
        try pass.parse(
            record("a\tb", as: "a?b", size: "7") + record("a?b", as: "a?b") + record("new", as: "new")
                + linkRecord("l", as: "l -> t?", target: "té", size: "3"))
        let result = pass.finish(succeeded: true)
        let entries = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.name.raw, $0) })
        #expect(Set(entries.keys) == Set(["a\tb", "a?b", "?", "new", "l"].map { Data($0.utf8) }))
        #expect(entries[Data("a\tb".utf8)]?.size == 7)
        #expect(entries[Data("a\tb".utf8)]?.permissions?.owner == "0")
        #expect(entries[Data("l".utf8)]?.symlinkTarget == "té")
        // `a?b` is its real name. Nothing is known about `?`.
        #expect(result.entries.filter { !$0.backendSpecific.isEmpty }.map(\.name.display) == ["?"])
        #expect(entries[Data("?".utf8)]?.backendSpecific == RecoveryPass.uncertainMark)
        #expect(result.isIncomplete)
        #expect(result.unsafeNames == 0)
    }

    @Test(
        arguments: [
            // The size, what the target prints, and the target.
            ("3", "a\nb\n", "a\nb"), ("0", "/proc/1\n", "/proc/1"), ("12", "\n", nil), ("1", "abc\n", "abc"),
            ("18446744073709551615", "abc\n", "abc"), ("40000", "abc\n", "abc"),
        ] as [(String, String, String?)])
    func theTargetInARecord(_ size: String, _ printed: String, _ target: String?) throws {
        let start = Data("l\n/".utf8) + Data(line(.busybox, quoted: "l? -> x", mode: "lrwxrwxrwx", size: size).utf8)
        for after in [Data(), record("z\n", as: "z?")] {
            let bytes = start + Data(("\n" + printed).utf8) + after
            for split in 0...bytes.count {
                var pass = try recovery(["z?"], links: [("l?", "x")])
                try pass.parse(bytes[..<split])
                try pass.parse(bytes[split...])
                let result = pass.finish(succeeded: true)
                #expect(result.entries.first { $0.name.raw == Data("l\n".utf8) }?.symlinkTarget == target)
                #expect(result.entries.count == 2)
                #expect(result.isIncomplete == after.isEmpty)
            }
        }
    }

    @Test func theSecondPassHasTheLimitsOfTheFirst() throws {
        // Two lines, and then one record.
        for next in [record("a\n", as: "a?"), record("..", as: "a?"), Data("non/sense\n".utf8)] {
            var pass = try recovery(["a?", "b"], limit: 3)
            try pass.parse(next)
            #expect(throwsViolation { try pass.parse(next) })
        }

        let start = Data("a\n/".utf8) + Data(line(.busybox, quoted: "a? -> b", mode: "lrwxrwxrwx", size: "0").utf8)
        let longest = start + Data(("\n" + String(repeating: "x", count: 32 * 1024 - start.count - 1)).utf8)
        #expect(longest.count == 32 * 1024)
        var pass = try recovery([], links: [("a?", "b")])
        try pass.parse(longest)
        try pass.parse(Data("\n".utf8))
        #expect(!pass.finish(succeeded: true).isIncomplete)
        for tooLong in [
            longest + Data("x".utf8), longest + Data("x\n".utf8), Data(repeating: 0x78, count: 32 * 1024 + 1),
            // Also after a record that does not parse.
            Data("non/sense\n".utf8) + Data(repeating: 0x78, count: 32 * 1024 + 1),
        ] {
            var pass = try recovery(["a?"])
            #expect(throwsViolation { try pass.parse(tooLong) })
        }
    }

    // MARK: Hostile input

    /// A server can send a long record byte by byte. Reading it again from its start for each
    /// byte takes over a minute here.
    @Test(.timeLimit(.minutes(1))) func aRecordInTinyPiecesIsNotReadAgainForEach() throws {
        let names = (0..<4).map { "\($0)" + String(repeating: "\n", count: 32_000) }
        var pass = try recovery(["a?"])
        for name in names {
            for byte in record(name, as: "a?") { try pass.parse(Data([byte])) }
        }
        let result = pass.finish(succeeded: true)
        #expect(result.entries.map(\.name.raw) == names.map { Data($0.utf8) })
        #expect(!result.isIncomplete)
    }

    /// 100,000 changes to the lines and records of the corpus, from a fixed seed.
    @Test func noChangeToTheCorpusCrashesTheParser() throws {
        var generator = SeededGenerator(seed: 0x4D37_5430_38)
        var samples: [(variant: ListingVariant?, bytes: [UInt8])] = []
        for file in corpus {
            let text = Array(try Fixtures.data("shell-ls/\(file).txt"))
            let variant = ListingVariant(rawValue: String(file.split(separator: ".")[1]))
            samples +=
                variant == nil
                ? records(text).map { (nil, $0) }
                : text.split(separator: UInt8(ascii: "\n")).map { (variant, Array($0) + [0x0A]) }
        }
        let parsers = Dictionary(
            uniqueKeysWithValues: ListingVariant.allCases.map { ($0, ShellListingParser($0, now: now)) })
        let pass = try recovery(["?first", "caf??"], links: [("link", "t?")])
        for round in 0..<100_000 {
            let sample = samples[round % samples.count]
            var bytes = sample.bytes
            for _ in 0...Int.random(in: 0...3, using: &generator) where !bytes.isEmpty {
                let index = Int.random(in: 0..<bytes.count, using: &generator)
                switch Int.random(in: 0...4, using: &generator) {
                case 0: bytes[index] = UInt8.random(in: 0...255, using: &generator)
                case 1: bytes.remove(at: index)
                case 2: bytes.insert(contentsOf: Array("99999999999999999999 ".utf8).suffix(index), at: index)
                case 3: bytes.insert(#"\/"?, -"#.utf8.randomElement(using: &generator) ?? 0, at: index)
                default: bytes.removeSubrange(index...)
                }
            }
            var entries: [Entry]
            if let variant = sample.variant, var parser = parsers[variant] {
                entries = try parser.parse(Data(bytes))
                if let end = try? parser.finish() {
                    entries += end.entries + (end.recovery?.finish(succeeded: false).entries ?? [])
                }
            } else {
                var pass = pass
                try pass.parse(Data(bytes))
                entries = pass.finish(succeeded: true).entries
                try #require(entries.count >= 3)
            }
            for entry in entries { _ = try VFSPath.root.appending(entry.name) }
        }
    }
}

// MARK: - Security

@Suite(.tags(.unit, .security))
struct Unit_Security_ListingTraversal {
    @Test(arguments: [
        (
            ListingVariant.gnu,
            [
                #""""#, #""a/b""#, #""/etc/passwd""#, #""../x""#, #""\057etc""#, #""a\57b""#, #""a\000b""#, #""\0""#,
                #"".""#, #""..""#, #""\056\056""#,
            ]
        ),
        (.bsd, ["", "a/b", "/etc/passwd", "../x", #"\057etc"#, #"a\000b"#, ".", "..", #"\056\056"#]),
        (.busybox, ["", "a/b", "/etc/passwd", "../x", "a\0b", ".", ".."]),
        (.plain, ["", "a/b", "/etc/passwd", "../x", "a\0b", ".", ".."]),
    ])
    func unsafeNamesAreDroppedAndCounted(_ variant: ListingVariant, _ names: [String]) throws {
        let arrow = variant == .gnu ? #" -> "t""# : " -> t"
        let lines =
            [line(variant, "good")]
            + names.map { line(variant, quoted: $0) }
            + names.map { line(variant, quoted: $0 + arrow, mode: "lrwxrwxrwx", size: "1") }
            // The usual start of a listing, and not worth a warning.
            + [".", ".."].map { line(variant, $0, mode: "drwxr-xr-x") }
            + [line(variant, "a/b", mode: "drwxr-xr-x"), line(variant, "...")]
        let result = try list(variant, lines.joined(separator: "\n") + "\n")
        #expect(result.entries.map(\.name.display) == ["good", "..."])
        #expect(result.recovery == nil)
        #expect(result.unsafe == 2 * names.count + 1)
        #expect(result.skipped == 0)
    }

    @Test func theTargetOfALinkIsNotChecked() throws {
        for variant in ListingVariant.allCases {
            let text = variant == .gnu ? #""l" -> "../../etc""# : "l -> ../../etc"
            let entry = try one(variant, line(variant, quoted: text, mode: "lrwxrwxrwx", size: "9"))
            #expect(entry.symlinkTarget == "../../etc")
        }
    }

    @Test(arguments: [
        (ListingVariant.gnu, #""z\n-rw-r--r-- 1 0 0 5 1700000000 \"forged\"""#, #"1700000000 "forged""#),
        (.bsd, #"z\012-rw-r--r-- 1 0 0 5 1700000000 forged"#, "1700000000 forged"),
        (
            .busybox, "z?-rw-r--r-- 1 0 0 5 2023-11-14 22:13:20 +0000 forged", "2023-11-14 22:13:20 +0000 forged"
        ),
    ])
    func aNameWithANewlineIsOneEntry(_ variant: ListingVariant, _ listed: String, _ forged: String) throws {
        let name = Data("z\n-rw-r--r-- 1 0 0 5 \(forged)".utf8)
        var result = try list(variant, line(variant, quoted: listed) + "\n")
        if var pass = result.recovery {
            #expect(result.entries.isEmpty)
            try pass.parse(name + Data("/\(line(variant, quoted: listed))\n".utf8))
            let end = pass.finish(succeeded: true)
            #expect(!end.isIncomplete)
            result.entries = end.entries
        }
        #expect(result.entries.map(\.name.raw) == [name])
        #expect(result.entries.map(\.backendSpecific) == [[:]])
        #expect(result.skipped == 0)
        #expect(result.unsafe == 0)
    }

    @Test(arguments: [true, false])
    func unsafeRecordsAreCountedAndLoseNothing(succeeded: Bool) throws {
        var pass = try recovery(["a?", "b?", "c?d", "e?"], links: [("link", "t"), ("other", "t")])
        try pass.parse(
            record("", as: "a?") + record(".", as: "b?") + record("c\0d", as: "c?d") + record("e\n", as: "e?")
                + linkRecord("..", as: "link -> t", target: "t", size: "1")
                + record("..", as: "nothing like it"))
        let result = pass.finish(succeeded: succeeded)
        #expect(result.unsafeNames == 5)
        #expect(result.isIncomplete)
        let e = succeeded ? "e\n" : "e?"
        #expect(Set(result.entries.map(\.name.display)) == ["a?", "b?", "c?d", e, "link", "other"])
        #expect(result.entries.count == 6)
        #expect(
            Set(result.entries.filter { $0.backendSpecific == RecoveryPass.uncertainMark }.map(\.name.display))
                == Set(["a?", "b?", "c?d", "link"] + (succeeded ? [] : ["e?"])))
    }

    /// The name of one record is unsafe and that of its twin is not: neither takes the place of the other.
    @Test func anUnsafeRecordDoesNotGiveItsEntryAway() throws {
        var pass = try recovery(["?"])
        try pass.parse(record("\0", as: "?") + record("\t", as: "?"))
        let result = pass.finish(succeeded: true)
        #expect(result.entries.map(\.name.display).sorted() == ["\t", "?"])
        #expect(result.unsafeNames == 1)
        #expect(result.isIncomplete)
    }

    @Test func aFailedPassLosesNoEntry() throws {
        let first = record("a\n", as: "a?")
        let second = linkRecord("l", as: "l -> t?", target: "tx", size: "2")
        let whole = first + second
        var failures: [(Data, Bool)] = [
            (whole, false), (Data(), false),
            (first + Data("b/".utf8), true),  // gone before `ls` ran, as the last one
            (Data("b/".utf8) + whole, true),  // or as any other
            (whole + Data("sh: syntax error\n".utf8), true), (whole + Data("a/b\n".utf8), true),
            (whole + Data("\n".utf8), true), (whole + Data("x/\n".utf8), true),
            (Data([0xFF, 0x2F, 0, 0x0A]) + whole, true),
        ]
        for cut in 1..<whole.count {
            failures.append((whole[..<cut], false))
            if cut != first.count { failures.append((whole[..<cut], true)) }
        }
        for (output, succeeded) in failures {
            var pass = try recovery(["a?"], links: [("l", "t?"), ("certain", "t")])
            try pass.parse(output)
            let result = pass.finish(succeeded: succeeded)
            #expect(result.entries.map(\.name.display) == ["a?", "l", "certain"])
            #expect(result.entries.map(\.symlinkTarget) == [nil, "t?", "t"])
            let mark = RecoveryPass.uncertainMark
            #expect(result.entries.map(\.backendSpecific) == [mark, mark, [:]])
            #expect(result.isIncomplete)
            #expect(result.unsafeNames == 0)
        }
        // Without a failure the same records replace both.
        var pass = try recovery(["a?"], links: [("l", "t?"), ("certain", "t")])
        try pass.parse(whole)
        let result = pass.finish(succeeded: true)
        #expect(Set(result.entries.map(\.name.display)) == ["a\n", "l", "certain"])
        #expect(!result.isIncomplete)
    }
}

// MARK: - Helpers

private let now = utc("2026-12-28 12:00:00")

/// `text` is `yyyy-MM-dd HH:mm:ss`. It is a constant of a test, so it always parses.
private func utc(_ text: String) -> Date {
    try! Date(text.replacing(" ", with: "T") + "Z", strategy: .iso8601)
}

/// One line without its newline. `quoted` is the name as this variant prints it, with the target of a link.
private func line(
    _ variant: ListingVariant, quoted name: String, mode: String = "-rw-r--r--", links: String = "1",
    owner: String = "0", group: String = "0", size: String = "5", date: String? = nil
) -> String {
    let usual =
        switch variant {
        case .gnu, .bsd: "1700000000"
        case .busybox: "2023-11-14 22:13:20 +0000"
        case .plain: "Nov 14  2023"
        }
    return "\(mode) \(links) \(owner) \(group) \(size) \(date ?? usual) \(name)"
}

/// `name` needs no escape.
private func line(
    _ variant: ListingVariant, _ name: String, mode: String = "-rw-r--r--", links: String = "1", owner: String = "0",
    group: String = "0", size: String = "5", date: String? = nil
) -> String {
    line(
        variant, quoted: variant == .gnu ? "\"\(name)\"" : name, mode: mode, links: links, owner: owner, group: group,
        size: size, date: date)
}

private struct Listing {
    var entries: [Entry]
    var recovery: RecoveryPass?
    var skipped: Int
    var unsafe: Int
}

private func list(_ variant: ListingVariant, _ text: String, now: Date = now, limit: Int = 1000) throws -> Listing {
    var parser = ShellListingParser(variant, now: now, limit: limit)
    let entries = try parser.parse(Data(text.utf8))
    let end = try parser.finish()
    return Listing(
        entries: entries + end.entries, recovery: end.recovery, skipped: parser.skippedLines,
        unsafe: parser.unsafeNames)
}

/// The only entry in `line`, also if a second pass would be needed for it.
private func one(_ variant: ListingVariant, _ line: String, now: Date = now) throws -> Entry {
    let result = try list(variant, line + "\n", now: now)
    let entries = result.entries + (result.recovery?.finish(succeeded: true).entries ?? [])
    try #require(entries.count == 1)
    return entries[0]
}

private func isSkipped(_ variant: ListingVariant, _ text: String) throws -> Bool {
    let result = try list(variant, "\(line(variant, "good"))\n\(text)\n")
    return result.skipped == 1 && result.unsafe == 0 && result.recovery == nil
        && result.entries.map(\.name.display) == ["good"]
}

/// The second pass over a BusyBox folder with these files and links.
private func recovery(
    _ files: [String], links: [(name: String, target: String)] = [], limit: Int = 1000
) throws -> RecoveryPass {
    let lines =
        files.map { line(.busybox, $0) }
        + links.map {
            line(.busybox, quoted: "\($0.name) -> \($0.target)", mode: "lrwxrwxrwx", size: "\($0.target.utf8.count)")
        }
    return try #require(try list(.busybox, lines.map { $0 + "\n" }.joined(), limit: limit).recovery)
}

/// What the second pass prints for a file that the listing calls `listed`.
private func record(_ name: String, as listed: String, size: String = "5") -> Data {
    Data("\(name)/\(line(.busybox, listed, size: size))\n".utf8)
}

private func linkRecord(_ name: String, as listed: String, target: String, size: String) -> Data {
    Data("\(name)/\(line(.busybox, quoted: listed, mode: "lrwxrwxrwx", size: size))\n\(target)\n".utf8)
}

/// The records in a captured second pass, where no target holds a newline.
private func records(_ text: [UInt8]) -> [[UInt8]] {
    var result: [[UInt8]] = []
    var rest = text[...]
    while let slash = rest.firstIndex(of: UInt8(ascii: "/")),
        var end = rest[slash...].firstIndex(of: UInt8(ascii: "\n"))
    {
        if rest[slash + 1] == UInt8(ascii: "l") {
            end = rest[(end + 1)...].firstIndex(of: UInt8(ascii: "\n")) ?? end
        }
        result.append(Array(rest[...end]))
        rest = rest[(end + 1)...]
    }
    return result
}

private func throwsViolation(_ body: () throws -> Void) -> Bool {
    do {
        try body()
        return false
    } catch VFSError.protocolViolation {
        return true
    } catch {
        return false
    }
}

// MARK: The seeded entries

private struct Meta: Decodable {
    enum CodingKeys: String, CodingKey {
        case capturedAt = "captured_at"
        case uid
    }

    let capturedAt: Int64
    let uid: Int
}

private struct Seed: Decodable {
    let name: String
    let type: String
    let mode: UInt16?
    let size: UInt64?
    let target: String?
    let mtime: Int64
}

/// What is compared of an entry.
private struct Row: Hashable {
    let name: Data
    let kind: Entry.Kind
    let size: UInt64?
    let target: String?
    /// nil for links, whose mode depends on the system.
    let mode: UInt16?
    let owner: String?
    var seconds: Int64
    let zoneKnown: Bool
}

extension Row {
    init(_ entry: Entry) {
        self.init(
            name: entry.name.raw, kind: entry.kind, size: entry.size, target: entry.symlinkTarget,
            mode: entry.kind == .symlink ? nil : entry.permissions?.mode, owner: entry.permissions?.owner,
            seconds: entry.modified?.seconds ?? .min, zoneKnown: entry.modified?.zoneKnown ?? false)
    }
}

/// Regardless of the order, and with the expected times rounded down to the precision of the entries.
private func expectSame(_ entries: [Entry], _ expected: [Row]) {
    let steps = Dictionary(
        entries.map { ($0.name.raw, $0.modified?.precision.seconds ?? 1) }, uniquingKeysWith: { first, _ in first })
    let rounded = expected.map { row in
        var row = row
        let step = steps[row.name] ?? 1
        row.seconds -= ((row.seconds % step) + step) % step
        return row
    }
    let rows = entries.map(Row.init)
    #expect(Set(rows).subtracting(rounded).isEmpty)
    #expect(Set(rounded).subtracting(rows).isEmpty)
    #expect(rows.count == expected.count)
}

/// The entries that a listing of the corpus must give. The `large` ones have no expected time.
private func seeded(_ file: String, owner: String) throws -> [Row] {
    let folder = file.prefix { $0 != "/" }
    if file.contains("/large") {
        // Made just before the capture, so the time is only in the listing itself.
        let seconds: Int64 =
            switch file {
            case "gnu/large.gnu": 1_798_454_155
            case "chimera/large.bsd": 1_798_454_157
            case "dropbear/large.busybox", "openwrt/large.busybox": 1_798_454_154
            default: 1_798_454_100
            }
        return [("s1t", 1_099_511_627_776), ("s2g", 2_147_483_647), ("s4g1", 4_294_967_297)].map {
            Row(
                name: Data($0.0.utf8), kind: .file, size: $0.1, target: nil, mode: 0o644, owner: owner,
                seconds: seconds, zoneKnown: true)
        }
    }
    let seeds = try JSONDecoder().decode(
        [String: [Seed]].self, from: Fixtures.data("shell-ls/\(folder)/expected.json"))
    return try #require(seeds[file.contains("/dates") ? "dates" : "names"]).map { seed in
        let kind: Entry.Kind =
            switch seed.type {
            case "-": .file
            case "d": .directory
            case "l": .symlink
            default: .other
            }
        return Row(
            name: hex(seed.name), kind: kind, size: seed.type == "p" ? 0 : seed.size,
            target: seed.target.map { String(decoding: hex($0), as: UTF8.self) }, mode: seed.mode, owner: owner,
            seconds: seed.mtime, zoneKnown: true)
    }
}

private func hex(_ text: String) -> Data {
    let digits = text.compactMap { $0.hexDigitValue.map { UInt8($0) } }
    return Data(stride(from: 0, to: digits.count, by: 2).map { digits[$0] << 4 | digits[$0 + 1] })
}
