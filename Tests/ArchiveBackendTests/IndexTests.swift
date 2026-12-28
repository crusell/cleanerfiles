import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

let formats = ["zip", "tar", "tar.gz", "tar.bz2", "tar.xz", "tar.zst", "7z"]
private let seedTime = Timestamp(seconds: 1_500_000_001, nanoseconds: 0, precision: .second, zoneKnown: true)

/// The seed tree in one format. The large ones are stored compressed with xz.
func fixture(_ format: String) throws -> [UInt8] {
    let stored = ["zip", "tar", "tar.gz", "tar.bz2"].contains(format) ? "seed.\(format).xz" : "seed.\(format)"
    let data = try Fixtures.data("archives/\(stored)")
    guard stored != "seed.\(format)" else { return [UInt8](data) }
    return [UInt8](try (data as NSData).decompressed(using: .lzma) as Data)
}

private func flatten(_ nodes: [TreeNode], in folder: String = "") -> [String: TreeNode] {
    nodes.reduce(into: [:]) { result, node in
        let path = folder + node.name.display
        result[path] = node
        if case .directory(let children) = node.content {
            result.merge(flatten(children, in: path + "/")) { $1 }
        }
    }
}

struct Unit_Archive_Index {
    // MARK: - The formats

    @Test(arguments: formats)
    func theIndexEqualsTheSeedTree(format: String) throws {
        let index = try index(fixture(format))
        let expected = flatten(SeedTree.nodes(symlinks: true))
        let found = try index.tree()
        #expect(found.count == expected.count)
        #expect(index.skippedEntries == 0)
        for (path, entry) in found {
            let node = try #require(expected[path], "\(path)")
            #expect(entry.name.raw == node.name.raw)
            #expect(entry.modified == seedTime, "\(path)")
            #expect(entry.isHidden == entry.name.display.hasPrefix("."))
            switch node.content {
            case .file(let size, _):
                #expect(entry.kind == .file && entry.size == size, "\(path)")
                #expect(entry.permissions?.mode == 0o644, "\(path)")
            case .directory:
                #expect(entry.kind == .directory && entry.size == nil, "\(path)")
                #expect(entry.permissions?.mode == 0o755, "\(path)")
            case .symlink(let target):
                #expect(entry.kind == .symlink && entry.symlinkTarget == target, "\(path)")
            }
            // 7z has neither, and zip has numbers only.
            let owner = ["7z": nil, "zip": "501"][format, default: "owner"]
            #expect(entry.permissions?.owner == owner, "\(path)")
        }
    }

    @Test func aFileThatIsNoArchiveIsRefused() {
        #expect(throws: VFSError.protocolViolation(detail: "Unrecognized archive format")) {
            try index(Array(repeating: 0x41, count: 1024))
        }
        #expect(throws: VFSError.self) { try index([]) }
    }

    @Test func aTruncatedArchiveIsRefused() throws {
        let whole = tar(ustar("a"), ustar("b"))
        #expect(throws: VFSError.protocolViolation(detail: "Truncated tar archive detected while reading next header"))
        {
            try index(Array(whole.prefix(700)))
        }
    }

    /// The header of the archive is encrypted: one folder with the AES coder 06 F1 07 01.
    @Test func anEncrypted7zIsNamed() {
        let header: [UInt8] = [
            0x17, 0x06, 0x00, 0x01, 0x09, 0x10, 0x00, 0x07, 0x0B, 0x01, 0x00, 0x01, 0x24, 0x06, 0xF1, 0x07, 0x01,
            0x02, 0x13, 0x00, 0x0C, 0x10, 0x00, 0x00,
        ]
        let start = little(16, 8) + little(header.count, 8) + little(Int(crc32(header)), 4)
        let archive =
            [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C, 0, 4] + little(Int(crc32(start)), 4) + start
            + Array(repeating: 0xAA, count: 16) + header
        #expect(throws: VFSError.unsupported(operation: "encrypted 7z")) { try index(archive) }
    }

    /// Such as after a file that took its place, while somebody lists it.
    @Test func aReplacedFolderIsListedFromItsStart() throws {
        let index = ArchiveIndex()
        var table = IndexTable()
        try table.insert(path: Array("d/a".utf8), IndexTable.Attributes(facts: IndexTable.Facts(kind: .file)))
        index.replace(with: table)
        let first = try #require(index.children(of: path("d"), after: nil, limit: 1)?.first)
        for name in ["d", "d/b"] {
            try table.insert(path: Array(name.utf8), IndexTable.Attributes(facts: IndexTable.Facts(kind: .file)))
        }
        index.replace(with: table)
        let rest = index.children(of: try path("d"), after: first.id, limit: 1)
        #expect(rest?.map(\.entry.name.display) == ["b"])
    }

    /// Following it would take much memory.
    @Test func aVeryLongLinkIsNotFollowed() throws {
        var table = IndexTable()
        for (name, target) in [("long", 4097), ("short", 4095)] {
            var link = IndexTable.Attributes(facts: IndexTable.Facts(kind: .symlink))
            link.symlink = Array((String(repeating: "./", count: target / 2) + "a").utf8)
            try table.insert(path: Array(name.utf8), link)
        }
        try table.insert(path: Array("a".utf8), IndexTable.Attributes(facts: IndexTable.Facts(kind: .file)))
        #expect(try table.node(at: path("long"), followingLast: true) == nil)
        #expect(try table.node(at: path("short"), followingLast: true) != nil)
    }

    // MARK: - Paths

    @Test func leadingSlashesAndDotsAreRemoved() throws {
        let index = try index(
            tar(ustar("./", type: "5"), ustar("/abs"), ustar("./dot/./file"), ustar("double//slash"), ustar("/")))
        #expect(try index.paths() == ["abs", "dot", "dot/file", "double", "double/slash"])
        #expect(index.skippedEntries == 0)
    }

    @Test(arguments: ["../evil", "a/../../evil", "..", "a/.."])
    func anEntryThatClimbsIsSkippedAndCounted(name: String) throws {
        for archive in [tar(ustar(name), ustar("good")), zip([ZipEntry(name), ZipEntry("good")])] {
            let index = try index(archive)
            #expect(try index.paths() == ["good"])
            #expect(index.skippedEntries == 1)
        }
    }

    @Test func missingParentsAreMade() throws {
        let index = try index(tar(ustar("a/b/c", content: [1])))
        let tree = try index.tree()
        #expect(tree.map(\.path) == ["a", "a/b", "a/b/c"])
        #expect(tree.map(\.entry.kind) == [.directory, .directory, .file])
        #expect(tree[0].entry.modified == nil && tree[0].entry.permissions == nil)
    }

    @Test func aFolderAfterItsContentGivesTheAttributes() throws {
        let index = try index(tar(ustar("a/b"), ustar("a/", type: "5", mode: 0o700, modified: 77)))
        let tree = try index.tree()
        #expect(tree.map(\.path) == ["a", "a/b"])
        #expect(tree[0].entry.permissions?.mode == 0o700)
        #expect(tree[0].entry.modified?.seconds == 77)
    }

    @Test func theLaterEntryWins() throws {
        let index = try index(
            tar(ustar("a", content: [1]), ustar("b"), ustar("a", content: [1, 2, 3], modified: 9), ustar("./b")))
        #expect(try index.paths() == ["a", "b"])
        let a = try #require(try index.item(at: path("a")))
        #expect(a.entry.size == 3 && a.entry.modified?.seconds == 9)
        #expect(a.ordinal == 2)
    }

    @Test func aFileReplacesAFolderAndItsContent() throws {
        let index = try index(tar(ustar("a/b"), ustar("a", content: [1]), ustar("c")))
        #expect(try index.paths() == ["a", "c"])
        #expect(try index.item(at: path("a/b")) == nil)
        #expect(try index.children(of: path("a"), after: nil, limit: 10) == nil)
    }

    /// Nothing is looked up through a link: what lies below one makes it a folder.
    @Test func contentReplacesALinkByAFolder() throws {
        let index = try index(tar(ustar("x", type: "2", link: "/etc"), ustar("x/passwd"), ustar("x/passwd")))
        #expect(try index.tree().map(\.entry.kind) == [.directory, .file])
        #expect(try index.item(at: path("x"))?.entry.symlinkTarget == nil)
    }

    @Test func childrenComeInPortions() throws {
        let index = try index(tar((0..<5).flatMap { ustar("f\($0)") }))
        let first = try #require(index.children(of: .root, after: nil, limit: 3))
        #expect(first.map(\.entry.name.display) == ["f0", "f1", "f2"])
        let rest = try #require(index.children(of: .root, after: first.last?.id, limit: 3))
        #expect(rest.map(\.entry.name.display) == ["f3", "f4"])
        #expect(index.children(of: .root, after: rest.last?.id, limit: 3)?.isEmpty == true)
        #expect(try index.children(of: path("missing"), after: nil, limit: 3) == nil)
    }

    // MARK: - Kinds and attributes

    @Test func aHardLinkIsAFileWithTheContentOfItsTarget() throws {
        let index = try index(
            tar(
                ustar("d/a", content: [1, 2]), ustar("hard", type: "1", link: "./d/a"),
                ustar("lost", type: "1", link: "../../etc/passwd"), ustar("d/a", content: [1, 2, 3])))
        let hard = try #require(try index.item(at: path("hard")))
        #expect(hard.entry.kind == .file && hard.entry.symlinkTarget == nil)
        #expect(hard.entry.size == 2)  // The target as it was when the link was made.
        #expect(hard.ordinal == 0)
        let lost = try #require(try index.item(at: path("lost")))
        #expect(lost.entry.kind == .file && lost.entry.size == 0 && lost.ordinal == 2)
    }

    /// GNU tar stores two names of one symbolic link like this.
    @Test func aHardLinkToALinkIsThatLink() throws {
        let index = try index(tar(ustar("a", type: "2", link: "target"), ustar("b", type: "1", link: "a")))
        let second = try #require(try index.item(at: path("b")))
        #expect(second.entry.kind == .symlink && second.entry.symlinkTarget == "target")
        #expect(second.ordinal == 0)
    }

    @Test func aPipeIsOther() throws {
        #expect(try index(tar(ustar("pipe", type: "6"))).item(at: path("pipe"))?.entry.kind == .other)
    }

    /// Files that macOS uses for attributes are shown, and do not move the ordinals.
    @Test func appleDoubleFilesAreListed() throws {
        let double: [UInt8] = [0, 5, 0x16, 7] + Array(repeating: 0, count: 40)
        #expect(try index(tar(ustar("._a", content: double), ustar("a"))).paths() == ["._a", "a"])
        #expect(
            try index(zip([ZipEntry("a"), ZipEntry("__MACOSX/._a")])).paths() == ["a", "__MACOSX", "__MACOSX/._a"])
    }

    // MARK: - Zip

    @Test func zipNamesAreDecoded() throws {
        let index = try index(
            zip([
                ZipEntry(bytes: [0x52, 0x84]),  // "Rä" in CP437
                ZipEntry(bytes: Array("Rä".utf8)),
                ZipEntry(bytes: Array("flag-ä".utf8), isFlagged: true),
            ]))
        let names = try index.tree().map(\.entry.name)
        #expect(names.map(\.display) == ["Rä", "Rä", "flag-ä"])
        #expect(names.map(\.raw) == [Data([0x52, 0x84]), Data("Rä".utf8), Data("flag-ä".utf8)])
    }

    @Test func otherNamesAreLatin1() throws {
        #expect(try index(tar(ustar([0x52, 0xE4]))).tree().map(\.entry.name.display) == ["Rä"])
    }

    /// The flag says UTF-8 and the name is not: libarchive gives no name.
    @Test func aNameThatCannotBeReadIsSkippedAndCounted() throws {
        let index = try index(zip([ZipEntry(bytes: [0x6E, 0xE9, 0x78], isFlagged: true), ZipEntry("good")]))
        #expect(try index.paths() == ["good"])
        #expect(index.skippedEntries == 1)
    }

    @Test func onlyTheExtendedTimeOfAZipHasAZone() throws {
        let unix = little(0x5855, 2) + little(8, 2) + little(1, 4) + little(1_400_000_000, 4)
        let windows =
            little(10, 2) + little(32, 2) + little(0, 4) + little(1, 2) + little(24, 2)
            + (0..<3).flatMap { _ in little(132_000_000_000_000_000, 8) }
        // The same field without a modification time.
        let accessOnly = little(0x5455, 2) + little(5, 2) + [2] + little(1_300_000_000, 4)
        let index = try index(
            zip([
                ZipEntry("dos"), ZipEntry("extended", extra: ZipEntry.extendedTime(1_500_000_000)),
                ZipEntry("unix", extra: unix), ZipEntry("windows", extra: windows),
                ZipEntry("access", extra: accessOnly),
            ]))
        let times = try index.tree().map { try #require($0.entry.modified) }
        let local = try #require(
            Calendar.current.date(from: DateComponents(year: 2020, month: 6, day: 1, hour: 12, second: 2)))
        let dos = Int64(local.timeIntervalSince1970)
        #expect(times.map(\.seconds) == [dos, 1_500_000_000, 1_400_000_000, 1_555_526_400, dos])
        #expect(times.map(\.zoneKnown) == [false, true, true, true, false])
        #expect(times.allSatisfy { $0.precision == .second })
    }

    /// libarchive prefers the time of NTFS wherever it stands, unless it is 0.
    @Test func theTimeOfNTFSComesFirst() throws {
        func windows(_ ticks: Int) -> [UInt8] {
            little(10, 2) + little(32, 2) + little(0, 4) + little(1, 2) + little(24, 2)
                + (0..<3).flatMap { _ in little(ticks, 8) }
        }
        let index = try index(
            zip([
                ZipEntry("both", extra: windows(132_000_000_000_000_000) + ZipEntry.extendedTime(1_555_526_401)),
                ZipEntry("empty", extra: ZipEntry.extendedTime(1_500_000_000) + windows(0)),
            ]))
        let times = try index.tree().map { try #require($0.entry.modified) }
        #expect(times.map(\.seconds) == [1_555_526_400, 1_500_000_000])
        #expect(times.map(\.zoneKnown) == [true, true])
    }

    /// The bytes before the first header, as in a self-extracting archive, move every offset.
    @Test func timesAreFoundInAZipBehindOtherData() throws {
        let archive = zip([ZipEntry("a", extra: ZipEntry.extendedTime(1_500_000_000))])
        #expect(try index(Array(repeating: 0, count: 100) + archive).tree().first?.entry.modified?.zoneKnown == true)
    }

    /// libarchive returns the ciphertext as the target of a link encrypted with ZipCrypto.
    @Test func theTargetOfAnEncryptedLinkIsDropped() throws {
        let archive = [UInt8](try Fixtures.data("archives/encrypted-links.zip"))
        let index = try index(archive)
        #expect(try index.paths() == ["file", "link"])
        let link = try #require(try index.item(at: path("link")))
        #expect(link.entry.kind == .symlink && link.entry.symlinkTarget == nil)
    }

    /// With AES the entry itself fails. The entries after it are still listed.
    @Test func anEntryThatFailsIsMarked() throws {
        let index = try index([UInt8](Fixtures.data("archives/unreadable-link.zip")))
        #expect(try index.paths() == ["before", "link", "after"])
        #expect(try index.item(at: path("link"))?.isReadable == false)
        #expect(try index.item(at: path("after"))?.isReadable == true)
    }

    // MARK: - Limits

    @Test func tooManyEntriesAreRefused() throws {
        var table = IndexTable(maximumEntries: 3, maximumText: 100)
        let file = IndexTable.Attributes(facts: IndexTable.Facts(ordinal: 0, kind: .file))
        try table.insert(path: Array("a/b/c".utf8), file)
        #expect(throws: VFSError.protocolViolation(detail: "Too many entries")) {
            try table.insert(path: Array("d".utf8), file)
        }
    }

    /// The same path again and again adds nothing to the index, but the reading must end.
    @Test func skippedAndRepeatedEntriesCount() throws {
        var table = IndexTable(maximumEntries: 3, maximumText: 100)
        let folder = IndexTable.Attributes(facts: IndexTable.Facts(ordinal: 0, kind: .directory))
        for name in ["a", "a", ".."] { try table.insert(path: Array(name.utf8), folder) }
        #expect(throws: VFSError.protocolViolation(detail: "Too many entries")) {
            try table.insert(path: Array("a".utf8), folder)
        }
    }

    @Test func tooMuchTextIsRefused() throws {
        var table = IndexTable(maximumEntries: 100, maximumText: 5)
        let file = IndexTable.Attributes(facts: IndexTable.Facts(ordinal: 0, kind: .file))
        try table.insert(path: Array("12345".utf8), file)
        #expect(throws: VFSError.protocolViolation(detail: "Too much text in the names")) {
            try table.insert(path: Array("6".utf8), file)
        }
    }

    // MARK: - While it is built

    /// The reader stops in the middle until the first entries have arrived.
    @Test func theFirstEntriesComeBeforeTheLastIsRead() throws {
        let archive = tar((0..<3000).flatMap { ustar("f\($0)") })
        let index = ArchiveIndex()
        var counts: [Int] = []
        var bytesRead = 0
        let throttled = ArchiveInput(size: UInt64(archive.count)) { offset, buffer in
            if bytesRead > archive.count * 9 / 10, counts.isEmpty {
                throw VFSError.timedOut  // Nothing has arrived although most of the archive has been read.
            }
            let count = try ArchiveInput(archive).read(offset, buffer)
            bytesRead += count
            return count
        }
        try index.build(from: throttled) {
            let count = index.children(of: .root, after: nil, limit: .max)?.count ?? 0
            counts.append(count)
        }
        #expect(try #require(counts.first) <= 1000 && counts.last == 3000)
    }

    /// Few entries in a slow archive: time makes a portion too.
    @Test func aSlowArchiveIsShownWithoutAThousandEntries() throws {
        let archive = tar((0..<4).flatMap { ustar("f\($0)", content: Array(repeating: 7, count: 100_000)) })
        let index = ArchiveIndex()
        var counts: [Int] = []
        let slow = ArchiveInput(size: UInt64(archive.count)) { offset, buffer in
            usleep(150_000)
            return try ArchiveInput(archive).read(offset, buffer)
        }
        try index.build(from: slow) { counts.append(index.children(of: .root, after: nil, limit: .max)?.count ?? 0) }
        #expect(counts.count > 1 && counts.last == 4)
    }

    @Test func aReadErrorIsPassedOn() {
        let failing = ArchiveInput(size: 10_000) { _, _ in throw VFSError.connectionLost }
        #expect(throws: VFSError.connectionLost) { try ArchiveIndex().build(from: failing) }
    }

    /// libarchive takes an error between two parts of a gzip file for the end.
    @Test func aReadErrorBetweenTwoGzipPartsIsNoEnd() throws {
        // A whole number of the 64 KiB in which libarchive unpacks, so that no entry is left when the error comes.
        let first = gzip((0..<1024).flatMap { ustar("a\($0)") })
        let whole = first + gzip(tar(ustar("b")))
        #expect(try index(whole).paths().count == 1025)
        let failing = ArchiveInput(size: UInt64(whole.count)) { offset, buffer in
            guard offset < UInt64(first.count) else { throw VFSError.connectionLost }
            return try ArchiveInput(first).read(offset, buffer)
        }
        #expect(throws: VFSError.connectionLost) { try ArchiveIndex().build(from: failing) }
    }

    /// The first entries are shown while a large one after them is skipped.
    @Test func entriesAreShownWhileALargeOneIsSkipped() throws {
        let archive = gzip(
            tar(ustar("small"), ustar("large", content: Array(repeating: 7, count: 400_000)), ustar("last")))
        let index = ArchiveIndex()
        let slow = ArchiveInput(size: UInt64(archive.count)) { offset, buffer in
            if offset > 100_000 { usleep(60_000) }
            return try ArchiveInput(archive).read(offset, buffer)
        }
        var seen: [[String]] = []
        try index.build(from: slow) {
            seen.append(index.children(of: .root, after: nil, limit: .max)?.map(\.entry.name.display) ?? [])
        }
        #expect(seen.first == ["small", "large"])
        #expect(seen.last == ["small", "large", "last"])
    }

    /// The whole archive is in the first block, so that only the loop over the entries can notice it.
    @Test func cancellingStopsWithoutAnotherRead() throws {
        let archive = tar(ustar("a"), ustar("b"), ustar("c"))
        let index = ArchiveIndex()
        #expect(throws: VFSError.cancelled) {
            try index.build(from: ArchiveInput(archive), isCancelled: { (try? index.item(at: path("a"))) != nil })
        }
        #expect(try index.paths() == ["a"])
    }

    // MARK: - Locale

    /// The process stays in the C locale, as the engine does when it starts with `LC_ALL=C`.
    @Test func namesSurviveInAProcessWithTheCLocale() async {
        await #expect(processExitsWith: .success) {
            setenv("LC_ALL", "C", 1)
            setlocale(LC_ALL, "")
            for format in ["zip", "tar", "7z"] {
                let names = Set(try index(fixture(format)).paths())
                let special: Set = ["names/composed-\u{E9}", "names/decomposed-e\u{301}", "names/emoji-\u{1F600}"]
                precondition(special.isSubset(of: names))
            }
            precondition(String(cString: setlocale(LC_CTYPE, nil)) == "C")
        }
    }
}

/// One gzip member with the bytes as they are.
private func gzip(_ bytes: [UInt8]) -> [UInt8] {
    var blocks: [UInt8] = []
    for start in stride(from: 0, to: bytes.count, by: 65_535) {
        let part = bytes[start..<min(start + 65_535, bytes.count)]
        let isLast = part.endIndex == bytes.count
        blocks += [isLast ? 1 : 0] + little(part.count, 2) + little(~part.count, 2) + part
    }
    return [0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 3] + blocks + little(Int(crc32(bytes)), 4) + little(bytes.count, 4)
}
