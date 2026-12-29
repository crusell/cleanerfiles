import Foundation
import TestSupport
import Testing
import TransferEngine
import VFS

private func name(_ text: String) -> FileName {
    FileName(raw: Data(text.utf8))
}

private func name(_ bytes: [UInt8]) -> FileName {
    FileName(raw: Data(bytes))
}

/// A name that is not valid UTF-8: the byte 0xE9 alone, as Latin-1 writes e with an acute accent.
private let latin = [UInt8]("caf".utf8) + [0xE9]

@Suite(.tags(.unit))
struct Unit_Transfer_ConflictsNames {
    // transfers.md sections 9.1 and 24, decision 10.
    @Test(arguments: [
        ("name.ext", "name 2.ext"),
        ("name", "name 2"),
        ("a.b.c", "a.b 2.c"),
        ("name 2.ext", "name 2 2.ext"),
        (".bashrc", ".bashrc 2"),
        (".bashrc.bak", ".bashrc 2.bak"),
        ("name.", "name. 2"),
        ("...", "... 2"),
        ("archive.tar.gz", "archive 2.tar.gz"),
        ("archive.tar.bz2", "archive 2.tar.bz2"),
        ("archive.tar.xz", "archive 2.tar.xz"),
        ("archive.tar.zst", "archive 2.tar.zst"),
        ("Archive.TAR.Gz", "Archive 2.TAR.Gz"),
        ("my.backup.tar.gz", "my.backup 2.tar.gz"),
        (".hidden.tar.gz", ".hidden 2.tar.gz"),
        // The part before the extension is never empty.
        (".tar.gz", ".tar 2.gz"),
        ("tar.gz", "tar 2.gz"),
        // Not one of the four.
        ("a.tar.lz", "a.tar 2.lz"),
        ("a.tgz", "a 2.tgz"),
        ("a.tar", "a 2.tar"),
        ("filetar.gz", "filetar 2.gz"),
    ])
    func keepBothNumbersTheNameBeforeItsExtension(original: String, numbered: String) {
        let result = name(original).numbered(2)
        #expect(result.raw == Data(numbered.utf8))
        #expect(result.display == numbered)
    }

    @Test func theNumbersRunFromTwoTo9999() {
        #expect(KeepBoth.numbers.lowerBound == 2)
        #expect(KeepBoth.numbers.upperBound == 9_999)
        #expect(name("a.txt").numbered(3).display == "a 3.txt")
        #expect(name("a.txt").numbered(9_999).display == "a 9999.txt")
    }

    @Test func aNumberedNameHasAtMost255Bytes() {
        let a = { String(repeating: "a", count: $0) }
        #expect(name(a(253)).numbered(2).display == a(253) + " 2")
        #expect(name(a(254)).numbered(2).display == a(253) + " 2")
        #expect(name(a(251) + ".txt").numbered(2).display == a(249) + " 2.txt")
        #expect(name(a(251) + ".txt").numbered(9_999).display == a(246) + " 9999.txt")
        #expect(name(a(248) + ".tar.gz").numbered(3).display == a(246) + " 3.tar.gz")
        // Three bytes each: 253 is in the middle of one.
        let kana = { String(repeating: "\u{3042}", count: $0) }
        #expect(name(kana(85)).numbered(2).display == kana(84) + " 2")
        // The extension leaves no room.
        #expect(name("b." + a(253)).numbered(2).display == "b." + a(251) + " 2")
        let bytes = name([UInt8](repeating: 0xE9, count: 255)).numbered(2)
        #expect(bytes.raw == Data([UInt8](repeating: 0xE9, count: 253) + [UInt8](" 2".utf8)))
    }

    @Test func bytesThatAreNotUTF8AreKept() {
        let result = name(latin + [UInt8](".tar.gz".utf8)).numbered(2)
        #expect(result.raw == Data(latin + [UInt8](" 2.tar.gz".utf8)))
        #expect(result.display == "caf\u{FFFD} 2.tar.gz")

        let bare = name([0xFF, 0xFE]).numbered(2)
        #expect(bare.raw == Data([0xFF, 0xFE] + [UInt8](" 2".utf8)))
        #expect(bare.display == "\u{FFFD}\u{FFFD} 2")

        // An extension that is not UTF-8.
        let ending = name([UInt8]("a.".utf8) + [0xFF]).numbered(2)
        #expect(ending.raw == Data([UInt8]("a 2.".utf8) + [0xFF]))
        #expect(ending.display == "a 2.\u{FFFD}")
    }

    @Test func aDisplayDecodedByTheBackendStaysAsItIs() {
        let result = FileName(raw: Data(latin + [UInt8](".txt".utf8)), display: "café.txt").numbered(2)
        #expect(result.raw == Data(latin + [UInt8](" 2.txt".utf8)))
        #expect(result.display == "café 2.txt")

        let double = FileName(raw: Data(latin + [UInt8](".tar.zst".utf8)), display: "café.tar.zst").numbered(4)
        #expect(double.display == "café 4.tar.zst")

        let bare = FileName(raw: Data(latin), display: "café").numbered(2)
        #expect(bare.display == "café 2")

        // A combining mark after a dot makes one character of the two; the dot still counts.
        #expect(name("a.\u{301}b").numbered(2).display.unicodeScalars.elementsEqual("a 2.\u{301}b".unicodeScalars))
    }

    // transfers.md section 9.5: grouping by the case-folded, NFC-normalised name.
    @Test(arguments: [
        ("Readme.md", "README.md"),
        ("é", "e\u{301}"),
        ("É.txt", "e\u{301}.TXT"),
        ("ΟΔΟΣ", "οδος"),
        ("οδος", "οδοσ"),
        ("straße", "STRASSE"),
        ("same", "same"),
    ])
    func namesThatDifferInCaseOrUnicodeFormFoldAlike(first: String, second: String) {
        #expect(FoldedName(name(first)) == FoldedName(name(second)))
        #expect(Set([FoldedName(name(first)), FoldedName(name(second))]).count == 1)
    }

    @Test(arguments: [("a", "b"), ("e", "é"), ("name", "name "), ("a.txt", "a,txt")])
    func otherNamesFoldApart(first: String, second: String) {
        #expect(FoldedName(name(first)) != FoldedName(name(second)))
        #expect(!name(first).isEquivalent(to: name(second)))
    }

    @Test func aNameThatIsNotUTF8EqualsOnlyItself() {
        let lower = name(latin)
        let upper = name([UInt8]("CAF".utf8) + [0xE9])
        #expect(FoldedName(lower) == FoldedName(lower))
        #expect(FoldedName(lower) != FoldedName(upper))
        // Its lossy text is that of a name that is valid.
        let replaced = name("caf\u{FFFD}")
        #expect(FoldedName(lower) != FoldedName(replaced))
        #expect(lower.isEquivalent(to: lower))
        #expect(!lower.isEquivalent(to: upper))
        #expect(!lower.isEquivalent(to: replaced))
        #expect(!replaced.isEquivalent(to: lower))
        #expect(!name([0xFF]).isEquivalent(to: name([0xFE])))
    }

    @Test func equivalentNamesDifferOnlyInUnicodeForm() {
        #expect(name("é.txt").isEquivalent(to: name("e\u{301}.txt")))
        #expect(name("a").isEquivalent(to: name("a")))
        #expect(!name("É").isEquivalent(to: name("e\u{301}")))
        #expect(!name("Readme").isEquivalent(to: name("readme")))
    }
}
