import Foundation
import Testing
import VFS

@testable import LocalFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

@Suite(.tags(.unit, .local))
struct Unit_Local_RenameRelation {
    private static let composed = "\u{E9}"
    private static let decomposed = "e\u{301}"

    @Test(arguments: [false, true])
    func theSameNameOfTheSameItem(_ caseSensitive: Bool) {
        for names in [("a", "a"), (Self.composed, Self.decomposed)] {
            #expect(relation(names.0, names.1, caseSensitive: caseSensitive) == .sameName)
        }
        // Also of a directory, and of a file with more names elsewhere.
        #expect(
            relation("a", "a", item(isDirectory: true), item(isDirectory: true), caseSensitive: caseSensitive)
                == .sameName)
        #expect(relation("a", "a", item(links: 2), item(links: 2), caseSensitive: caseSensitive) == .sameName)
        let bytes = FileName(raw: Data([0xFF]))
        #expect(relation(bytes, bytes, caseSensitive: caseSensitive) == .sameName)
    }

    @Test func namesThatDifferOnlyInCase() {
        #expect(relation("readme.md", "README.md", caseSensitive: false) == .sameName)
        #expect(relation(Self.composed, Self.decomposed.uppercased(), caseSensitive: false) == .sameName)
        #expect(relation("readme.md", "README.md", caseSensitive: true) == .distinct)
        #expect(relation("a", "A", item(links: 2), item(links: 2), caseSensitive: true) == .hardLinks)
    }

    /// Their display texts are equal, with the same replacement character.
    @Test func namesThatAreNotTextAreComparedByTheirBytes() {
        let names = [FileName(raw: Data([0xFE])), FileName(raw: Data([0xFF]))]
        #expect(relation(names[0], names[1], caseSensitive: false) == .distinct)
    }

    @Test func twoNamesOfOneFile() {
        #expect(relation("a", "b", item(links: 2), item(links: 2)) == .hardLinks)
        #expect(relation("a", "a", item(links: 2), item(links: 2), sameDirectory: false) == .hardLinks)
    }

    /// Some volumes report zero or repeated numbers.
    @Test(arguments: [0, 7])
    func equalNumbersOfDifferentItems(_ inode: UInt8) {
        let file = item(inode: inode)
        let linked = item(inode: inode, links: 2)
        let directory = item(inode: inode, links: 2, isDirectory: true)
        #expect(relation("a", "b", file, file) == .distinct)
        #expect(relation("a", "b", linked, file) == .distinct)
        #expect(relation("a", "b", file, linked) == .distinct)
        #expect(relation("a", "b", directory, directory) == .distinct)
        #expect(relation("a", "b", linked, directory) == .distinct)
        #expect(relation("a", "b", directory, linked) == .distinct)
        #expect(relation("a", "a", file, file, sameDirectory: false) == .distinct)
    }

    @Test func differentItems() {
        #expect(relation("a", "a", item(inode: 7), item(inode: 8)) == .distinct)
        #expect(relation("a", "b", item(links: 2), item(device: 2, links: 2)) == .distinct)
        #expect(relation("a", "a", item(), nil) == .distinct)
    }

    private func relation(
        _ from: String, _ to: String, _ source: stat? = nil, _ target: stat? = nil, sameDirectory: Bool = true,
        caseSensitive: Bool = false
    ) -> RenameRelation {
        renameRelation(
            source: source ?? item(), target: source == nil ? item() : target, sameDirectory: sameDirectory,
            from: FileName(raw: Data(from.utf8)), to: FileName(raw: Data(to.utf8)), caseSensitive: caseSensitive)
    }

    private func relation(_ from: FileName, _ to: FileName, caseSensitive: Bool) -> RenameRelation {
        renameRelation(
            source: item(), target: item(), sameDirectory: true, from: from, to: to, caseSensitive: caseSensitive)
    }

    private func item(device: UInt8 = 1, inode: UInt8 = 7, links: UInt8 = 1, isDirectory: Bool = false) -> stat {
        var status = stat()
        status.st_dev = .init(device)
        status.st_ino = .init(inode)
        status.st_nlink = .init(links)
        status.st_mode = isDirectory ? S_IFDIR : S_IFREG
        return status
    }
}
