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
        purpose: CachePurpose = .preview, discardingChanges: Bool = false,
        cap: UInt64 = 100, from cache: FileCache, failing error: VFSError? = nil,
        whileAsked: @Sendable () throws -> Void = {}
    ) async throws -> CachedFile {
        let entry = Entry(
            name: FileName(raw: Data(name.utf8)), kind: .file, size: UInt64(size),
            modified: modified.map { Timestamp(seconds: $0, nanoseconds: 0, precision: .second, zoneKnown: true) },
            isHidden: false, backendSpecific: [:])
        let place = try place ?? location(name)
        return try await cache.fetch(place, for: purpose, discardingChanges: discardingChanges, cap: cap) {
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

        try await cache.remove(try place("b"), for: .preview)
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
                try await cache.remove(place, for: .preview)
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
        try await cache.remove(try location("a"), for: .edit)
        pass(days: 30)
        await cache.cleanUp()
        let again = try await fetch("a", size: 50, modified: 9, from: cache)

        #expect(again == CachedFile(path: edited.path, snapshot: edited.snapshot, hasUnsentChanges: true))
        #expect(FileManager.default.contents(atPath: edited.path) == changed)
    }

    @Test func anEditSavedWhileTheServerIsAskedStays() async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .edit, from: cache)
        let edited = Data("edited".utf8)
        let again = try await fetch("a", modified: 2, purpose: .edit, from: cache) {
            try edited.write(to: URL(filePath: file.path))
        }
        #expect(again == CachedFile(path: file.path, snapshot: file.snapshot, hasUnsentChanges: true))
        #expect(FileManager.default.contents(atPath: file.path) == edited)
    }

    /// The editor has it open, and a new file there would look like a save.
    @Test func aPreviewOfAFileThatIsEditedShowsTheEditCopy() async throws {
        let cache = makeCache()
        let copy = try await fetch("a", purpose: .edit, from: cache)
        #expect(try await fetch("a", modified: 2, from: cache) == copy)
        #expect(downloadCount == 1)
        try await fetch("a", modified: 2, purpose: .edit, from: cache)
        #expect(downloadCount == 2, "Editing starts with what the server has")
    }

    @Test(arguments: [CachePurpose.preview, .edit])
    func aFileStaysUntilItsLastPurposeIsGone(first: CachePurpose) async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .preview, from: cache)
        try await fetch("a", purpose: .edit, from: cache)
        try await cache.remove(try location("a"), for: first)
        try await cache.remove(try location("a"), for: first)
        #expect(isThere(file))
        try await cache.remove(try location("a"), for: first == .edit ? .preview : .edit)
        #expect(!isThere(file))
    }

    @Test func changesGoOnlyWhenTheyAreToBeDiscarded() async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .edit, from: cache)
        try await fetch("a", from: cache)
        try Data("edited".utf8).write(to: URL(filePath: file.path))
        try await cache.remove(try location("a"), for: .edit)
        try await cache.remove(try location("a"), for: .preview)
        #expect(isThere(file))
        try await cache.remove(try location("a"), for: .edit, discardingChanges: true)
        #expect(!isThere(file))
    }

    @Test(arguments: [nil, VFSError.connectionLost])
    func discardedChangesGoOnlyWhenTheNewFileIsThere(error: VFSError?) async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .edit, from: cache)
        let edited = Data("edited".utf8)
        try edited.write(to: URL(filePath: file.path))
        func discard() async throws -> CachedFile {
            try await fetch(
                "a", size: 20, modified: 2, purpose: .edit, discardingChanges: true, from: cache, failing: error)
        }

        if let error {
            await #expect(throws: error) { try await discard() }
            #expect(FileManager.default.contents(atPath: file.path) == edited)
            try await cache.remove(try location("a"), for: .edit)
            #expect(isThere(file), "The changes are still unsent")
        } else {
            let new = try await discard()
            #expect(new.path == file.path && new.snapshot.size == 20)
            #expect(FileManager.default.contents(atPath: file.path) == Data(count: 20))
            try await cache.remove(try location("a"), for: .edit)
            #expect(!isThere(file))
        }
    }

    /// The record names the new file before that takes its place, so that the file itself tells whether it has.
    @Test(arguments: [false, true])
    func aCrashWhileTheCopyIsReplacedLosesNothing(hasMoved: Bool) async throws {
        let cache = makeCache()
        // Without a date nothing but the record can tell.
        let file = URL(filePath: try await fetch("a", modified: nil, purpose: .edit, from: cache).path)
        let edited = Data("edited".utf8)
        try edited.write(to: file)
        let entry = file.deletingLastPathComponent().appending(path: "entry.json")
        func record() throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: Data(contentsOf: entry)) as? [String: Any])
        }
        var old = try record()
        try await fetch("a", size: 20, modified: nil, purpose: .edit, discardingChanges: true, from: cache)
        let new = try record()
        old["next"] = ["snapshot": new["snapshot"], "copy": new["copy"]]
        try JSONSerialization.data(withJSONObject: old).write(to: entry)
        let replacement = file.deletingLastPathComponent().appending(path: "replacement")
        if !hasMoved {
            try FileManager.default.moveItem(at: file, to: replacement)
            try edited.write(to: file)
        }

        let next = makeCache()
        await next.cleanUp()
        #expect(!FileManager.default.fileExists(atPath: replacement.path))
        #expect(FileManager.default.contents(atPath: file.path) == (hasMoved ? Data(count: 20) : edited))
        try await next.remove(try location("a"), for: .edit)
        #expect(FileManager.default.fileExists(atPath: file.path) == !hasMoved, "Only the edit is unsent")
    }

    @Test func aSaveDuringTheUploadStaysUnsent() async throws {
        let cache = makeCache()
        let file = try await fetch("a", purpose: .edit, from: cache)
        let url = URL(filePath: file.path)
        func stamp(_ date: Int64, _ text: String) throws -> Snapshot {
            try Data(text.utf8).write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: TimeInterval(date))], ofItemAtPath: file.path)
            return Snapshot(
                size: UInt64(text.utf8.count),
                modified: Timestamp(seconds: date, nanoseconds: 0, precision: .nanosecond, zoneKnown: true), etag: nil)
        }
        let first = try stamp(1000, "first")
        let second = try stamp(2000, "other")
        try await cache.noteUpload(of: try location("a"), sent: first, snapshot: first)
        try await cache.remove(try location("a"), for: .edit)
        #expect(isThere(file))
        try await cache.noteUpload(of: try location("a"), sent: second, snapshot: second)
        try await cache.remove(try location("a"), for: .edit)
        #expect(!isThere(file))
    }

    @Test func whatIsPreviewedAndEditedIsNotEvicted() async throws {
        let cache = makeCache()
        let file = try await fetch("a", size: 60, from: cache)
        try await fetch("a", size: 60, purpose: .edit, from: cache)
        try await fetch("b", size: 60, from: cache)
        #expect(isThere(file))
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
        try await cache.remove(try location("a"), for: .preview)
        try await cache.remove(try location("never"), for: .preview)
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
