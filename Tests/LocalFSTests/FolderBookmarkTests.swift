#if canImport(Darwin)
    import Foundation
    import TestSupport
    import Testing
    import VFS

    @testable import LocalFS

    /// Made-up paths only: a test never puts anything in a Trash.
    @Suite(.tags(.unit, .local))
    struct Unit_Local_FolderBookmark {
        @Test(arguments: [
            ("/Users/a/.Trash/folder", "/Users/a/folder", true),
            ("/Users/a/.Trash/folder 12.00.00", "/Users/a/folder", true),
            ("/Users/a/.Trash/outer/folder", "/Users/a/outer/folder", true),
            ("/Volumes/b/.Trashes/501/folder", "/Volumes/b/folder", true),
            // Not a Trash.
            ("/Users/a/other/folder", "/Users/a/folder", false),
            ("/Users/a/Trash/folder", "/Users/a/folder", false),
            ("/Users/a/.Trashed/folder", "/Users/a/folder", false),
            // It was in a Trash already.
            ("/Users/a/.Trash/renamed", "/Users/a/.Trash/folder", false),
            ("/Volumes/b/.Trashes/501/renamed", "/Volumes/b/.Trashes/501/folder", false),
            // Taken out of a Trash.
            ("/Users/a/folder", "/Users/a/.Trash/folder", false),
        ])
        func aMoveIntoATrashIsRecognised(_ found: String, _ original: String, _ expected: Bool) throws {
            #expect(
                isMovedToTrash(try DiskFileSystem.path(found), from: try DiskFileSystem.path(original)) == expected)
        }
    }

    @Suite(.tags(.localDisk, .local), .serialized, DiskImageTrait([.apfs]))
    struct LocalDisk_Local_FolderBookmark {
        private let disk = DiskFileSystem()

        @Test func nothingHappened() async throws {
            let folder = try await makeDirectory("still")
            let bookmark = try await FolderBookmark(folder)
            #expect(await bookmark.locate() == .unchanged)
            // What happens in the folder does not move it.
            try await disk.writeFile(try folder.appending("file"), Data())
            #expect(await bookmark.locate() == .unchanged)
        }

        @Test func aRenamedFolderIsFound() async throws {
            let folder = try await makeDirectory("before")
            let after = try volume().appending("after")
            let bookmark = try await FolderBookmark(folder)
            try move(folder, to: after)
            #expect(await bookmark.locate() == .moved(to: after))
        }

        @Test func aFolderMovedIntoAnotherOneIsFound() async throws {
            let folder = try await makeDirectory("moving")
            let inside = try await makeDirectory("destination").appending("moving")
            let bookmark = try await FolderBookmark(folder)
            try move(folder, to: inside)
            #expect(await bookmark.locate() == .moved(to: inside))
        }

        @Test func aDeletedFolderIsGone() async throws {
            let folder = try await makeDirectory("deleted")
            let bookmark = try await FolderBookmark(folder)
            try await disk.remove(folder)
            #expect(await bookmark.locate() == .gone)
        }

        @Test func aFolderReplacedByAFileIsGone() async throws {
            let folder = try await makeDirectory("replaced")
            let bookmark = try await FolderBookmark(folder)
            try await disk.remove(folder)
            try await disk.writeFile(folder, Data("x".utf8))
            #expect(await bookmark.locate() == .gone)
        }

        @Test func aFolderOpenedThroughALinkIsFollowed() async throws {
            let folder = try await makeDirectory("linked")
            let link = try volume().appending("link to folder")
            try await disk.createSymlink(at: link, target: "linked")
            let bookmark = try await FolderBookmark(link)
            #expect(await bookmark.locate() == .unchanged)

            let renamed = try volume().appending("linked, renamed")
            try move(folder, to: renamed)
            #expect(await bookmark.locate() == .moved(to: renamed))
        }

        @Test func aFolderBehindALinkFurtherUpIsFollowed() async throws {
            let parent = try await makeDirectory("parent")
            let folder = try parent.appending("child")
            try await disk.createDirectory(folder)
            let link = try volume().appending("link to parent")
            try await disk.createSymlink(at: link, target: "parent")
            let bookmark = try await FolderBookmark(try link.appending("child"))
            #expect(await bookmark.locate() == .unchanged)

            let renamed = try parent.appending("child, renamed")
            try move(folder, to: renamed)
            #expect(await bookmark.locate() == .moved(to: renamed))
        }

        @Test func aMissingFolderAndAFileAreRefused() async throws {
            let directory = try await makeDirectory("refused")
            let missing = try directory.appending("missing")
            let file = try directory.appending("file")
            try await disk.writeFile(file, Data())
            await #expect(throws: VFSError.notFound(missing)) { try await FolderBookmark(missing) }
            await #expect(throws: VFSError.notADirectory(file)) { try await FolderBookmark(file) }
        }

        private func volume() throws -> VFSPath {
            try DiskFileSystem.path(try #require(DiskImages.current?.mountPoints[.apfs]))
        }

        private func makeDirectory(_ name: String) async throws -> VFSPath {
            let path = try volume().appending(name)
            try await disk.createDirectory(path)
            return path
        }

        private func move(_ from: VFSPath, to: VFSPath) throws {
            try FileManager.default.moveItem(
                atPath: DiskFileSystem.filePath(from), toPath: DiskFileSystem.filePath(to))
        }
    }
#endif
