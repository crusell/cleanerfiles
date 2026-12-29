import Foundation
import NIOCore
import TestSupport
import Testing
import VFS

@testable import FTPBackend

@Suite struct Unit_FTP_ListParser {
    @Test(arguments: corpus)
    func everyLineOfTheCorpus(_ file: String) throws {
        let text = try Fixtures.data("listings/\(file).txt")
        var command = ListingParser.Command.list
        var line = Data()
        var checked = 0
        for next in text.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast() {
            if next.starts(with: Data("# ".utf8)) {
                if next.elementsEqual(Data("# Command: MLSD".utf8)) { command = .mlsd }
            } else if next.starts(with: Data("=> ".utf8)) {
                var parser = ListingParser(command, now: now)
                let entries = try parser.parse(ByteBuffer(bytes: line + Data("\r\n".utf8)))
                #expect(
                    outcome(entries, parser).elementsEqual(next.dropFirst(3)),
                    "\(String(decoding: line, as: UTF8.self))")
                checked += 1
            } else {
                line = Data(next)
            }
        }
        #expect(checked > 5)
    }

    /// A new file in the folder must be named in `corpus`.
    @Test func everyFileOfTheCorpusIsTested() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Fixtures.url("listings").path)
        #expect(Set(files) == Set(corpus.map { "\($0).txt" }))
    }

    // MARK: Times

    @Test(arguments: [
        // Now, the date in the listing, and the date meant.
        ("2026-12-28 12:00", "Jun 28 12:00", "2026-06-28 12:00"),  // six months old to the minute
        ("2026-03-10 23:00", "Sep 10 23:00", "2025-09-10 23:00"),
        ("2026-03-10 23:00", "Mar 11 22:59", "2026-03-11 22:59"),  // the server's zone is ahead of ours
        ("2026-03-10 23:00", "Mar 11 23:01", "2025-03-11 23:01"),
        ("2026-12-31 22:00", "Jan  1 06:00", "2027-01-01 06:00"),
        ("2027-01-01 02:00", "Dec 31 23:00", "2026-12-31 23:00"),
        ("2025-01-10 12:00", "Feb 29 12:00", "2024-02-29 12:00"),
    ])
    func aTimeWithoutAYearIsTheLastOne(_ now: String, _ listed: String, _ meant: String) throws {
        let time = try #require(try list("-rw-r--r-- 1 ftp ftp 1 \(listed) a", now: utc(now)).modified)
        #expect(time.seconds == seconds(meant))
        #expect(time.precision == .minute)
        #expect(!time.zoneKnown)
    }

    @Test func aDateWithoutATimeHasDayPrecision() throws {
        let time = try list("-rw-r--r-- 1 ftp ftp 1 Jun 28  2026 a").modified
        #expect(
            time
                == Timestamp(
                    seconds: seconds("2026-06-28 00:00"), nanoseconds: 0, precision: .day,
                    zoneKnown: false))
    }

    @Test func listTimesAreInTheZoneOfTheServer() throws {
        let zone = try #require(TimeZone(identifier: "Europe/Stockholm"))
        let summer = try list("07-01-15  12:00PM  1 a", timeZone: zone).modified
        #expect(summer?.seconds == seconds("2015-07-01 10:00"))
        let winter = try list("-rw-r--r-- 1 ftp ftp 1 Jan 12  2016 a", timeZone: zone).modified
        #expect(winter?.seconds == seconds("2016-01-11 23:00"))
        let fact = try entry(.mlsd, "type=file;modify=20150701120000; a", timeZone: zone).modified
        #expect(fact?.seconds == seconds("2015-07-01 12:00"))
        #expect(fact?.zoneKnown == true)
    }

    @Test(arguments: [String.Encoding.utf8, .shiftJIS])
    func japaneseDatesAreInTheEncodingOfTheNames(_ encoding: String.Encoding) throws {
        for date in ["6月 3日 2003年", "6月 3 2003"] {
            let line = try #require("-rw-r--r-- 1 ftp ftp 12 \(date) 表.csv".data(using: encoding))
            let entry = try entry(.list, line, encoding: encoding)
            #expect(entry.modified?.seconds == seconds("2003-06-03 00:00"))
            #expect(entry.name.display == "表.csv")
        }
    }

    // MARK: Names

    @Test(arguments: [
        (String.Encoding.isoLatin1, "Smörgåsbord é.txt"), (.windowsCP1251, "Привет мир.txt"),
        (.shiftJIS, "ソース表.txt"),
    ])
    func aLegacyNameKeepsItsBytes(_ encoding: String.Encoding, _ name: String) throws {
        let raw = try #require(name.data(using: encoding))
        for start in ["-rw-r--r-- 1 ftp ftp 1 Jan 12  2016 ", "01-12-16  02:30PM  1 "] {
            let line = Data(start.utf8) + raw
            #expect(try entry(.list, line, encoding: encoding).name.raw == raw)
            #expect(try entry(.list, line, encoding: encoding).name.display == name)
            // The wrong setting changes what is shown, never the bytes.
            #expect(try entry(.list, line).name.raw == raw)
        }
        #expect(try entry(.mlsd, Data("type=file; ".utf8) + raw, encoding: encoding).name.raw == raw)
    }

    @Test func aNameTheEncodingCannotDecodeIsShownWithReplacements() throws {
        let entry = try entry(.mlsd, Data("type=file; a".utf8) + [0xFF], encoding: .shiftJIS)
        #expect(entry.name.raw == Data("a".utf8) + [0xFF])
        #expect(entry.name.display == "a\u{FFFD}")
    }

    @Test func aLeadingDotHidesAnEntry() throws {
        #expect(try entry(.mlsd, "type=file; .profile").isHidden)
        #expect(try !entry(.mlsd, "type=file; a.profile").isHidden)
    }

    // MARK: Permissions

    @Test(
        arguments: [
            ("-rw-r--r--   1 root     other", 0o644, "root", "other"),
            ("drwxrwx---+ 23 500     500", 0o770, "500", "500"),
            ("-rwsr-Sr-t   1 john smith     test group", 0o7745, "john smith", "test group"),
            ("-rw-r--r-- 1 maxm Domain Users", 0o644, "maxm", "Domain Users"),
            ("-rw-r--r-- 1 ftp", 0o644, "ftp", nil),
            ("-rw-r--r--", 0o644, nil, nil),
            ("crw-r----- 1 root kmem 0,", 0o640, "root", "kmem"),
        ] as [(String, UInt16, String?, String?)])
    func modeOwnerAndGroup(_ start: String, _ mode: UInt16, _ owner: String?, _ group: String?) throws {
        #expect(
            try list("\(start) 27 Jan 12  2016 a").permissions
                == POSIXPermissions(mode: mode, owner: owner, group: group))
    }

    @Test func factsOfMLSD() throws {
        let line = "Type=file;Create=20150701120000;UNIX.mode=0755;UNIX.owner=11;UNIX.group=22; a"
        let entry = try entry(.mlsd, line)
        #expect(entry.permissions == POSIXPermissions(mode: 0o755, owner: "11", group: "22"))
        #expect(entry.created?.seconds == seconds("2015-07-01 12:00"))
        #expect(entry.modified == nil)
    }

    @Test func theTargetOfALinkInMLSDCanHoldSpaces() throws {
        let entry = try entry(.mlsd, "type=OS.unix=slink:/srv/My Files;size=1; a; b")
        #expect(entry.kind == .symlink)
        #expect(entry.symlinkTarget == "/srv/My Files")
        #expect(entry.name.display == "a; b")
    }

    // MARK: Whole listings

    @Test func aListingSplitAtAnyByteIsTheSame() throws {
        let bytes = Array(
            """
            total 3\r
            drwxr-xr-x 2 ftp ftp 4096 Jan 12  2016 .\r
            drwxr-xr-x 2 ftp ftp 4096 Jan 12  2016 folder\r
            -rw-r--r-- 1 ftp ftp 12 Jan 12 10:15 a b\r
            nonsense\r
            01-12-16  02:30PM  1 last
            """.utf8)
        for split in 0...bytes.count {
            var parser = ListingParser(.list, now: now)
            var entries = try parser.parse(ByteBuffer(bytes: bytes[..<split]))
            entries += try parser.parse(ByteBuffer(bytes: bytes[split...]))
            entries += try parser.finish()
            #expect(entries.map(\.name.display) == ["folder", "a b", "last"])
            #expect(parser.skippedLines == 1)
        }
    }

    @Test func halfOfTheLinesMayFail() throws {
        let good = "type=file; a\r\n"
        var parser = ListingParser(.mlsd, now: now)
        _ = try parser.parse(ByteBuffer(string: good + "nonsense\r\n"))
        _ = try parser.finish()
        #expect(parser.skippedLines == 1)

        parser = ListingParser(.mlsd, now: now)
        _ = try parser.parse(ByteBuffer(string: good + "nonsense\r\nnonsense\r\n"))
        #expect(violates { _ = try parser.finish() })
    }

    /// In a folder that is empty but for itself and its parent.
    @Test func linesThatAreNoEntriesCountAsRead() throws {
        var parser = ListingParser(.list, now: now)
        let folder = "drwxr-xr-x 2 ftp ftp 4096 Jan 12  2016 "
        #expect(
            try parser.parse(ByteBuffer(string: "nonsense\r\n\(folder).\r\n\(folder)..\r\n")).isEmpty)
        #expect(try parser.finish().isEmpty)
        #expect(parser.skippedLines == 1)
    }

    @Test func anEmptyListingIsAnEmptyFolder() throws {
        for text in ["", "\r\n", "total 0\r\n", "insgesamt 0\r\n"] {
            var parser = ListingParser(.list, now: now)
            #expect(try parser.parse(ByteBuffer(string: text)).isEmpty)
            #expect(try parser.finish().isEmpty)
        }
    }

    @Test func aLineOfEightKiBIsTheLongest() throws {
        let start = "type=file; "
        let name = String(repeating: "x", count: 8192 - start.utf8.count)
        #expect(try entry(.mlsd, start + name).name.display == name)
        for end in ["\r\n", ""] {
            var parser = ListingParser(.mlsd, now: now)
            #expect(violates { _ = try parser.parse(ByteBuffer(string: start + name + "xy" + end)) })
        }
    }

    @Test func aListingWithTooManyLinesFails() throws {
        // Lines that give no entry count too, or a listing without an end would never be stopped.
        for (command, line) in [
            (ListingParser.Command.mlsd, "type=file; a\r\n"), (.mlsd, "nonsense\r\n"), (.mlsd, "type=file; a/b\r\n"),
            (.mlsd, "type=cdir; .\r\n"), (.mlsd, "\r\n"), (.list, "total 1\r\n"), (.list, " \r\n"),
        ] {
            var parser = ListingParser(command, now: now, limit: 3)
            _ = try parser.parse(ByteBuffer(string: line + line + line))
            #expect(violates { _ = try parser.parse(ByteBuffer(string: line)) })
        }
    }

    /// 100,000 changes to the lines of the corpus, from a fixed seed.
    @Test func noChangeToTheCorpusCrashesTheParser() throws {
        var generator = SeededGenerator(seed: 0x4D35_5430_35)
        let lines = try corpus.flatMap { file in
            try Fixtures.data("listings/\(file).txt").split(separator: UInt8(ascii: "\n"))
                .filter { !$0.starts(with: Data("# ".utf8)) && !$0.starts(with: Data("=> ".utf8)) }.map(Array.init)
        }
        let fresh = [ListingParser.Command.list, .mlsd].map { ListingParser($0, now: now) }
        for round in 0..<100_000 {
            var line = lines[round % lines.count]
            for _ in 0...Int.random(in: 0...3, using: &generator) where !line.isEmpty {
                let index = Int.random(in: 0..<line.count, using: &generator)
                switch Int.random(in: 0...3, using: &generator) {
                case 0: line[index] = UInt8.random(in: 0...255, using: &generator)
                case 1: line.remove(at: index)
                case 2: line.insert(contentsOf: Array("99999999999999999999 ".utf8).suffix(index), at: index)
                default: line.removeSubrange(index...)
                }
            }
            for var parser in fresh {
                for entry in try parser.parse(ByteBuffer(bytes: line + [10])) {
                    _ = try VFSPath.root.appending(entry.name)
                }
            }
        }
    }
}

@Suite struct Unit_Security_ListingTraversal {
    private static let unsafe: [[UInt8]] = [
        [], Array("a/b".utf8), Array("/etc/passwd".utf8), Array("../x".utf8), [0x61, 0, 0x62],
    ]

    @Test(arguments: [
        (ListingParser.Command.mlsd, "type=file; ", "type=dir; "),
        (.list, "-rw-r--r-- 1 ftp ftp 1 Jan 12  2016 ", "drwxr-xr-x 1 ftp ftp 1 Jan 12  2016 "),
        (.list, "01-12-16  02:30PM  1 ", "01-12-16  02:30PM  <DIR>  "),
    ])
    func unsafeNamesAreDroppedAndCounted(_ command: ListingParser.Command, _ file: String, _ folder: String) throws {
        // The Windows style cannot say "empty name": such a line does not parse.
        let names = file.hasPrefix("0") ? Array(Self.unsafe.dropFirst()) : Self.unsafe
        // A folder "." or ".." is the usual start of a listing, and not worth a warning.
        let lines =
            names.map { Array(file.utf8) + $0 } + names.map { Array(folder.utf8) + $0 }
            + [".", ".."].flatMap { [Array((file + $0).utf8), Array((folder + $0).utf8)] }
            + ["good", "..."].map { Array((file + $0).utf8) }
        var parser = ListingParser(command, now: now)
        let entries = try parser.parse(ByteBuffer(bytes: lines.joined(separator: [13, 10]))) + parser.finish()
        #expect(entries.map(\.name.display) == ["good", "..."])
        #expect(parser.unsafeNames == 2 * names.count + 2)
        #expect(parser.skippedLines == 0)
    }

    @Test func theNameOfALinkIsCheckedAndItsTargetIsNot() throws {
        var parser = ListingParser(.list, now: now)
        let entries = try parser.parse(
            ByteBuffer(
                string: """
                    lrwxrwxrwx 1 ftp ftp 1 Jan 12  2016 a/b -> c
                    lrwxrwxrwx 1 ftp ftp 1 Jan 12  2016 .. -> c
                    lrwxrwxrwx 1 ftp ftp 1 Jan 12  2016 link -> ../../etc

                    """))
        #expect(entries.map(\.name.display) == ["link"])
        #expect(entries.first?.symlinkTarget == "../../etc")
        #expect(parser.unsafeNames == 2)
    }
}

private let corpus = [
    "basic-ftp-list", "basic-ftp-mlsd", "commons-net-mlsd", "commons-net-nt", "commons-net-nt-shift-jis",
    "commons-net-unix", "curl-dos", "curl-unix", "fluentftp-mlsd", "fluentftp-unix", "fluentftp-windows",
    "jlaffaye-list", "jlaffaye-mlsd", "own-ambiguous", "own-legacy-names", "proftpd-1.3.9g", "sftpgo-2.8.0",
    "vsftpd-3.0.5",
]

/// "Now" for the expected years in the corpus.
private let now = utc("2017-03-10 23:00")

/// `text` is `yyyy-MM-dd HH:mm`. It is a constant of a test, so it always parses.
private func utc(_ text: String) -> Date {
    try! Date(text.replacing(" ", with: "T") + ":00Z", strategy: .iso8601)
}

private func seconds(_ text: String) -> Int64 { Int64(utc(text).timeIntervalSince1970) }

/// The result of one line in the form of the corpus, see `Fixtures/listings/README.md`.
private func outcome(_ entries: [Entry], _ parser: ListingParser) -> Data {
    if parser.skippedLines > 0 { return Data("skipped".utf8) }
    if parser.unsafeNames > 0 { return Data("unsafe".utf8) }
    guard let entry = entries.first else { return Data("dropped".utf8) }
    let time = entry.modified.map { time in
        let text = Date(timeIntervalSince1970: TimeInterval(time.seconds)).formatted(.iso8601)
        let shown =
            switch time.precision {
            case .day: String(text.prefix(10))
            case .minute: String(text.prefix(16))
            default: text
            }
        return shown.replacing("T", with: " ").replacing("Z", with: "") + (time.zoneKnown ? "Z" : "")
    }
    let fields = [entry.kind.rawValue, entry.size.map(String.init), time, entry.symlinkTarget]
    return Data(fields.map { ($0 ?? "-") + "\t" }.joined().utf8) + entry.name.raw
}

private func list(_ line: String, timeZone: TimeZone = .gmt, now: Date = now) throws -> Entry {
    try entry(.list, line, timeZone: timeZone, now: now)
}

private func entry(
    _ command: ListingParser.Command, _ line: String, timeZone: TimeZone = .gmt, now: Date = now
) throws -> Entry {
    try entry(command, Data(line.utf8), timeZone: timeZone, now: now)
}

private func entry(
    _ command: ListingParser.Command, _ line: Data, encoding: String.Encoding = .utf8, timeZone: TimeZone = .gmt,
    now: Date = now
) throws -> Entry {
    var parser = ListingParser(command, encoding: encoding, timeZone: timeZone, now: now)
    return try #require(try parser.parse(ByteBuffer(bytes: line + Data("\r\n".utf8))).first)
}
