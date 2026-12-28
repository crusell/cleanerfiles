import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// Part of the suite of the index, with files on the disk.
extension Unit_Archive_Index {
    @Suite final class Cache {
        private let folder: URL
        private let container: URL
        private let indexer: ArchiveIndexer

        init() throws {
            folder = FileManager.default.temporaryDirectory.appending(path: "archive-\(UUID().uuidString)")
            container = folder.appending(path: "a.tar")
            indexer = ArchiveIndexer(cache: IndexCache(directory: folder.appending(path: "cache")))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        private func write(_ archive: [UInt8], modified: Int = 1000) throws {
            // In place, so that the file number stays.
            if !FileManager.default.fileExists(atPath: container.path) { try Data().write(to: container) }
            let file = try FileHandle(forWritingTo: container)
            try file.truncate(atOffset: 0)
            try file.write(contentsOf: archive)
            try file.close()
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(modified))], ofItemAtPath: container.path)
        }

        private func open() async throws -> ArchiveIndex {
            let index = ArchiveIndex()
            try await indexer.fill(index, from: path(container.path))
            return index
        }

        private func cached() throws -> [URL] {
            try FileManager.default.contentsOfDirectory(
                at: indexer.cache.directory, includingPropertiesForKeys: nil)
        }

        /// Changes the content of the only cached index to that of another archive, so that its use shows.
        private func markCache() throws {
            let file = try #require(try cached().first)
            var data = try Data(contentsOf: file)
            let range = try #require(data.range(of: Data("name".utf8)))
            data.replaceSubrange(range, with: Data("kept".utf8))
            try data.write(to: file)
        }

        @Test func anUnchangedArchiveUsesTheCache() async throws {
            try write(tar(ustar("name")))
            #expect(try await open().paths() == ["name"])
            try markCache()
            #expect(try await open().paths() == ["kept"])
        }

        @Test func aNewSizeOrTimeRebuildsIt() async throws {
            try write(tar(ustar("name")))
            _ = try await open()
            try markCache()
            try write(tar(ustar("name")), modified: 1001)
            #expect(try await open().paths() == ["name"])
            try write(tar(ustar("name"), ustar("more")))
            #expect(try await open().paths() == ["name", "more"])
            #expect(try cached().count == 3)
        }

        @Test func everythingComesBack() async throws {
            let entries = [
                ZipEntry("dos"), ZipEntry("folder/file", extra: ZipEntry.extendedTime(1_500_000_000)),
                ZipEntry("../evil"), ZipEntry(bytes: [0x52, 0x84]), ZipEntry("folder/", mode: 0o40700),
                ZipEntry("old/child"), ZipEntry("old"), ZipEntry("dos", mode: 0o100600),
            ]
            let link = tar(
                ustar("a", content: [1]), ustar("link", type: "2", link: "a"), ustar("hard", type: "1", link: "a"),
                ustar("pipe", type: "6"))
            for archive in [zip(entries), link, [UInt8](try Fixtures.data("archives/unreadable-link.zip"))] {
                try write(archive)
                try? FileManager.default.removeItem(at: indexer.cache.directory)
                let built = try await open()
                let loaded = try await open()
                #expect(try built.tree().map(\.path) == loaded.tree().map(\.path))
                #expect(try built.tree().map(\.entry) == loaded.tree().map(\.entry))
                #expect(built.skippedEntries == loaded.skippedEntries)
                for name in try built.paths() where name.unicodeScalars.allSatisfy(\.isASCII) {
                    let (one, other) = (try built.item(at: path(name)), try loaded.item(at: path(name)))
                    #expect(one?.ordinal == other?.ordinal && one?.isReadable == other?.isReadable)
                }
            }
        }

        /// Every length, so that the cut falls into each part of a record once.
        /// Only a zip with local times depends on the time zone of the Mac.
        @Test(arguments: [true, false])
        func anotherTimeZoneRebuildsLocalTimes(isLocal: Bool) async throws {
            try write(zip([ZipEntry("name", extra: isLocal ? [] : ZipEntry.extendedTime(1_500_000_000))]))
            _ = try await open()
            try markCache()
            let file = try #require(try cached().first)
            var data = try Data(contentsOf: file)
            let zone = try #require(data.range(of: Data(TimeZone.current.identifier.utf8)))
            data[zone.lowerBound] ^= 1
            try data.write(to: file)
            #expect(try await open().paths() == [isLocal ? "name" : "kept"])
        }

        @Test func aTruncatedOrChangedCacheIsRebuilt() async throws {
            try write(tar(ustar("name"), ustar("folder/link", type: "2", link: "name")))
            let expected = try await open().paths()
            let file = try #require(try cached().first)
            let whole = try Data(contentsOf: file)
            for length in 0..<whole.count {
                try whole.prefix(length).write(to: file)
                #expect(try await open().paths() == expected)
            }
            // Written again after the last rebuild.
            #expect(try Data(contentsOf: file) == whole)
            // No change of one byte may stop the program.
            for place in whole.indices {
                var changed = whole
                changed[place] ^= 0xFF
                try changed.write(to: file)
                _ = try await open().children(of: .root, after: nil, limit: .max)
            }
            try whole.write(to: file)
            try markCache()
            try (Data(contentsOf: file) + [0]).write(to: file)
            #expect(try await open().paths() == expected)
        }

        @Test func namesInTheCacheAreChecked() {
            for name in ["", ".", "..", "a/b", "/", "a\0"] {
                #expect(!IndexTable.isName(Array(name.utf8)[...]))
            }
            #expect(IndexTable.isName(Array("...".utf8)[...]))
        }

        @Test func aCacheThatCannotBeWrittenIsNoError() async throws {
            try write(tar(ustar("name")))
            try Data().write(to: indexer.cache.directory)
            #expect(try await open().paths() == ["name"])
        }

        /// Entries share an owner in the index, but not in the file.
        @Test func anIndexThatIsTooLargeIsNotCached() async throws {
            try write(tar(ustar("name"), ustar("more")))
            let index = ArchiveIndex()
            let cache = IndexCache(directory: indexer.cache.directory, maximumSize: 100)
            try await ArchiveIndexer(cache: cache).fill(index, from: path(container.path))
            #expect(try index.paths() == ["name", "more"])
            #expect(!FileManager.default.fileExists(atPath: cache.directory.path))
        }

        @Test func anArchiveThatChangesMeanwhileIsNotCached() async throws {
            try write(tar(ustar("name")))
            let container = container
            try await indexer.fill(ArchiveIndex(), from: path(container.path)) {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: container.path)
            }
            #expect(!FileManager.default.fileExists(atPath: indexer.cache.directory.path))
        }

        @Test func aDamagedArchiveIsNotCached() async throws {
            try write(Array(tar(ustar("name"), ustar("b")).prefix(700)))
            await #expect(throws: VFSError.self) { try await open() }
            #expect(!FileManager.default.fileExists(atPath: indexer.cache.directory.path))
        }

        @Test func whatCannotBeOpenedHasItsError() async throws {
            let missing = try path(folder.path + "/missing")
            await #expect(throws: VFSError.notFound(missing)) {
                try await indexer.fill(ArchiveIndex(), from: missing)
            }
            let directory = try path(folder.path)
            await #expect(throws: VFSError.isADirectory(directory)) {
                try await indexer.fill(ArchiveIndex(), from: directory)
            }
            try write([])
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: container.path)
            let denied = try path(container.path)
            await #expect(throws: VFSError.permissionDenied(denied)) {
                try await indexer.fill(ArchiveIndex(), from: denied)
            }
            let pipe = folder.path + "/pipe"
            try #require(mkfifo(pipe, 0o600) == 0)
            await #expect(throws: VFSError.self) { try await indexer.fill(ArchiveIndex(), from: path(pipe)) }
        }

        /// Other file systems than APFS have names that are no UTF-8.
        @Test func aPathKeepsItsBytes() throws {
            let path = try VFSPath(components: [Data("d".utf8), Data([0x52, 0xE4])].map { FileName(raw: $0) })
            #expect(ArchiveFile.name(path) == [0x2F, 0x64, 0x2F, 0x52, 0xE4])
        }

        @Test func cancellingStopsTheReading() async throws {
            try write(tar((0..<20_000).flatMap { ustar("f\($0)") }))
            let started = AsyncStream<Void>.makeStream()
            let gate = DispatchSemaphore(value: 0)
            let task = Task { [indexer, container] in
                try await indexer.fill(ArchiveIndex(), from: path(container.path)) {
                    started.continuation.yield()
                    gate.wait()
                }
            }
            for await _ in started.stream { break }
            task.cancel()
            for _ in 0..<100 { gate.signal() }
            await #expect(throws: VFSError.cancelled) { try await task.value }
        }

        /// Little of a tar.bz2 unpacks to 6 GB of one entry: a header, and one part of 128 MiB again and again.
        @Test func cancellingStopsTheUnpacking() throws {
            func decoded(_ text: String) throws -> [UInt8] { [UInt8](try #require(Data(base64Encoded: text))) }
            let header = try decoded(
                "QlpoOTFBWSZTWalch5AAAB7bgMGCQABHAAAIYgCeEAgAIABUUwmmgNMQaGqemp6nqHoRi4BQCbxDuihRLAMoSoIMlqanKjO+7zreonPxdyRT"
                    + "hQkKlch5AA==")
            let zeros = try decoded(
                "QlpoOTFBWSZTWQ4J4t8BX45AAMAAAAggADCATUZCoCWpCoCXMUFZJlNZDgni3wFfjkAAwAAACCAAMIBNRkKgJakKgJcxQVkmU1mB85rjAUTn"
                    + "QADEAAAIIAAwzAUpplRUQmxVFRCeLuSKcKEhS4+oQg==")
            var input = ArchiveInput(header + Array(repeating: zeros, count: 48).joined())
            var questions = 0
            input.checkCancellation = {
                questions += 1
                if questions == 100 { throw VFSError.cancelled }
            }
            let reader = try ArchiveReader(input)
            #expect(try reader.next() != nil)
            #expect(throws: VFSError.cancelled) { try reader.next() }
        }
    }
}
