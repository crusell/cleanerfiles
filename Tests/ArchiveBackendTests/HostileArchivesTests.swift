import Compression
import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// What the index says of one entry.
private struct Row: Equatable {
    var path: String
    var kind: Entry.Kind
    var size: UInt64?
    var target: String?
    var mode: UInt16?

    init(_ path: String, _ kind: Entry.Kind, size: UInt64? = nil, target: String? = nil, mode: UInt16) {
        (self.path, self.kind, self.size, self.target, self.mode) = (path, kind, size, target, mode)
    }

    init(_ path: String, _ entry: Entry) {
        (self.path, kind, size, target) = (path, entry.kind, entry.size, entry.symlinkTarget)
        mode = entry.permissions?.mode
    }
}

private func rows(_ index: ArchiveIndex) throws -> [Row] { try index.tree().map { Row($0.path, $0.entry) } }

private let binary = (0..<200_000).map { UInt8(truncatingIfNeeded: $0 &* 31) }

@Suite(.timeLimit(.minutes(5))) struct Unit_Archive_HostileBuilders {
    @Test(arguments: HostileFormat.allCases)
    func harmlessEntriesAreIndexedAsBuilt(format: HostileFormat) throws {
        let archive = hostileArchive(
            [
                .folder("d"), .file("d/file", Array("content".utf8), mode: 0o755), .file("empty"),
                .link("d/link", to: "file"), .link("out", to: "../../outside"), .link("root", to: "/etc/evil"),
            ], as: format)
        let index = try index(archive)
        #expect(
            try rows(index) == [
                Row("d", .directory, mode: 0o755), Row("d/file", .file, size: 7, mode: 0o755),
                Row("d/link", .symlink, target: "file", mode: 0o755), Row("empty", .file, size: 0, mode: 0o644),
                Row("out", .symlink, target: "../../outside", mode: 0o755),
                Row("root", .symlink, target: "/etc/evil", mode: 0o755),
            ])
        #expect(index.skippedEntries == 0)
    }

    @Test(arguments: HostileFormat.allCases)
    func namesThatLeadOutAreSkippedOrBelowTheRoot(format: HostileFormat) throws {
        let index = try index(
            hostileArchive(
                [
                    .file("../../evil", [1]), .file("a/../../evil", [1]), .folder("../up"), .link("../link", to: "x"),
                    .file("/etc/evil", [1]), .file("ok", [1]),
                ], as: format))
        #expect(try index.paths() == ["etc", "etc/evil", "ok"])
        #expect(index.skippedEntries == 4)
    }

    @Test(arguments: HostileFormat.allCases)
    func theSameNameTwiceGivesTheLaterEntry(format: HostileFormat) throws {
        let fillers = (0..<1000).map { HostileEntry.file("filler-\($0)") }
        let index = try index(
            hostileArchive([.file("twice", [1])] + fillers + [.file("twice", [2, 3])], as: format))
        let tree = try index.tree()
        #expect(tree.count == 1001)
        #expect(tree.last?.path == "twice")
        #expect(tree.last?.entry.size == 2)
    }

    /// The later of a link and a file below it wins, so the order is kept.
    @Test(arguments: HostileFormat.allCases)
    func aLinkAndAFileBelowItKeepTheirOrder(format: HostileFormat) throws {
        let link = HostileEntry.link("x", to: "../outside")
        let file = HostileEntry.file("x/file", [1])
        #expect(try index(hostileArchive([link, file], as: format)).paths() == ["x", "x/file"])
        #expect(
            try rows(index(hostileArchive([file, link], as: format))) == [
                Row("x", .symlink, target: "../outside", mode: 0o755)
            ])
    }

    @Test(arguments: HostileFormat.allCases)
    func theContentReadsBackByteForByte(format: HostileFormat) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "hostile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let container = folder.appending(path: "a")
        let files = [("d/binary", binary), ("empty", []), ("text", Array("content".utf8))]
        try Data(
            hostileArchive([.folder("d")] + files.map { .file($0.0, $0.1) } + [.link("l", to: "text")], as: format)
        ).write(to: container)
        let location = Location(fileSystem: .local, path: try DiskFileSystem.path(container.path))
        let archive = try ArchiveFS(
            container: location, file: location.path, cache: folder.appending(path: "cache"),
            needCredential: { _ in throw VFSError.cancelled })
        for (name, content) in files {
            #expect(try await archive.readAll(path(name)) == Data(content), "\(name)")
        }
        #expect(try await archive.readAll(path("l")) == Data("content".utf8))
    }

    // MARK: - The entry that claims another size

    @Test func theForgedEntryHasTheDeclaredSizeInTheIndex() throws {
        let index = try index(forgedSizeZip)
        #expect(try index.paths() == ["bomb"])
        #expect(try index.tree().first?.entry.size == 1024)
    }

    /// Unpacked a little at a time, so that little memory is used.
    @Test func theForgedEntryHoldsFourGiB() throws {
        var rest = ArraySlice(fourGiBOfZeros)
        let filter = try InputFilter(.decompress, using: .zlib) { (count: Int) -> Data? in
            let part = rest.prefix(count)
            rest = rest.dropFirst(count)
            return part.isEmpty ? nil : Data(part)
        }
        var total = 0
        var isAllZero = true
        while let part = try filter.readData(ofLength: 1 << 20) {
            total += part.count
            // Every byte of the start, and one of each later part.
            isAllZero = isAllZero && (total <= 8 << 20 ? part.allSatisfy { $0 == 0 } : part.first == 0)
        }
        #expect(total == 1 << 32)
        #expect(isAllZero)
    }

    /// libarchive unpacks it past the declared size and refuses it, so the stream is more than the headers say.
    @Test func readingTheForgedEntryFindsMoreThanDeclared() throws {
        try LibArchive.withUTF8Locale {
            let reader = try ArchiveReader(ArchiveInput(forgedSizeZip))
            _ = try #require(try reader.next())
            var block = [UInt8](repeating: 0, count: 1025)
            #expect {
                _ = try block.withUnsafeMutableBytes { try reader.read(into: $0) }
            } throws: { error in
                guard case .protocolViolation(let detail) = error as? VFSError else { return false }
                return detail.contains("larger than the declared entry size")
            }
        }
    }
}
