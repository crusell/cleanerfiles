import EngineProtocol
import Foundation
import Synchronization
import TestSupport
import Testing
import TransferEngine
import VFS

@testable import EngineService

@Suite(.tags(.unit))
final class Unit_Engine_Cache: Sendable {
    private let support = FileManager.default.temporaryDirectory.appending(path: "cfm-cache-\(UUID().uuidString)")
    private let connection = UUID()
    private let today = Mutex(Date(timeIntervalSince1970: 1_800_000_000))
    private let downloads = Mutex(0)

    deinit { try? FileManager.default.removeItem(at: support) }

    private func makeCache(freeSpace: UInt64 = .max) -> FileCache {
        var clock = EngineClock.system
        clock.date = { self.today.withLock { $0 } }
        return FileCache(directory: support.path(percentEncoded: false), clock: clock, freeSpace: { _ in freeSpace })
    }

    private func pass(days: Double) { today.withLock { $0 += days * 24 * 3_600 } }

    private func location(_ name: String) throws -> Location {
        Location(fileSystem: .connection(connection), path: try VFSPath.root.appending(FileName(raw: Data(name.utf8))))
    }

    /// `path` has components separated by slashes.
    private func location(_ path: String, on fileSystem: FileSystemID) throws -> Location {
        Location(
            fileSystem: fileSystem,
            path: try path.split(separator: "/").reduce(VFSPath.root) {
                try $0.appending(FileName(raw: Data($1.utf8)))
            })
    }

    private func member(_ path: String, of archive: String, on fileSystem: FileSystemID) throws -> Location {
        try location(path, on: .archive(container: try location(archive, on: fileSystem)))
    }

    /// Fetches a file of `size` bytes that the server changed at `modified`.
    @discardableResult
    private func fetch(
        _ name: String, at place: Location? = nil, size: Int = 10, modified: Int64? = 1,
        purpose: CachePurpose = .preview,
        cap: UInt64 = 100, from cache: FileCache, failing error: VFSError? = nil,
        whileAsked: @Sendable () throws -> Void = {}
    ) async throws -> CachedFile {
        let entry = Entry(
            name: FileName(raw: Data(name.utf8)), kind: .file, size: UInt64(size),
            modified: modified.map { Timestamp(seconds: $0, nanoseconds: 0, precision: .second, zoneKnown: true) },
            isHidden: false, backendSpecific: [:])
        let place = try place ?? location(name)
        return try await cache.fetch(place, for: purpose, cap: cap) {
            try whileAsked()
            return entry
        } download: { item in
            self.downloads.withLock { $0 += 1 }
            let path = "/" + item.destination!.path.components.map(\.display).joined(separator: "/")
            try Data(count: size).write(to: URL(filePath: path))
            if let error { throw error }
        }
    }

    private func isThere(_ file: CachedFile) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    private var downloadCount: Int { downloads.withLock { $0 } }

    @Test func theFolderIsNamedByConnectionAndPathAndIsPrivate() async throws {
        let file = URL(filePath: try await fetch("a.txt", from: makeCache()).path)
        let folder = file.deletingLastPathComponent()
        #expect(file.lastPathComponent == "a.txt")
        #expect(folder.lastPathComponent.wholeMatch(of: /[0-9a-f]{32}/) != nil)
        #expect(folder.deletingLastPathComponent().lastPathComponent == connection.uuidString)
        #expect(folder.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Remote")
        for (url, mode) in [(folder, 0o700), (folder.appending(path: "entry.json"), 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            #expect(attributes[.posixPermissions] as? Int == mode)
        }
    }

    /// A copy is found by the name of its folder, so that of a file of a connection stays what it was.
    @Test func theFolderOfAFileOfAConnectionKeepsItsName() async throws {
        let place = try location("docs/a.txt", on: .connection(connection))
        let file = URL(filePath: try await fetch("a.txt", at: place, from: makeCache()).path)
        #expect(file.deletingLastPathComponent().lastPathComponent == "f238fe284c35edf8147efd7e6f091691")
    }

    @Test(arguments: [false, true])
    func aMemberOfAnArchiveLiesWithTheFilesOfItsServerOrOfTheMac(isLocal: Bool) async throws {
        let place = try member("docs/a.txt", of: "box.zip", on: isLocal ? .local : .connection(connection))
        let cache = makeCache()
        let cached = try await fetch("a.txt", at: place, from: cache)
        let file = URL(filePath: cached.path)
        let folder = file.deletingLastPathComponent()
        let owner = folder.deletingLastPathComponent()
        #expect(isThere(cached))
        #expect(file.lastPathComponent == "a.txt")
        #expect(folder.lastPathComponent.wholeMatch(of: /[0-9a-f]{32}/) != nil)
        #expect(owner.lastPathComponent == (isLocal ? "Mac" : connection.uuidString))
        #expect(owner.deletingLastPathComponent().lastPathComponent == "Remote")
        for (url, mode) in [(owner, 0o700), (folder, 0o700), (folder.appending(path: "entry.json"), 0o600)] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))
            #expect(attributes[.posixPermissions] as? Int == mode)
        }

        try await fetch("a.txt", at: place, from: cache)
        #expect(downloadCount == 1)
        try await fetch("a.txt", at: place, modified: 2, from: cache)
        try await fetch("a.txt", at: place, size: 11, modified: 2, from: cache)
        #expect(downloadCount == 3)
    }

    @Test func noTwoMembersAndNoFileOfTheServerShareAFolder() async throws {
        let server = FileSystemID.connection(connection)
        let places = try [
            location("a.txt", on: server),
            location("box.zip/a.txt", on: server),
            member("a.txt", of: "box.zip", on: server),
            member("sub/a.txt", of: "box.zip", on: server),
            member("a.txt", of: "other.zip", on: server),
            member("a.txt", of: "box.zip", on: .local),
            // Only where the path of the archive ends is different.
            member("c/a.txt", of: "b", on: server),
            member("a.txt", of: "b/c", on: server),
        ]
        let cache = makeCache()
        var folders: Set<String> = []
        for place in places {
            let file = URL(filePath: try await fetch("a.txt", at: place, cap: 1_000, from: cache).path)
            folders.insert(file.deletingLastPathComponent().path(percentEncoded: false))
        }
        #expect(folders.count == places.count)
        #expect(downloadCount == places.count)
    }

    @Test(arguments: [false, true])
    func aPreviewOfAMemberIsRemovedLikeAnyOther(isLocal: Bool) async throws {
        let container: FileSystemID = isLocal ? .local : .connection(connection)
        func place(_ name: String) throws -> Location { try member(name, of: "box.zip", on: container) }
        let cache = makeCache()

        let a = try await fetch("a", at: place("a"), size: 60, from: cache)
        pass(days: 1)
        let b = try await fetch("b", at: place("b"), size: 60, from: cache)
        #expect(!isThere(a) && isThere(b))

        try await cache.remove(try place("b"))
        #expect(!isThere(b))

        let old = try await fetch("old", at: place("old"), from: cache)
        pass(days: 4)
        let new = try await fetch("new", at: place("new"), from: cache)
        pass(days: 3.5)
        await makeCache().cleanUp()
        #expect(!isThere(old) && isThere(new))
    }

    @Test func aLocalFileAndAnArchiveInAnArchiveAreUnsupported() async throws {
        let cache = makeCache()
        var places = [try location("a.txt", on: .local)]
        for container in [.local, FileSystemID.connection(connection)] {
            let inner = try member("inner.zip", of: "box.zip", on: container)
            places.append(try location("a.txt", on: .archive(container: inner)))
        }
        for place in places {
            await #expect(throws: VFSError.unsupported(operation: "fetchToCache")) {
                try await fetch("a.txt", at: place, from: cache)
            }
            await #expect(throws: VFSError.unsupported(operation: "fetchToCache")) {
                try await cache.remove(place)
            }
        }
        #expect(downloadCount == 0)
        #expect(!FileManager.default.fileExists(atPath: support.path(percentEncoded: false)))
    }

    @Test func onlyAChangedFileIsDownloadedAgain() async throws {
        let cache = makeCache()
        try await fetch("a", from: cache)
        try await fetch("a", from: cache)
        #expect(downloadCount == 1)
        try await fetch("a", modified: 2, from: cache)
        try await fetch("a", size: 11, modified: 2, from: cache)
        #expect(downloadCount == 3)
    }

    @Test func aFileWithoutADateIsAlwaysDownloaded() async throws {
        let cache = makeCache()
        try await fetch("a", modified: nil, from: cache)
        try await fetch("a", modified: nil, from: cache)
        #expect(downloadCount == 2)
    }

    @Test func theOneNotUsedForLongestGoesFirst() async throws {
        let cache = makeCache()
        let a = try await fetch("a", size: 40, from: cache)
        pass(days: 1)
        let b = try await fetch("b", size: 40, from: cache)
        pass(days: 1)
        try await fetch("a", size: 40, from: cache)
        let c = try await fetch("c", size: 40, from: cache)
        #expect(isThere(a) && !isThere(b) && isThere(c))
    }

    @Test func anEditedCopyWithUnsentChangesIsNeverTouched() async throws {
        let cache = makeCache()
        let edited = try await fetch("a", size: 40, purpose: .edit, from: cache)
        let changed = Data("changed".utf8)
        try changed.write(to: URL(filePath: edited.path))

        try await fetch("b", size: 90, from: cache)
        try await fetch("c", size: 99, from: cache)
        try await cache.remove(try location("a"))
        pass(days: 30)
        await cache.cleanUp()
        let again = try await fetch("a", size: 50, modified: 9, from: cache)

        #expect(again == edited)
        #expect(FileManager.default.contents(atPath: edited.path) == changed)
    }

    @Test func anEditSavedWhileTheServerIsAskedStays() async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .edit, from: cache)
        let edited = Data("edited".utf8)
        let again = try await fetch("a", modified: 2, from: cache) {
            try edited.write(to: URL(filePath: file.path))
        }
        #expect(again == file)
        #expect(FileManager.default.contents(atPath: file.path) == edited)
    }

    @Test func aPreviewOfAFileThatIsEditedKeepsItAnEditCopy() async throws {
        let cache = makeCache()
        try await fetch("a", purpose: .edit, from: cache)
        let file = try await fetch("a", modified: 2, from: cache)
        #expect(downloadCount == 2)
        let edited = Data("edited".utf8)
        try edited.write(to: URL(filePath: file.path))
        try await cache.remove(try location("a"))
        #expect(FileManager.default.contents(atPath: file.path) == edited)
    }

    @Test func theStartRemovesWhatWasNotUsedForSevenDays() async throws {
        let old = try await fetch("old", from: makeCache())
        pass(days: 4)
        let new = try await fetch("new", from: makeCache())
        pass(days: 3.5)
        await makeCache().cleanUp()
        #expect(!isThere(old) && isThere(new))
    }

    @Test func theStartRemovesHalfADownload() async throws {
        let file = URL(filePath: try await fetch("a", from: makeCache()).path)
        let folder = file.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: String(repeating: "0", count: 32))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(count: 3).write(to: folder.appending(path: ".b.cfmpart"))
        await makeCache().cleanUp()
        #expect(!FileManager.default.fileExists(atPath: folder.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: file.path(percentEncoded: false)))
    }

    @Test func aFileLargerThanTheCapNeedsAGibibyteMore() async throws {
        #expect(isThere(try await fetch("a", size: 200, from: makeCache(freeSpace: 200 + (1 << 30)))))
        await #expect(throws: VFSError.insufficientSpace) {
            try await fetch("b", size: 200, from: makeCache(freeSpace: 199 + (1 << 30)))
        }
    }

    @Test func aFailedDownloadLeavesNothing() async throws {
        let cache = makeCache()
        await #expect(throws: VFSError.connectionLost) {
            try await fetch("a", from: cache, failing: .connectionLost)
        }
        let root = support.appending(path: "Remote").path(percentEncoded: false)
        #expect(try FileManager.default.subpathsOfDirectory(atPath: root).isEmpty)
    }

    @Test func aFileWithTheNameOfTheRecordKeepsItsContent() async throws {
        let cache = makeCache()
        for name in ["entry.json", "Entry.JSON", "entry-record.json"] {
            let file = try await fetch(name, size: 7, from: cache)
            #expect(FileManager.default.contents(atPath: file.path) == Data(count: 7))
            let before = downloadCount
            try await fetch(name, size: 7, from: cache)
            #expect(downloadCount == before)
        }
    }

    @Test func aRemovedFileIsGone() async throws {
        let cache = makeCache()
        let file = try await fetch("a", from: cache)
        try await cache.remove(try location("a"))
        try await cache.remove(try location("never"))
        #expect(!isThere(file))
    }

    @Test func twoRequestsForOneFileDownloadItOnce() async throws {
        let cache = makeCache()
        async let one = fetch("a", from: cache)
        async let two = fetch("a", from: cache)
        #expect(try await one == two)
        #expect(downloadCount == 1)
    }

    @Test func aFolderThatCannotBeMadeIsReported() async throws {
        try Data().write(to: support)
        await #expect(throws: CacheUnavailable.self) { try await fetch("a", from: makeCache()) }
    }
}
