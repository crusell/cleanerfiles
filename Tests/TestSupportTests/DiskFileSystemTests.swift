import Foundation
import Testing
import VFS

@testable import TestSupport

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_DiskFileSystem {
    private let fileSystem = DiskFileSystem()

    /// Runs `body` with a new empty directory, and removes it with Foundation.
    private func withDirectory(_ body: (URL, VFSPath) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("disk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url, try DiskFileSystem.path(url.path))
    }

    @Test func pathsRoundTripByTheirBytes() throws {
        let path = try DiskFileSystem.path("/a/é b/c")
        #expect(path.components.map(\.display) == ["a", "é b", "c"])
        #expect(DiskFileSystem.filePath(path) == "/a/é b/c")
        #expect(try DiskFileSystem.path("/") == .root)
        #expect(DiskFileSystem.filePath(.root) == "/")
        #expect(throws: VFSError.nameInvalid("a/b")) { try DiskFileSystem.path("a/b") }
    }

    @Test func aBuiltTreeIsWhatFileManagerSees() async throws {
        let modified = Timestamp(seconds: 1_000_000, nanoseconds: 0, precision: .second, zoneKnown: true)
        let tree = [
            TreeNode("file", .file(size: 3 << 20, seed: 1), modified: modified),
            TreeNode("empty", .file(size: 0, seed: 2)),
            TreeNode("folder", .directory([TreeNode("é 🎈", .file(size: 10, seed: 3))])),
            TreeNode("link", .symlink(target: "file")),
        ]
        try await withDirectory { url, directory in
            try await TreeBuilder.build(tree, in: directory, on: fileSystem)

            let manager = FileManager.default
            #expect(try manager.subpathsOfDirectory(atPath: url.path).count == 5)
            let file = url.appendingPathComponent("file").path
            #expect(manager.contents(atPath: file) == SeededContent(seed: 1).bytes(at: 0, count: 3 << 20))
            let date = try manager.attributesOfItem(atPath: file)[.modificationDate] as? Date
            #expect(date == Date(timeIntervalSince1970: 1_000_000))
            #expect(manager.contents(atPath: url.appendingPathComponent("empty").path) == Data())
            let inner = url.appendingPathComponent("folder/é 🎈").path
            #expect(manager.contents(atPath: inner) == SeededContent(seed: 3).bytes(at: 0, count: 10))
            #expect(
                try manager.destinationOfSymbolicLink(atPath: url.appendingPathComponent("link").path) == "file")

            let listed = try await fileSystem.entries(directory)
            #expect(
                Dictionary(uniqueKeysWithValues: listed.map { ($0.name.display, $0.kind) }) == [
                    "file": .file, "empty": .file, "folder": .directory, "link": .symlink,
                ])
            let entry = try await fileSystem.stat(directory.appending("file"), followSymlinks: false)
            #expect(entry.name.display == "file")
            #expect(entry.size == 3 << 20)
        }
    }

    @Test func exclusiveCreateTruncateAndAbort() async throws {
        try await withDirectory { url, directory in
            let file = try directory.appending("file")
            try await fileSystem.writeFile(file, Data("one".utf8))
            await #expect(throws: VFSError.alreadyExists(file)) {
                try await fileSystem.writeFile(file, Data("two".utf8))
            }
            let path = url.appendingPathComponent("file").path
            #expect(FileManager.default.contents(atPath: path) == Data("one".utf8))
            try await fileSystem.writeFile(file, Data("2".utf8), options: WriteOptions(mode: .truncate))
            #expect(FileManager.default.contents(atPath: path) == Data("2".utf8))

            let aborted = try directory.appending("aborted")
            let sink = try await fileSystem.openWrite(aborted, options: WriteOptions(mode: .create))
            try await sink.write(Data("x".utf8))
            await sink.abort()
            #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("aborted").path))
        }
    }

    @Test func abortAfterFinishKeepsTheFile() async throws {
        try await withDirectory { url, directory in
            let sink = try await fileSystem.openWrite(
                directory.appending("file"), options: WriteOptions(mode: .create))
            try await sink.finish()
            await sink.abort()
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("file").path))
        }
    }

    @Test func removeTreeLeavesNothing() async throws {
        try await withDirectory { url, directory in
            let top = try directory.appending("top")
            try await fileSystem.createDirectory(top)
            try await TreeBuilder.build(TreeBuilder.random(seed: 4), in: top, on: fileSystem)
            // A link to a directory outside the tree is removed, not followed.
            try await fileSystem.createDirectory(directory.appending("kept"))
            try await fileSystem.writeFile(try directory.appending("kept").appending("file"), Data())
            try await fileSystem.createSymlink(at: top.appending("link"), target: "../kept")
            try await fileSystem.removeTree(top)
            #expect(try FileManager.default.subpathsOfDirectory(atPath: url.path).sorted() == ["kept", "kept/file"])
        }
    }

    @Test func errorsAreTyped() async throws {
        try await withDirectory { _, directory in
            let missing = try directory.appending("missing")
            await #expect(throws: VFSError.notFound(missing)) {
                try await fileSystem.stat(missing, followSymlinks: false)
            }
            let file = try directory.appending("file")
            try await fileSystem.writeFile(file, Data())
            await #expect(throws: VFSError.notADirectory(file)) { try await fileSystem.entries(file) }
            await #expect(throws: VFSError.directoryNotEmpty(directory)) { try await fileSystem.remove(directory) }
            let long = try directory.appending(String(repeating: "a", count: 300))
            await #expect(throws: VFSError.nameInvalid(long.components.last!.display)) {
                try await fileSystem.createDirectory(long)
            }
            await #expect(throws: VFSError.unsupported(operation: "openRead")) {
                _ = try await fileSystem.openRead(file, offset: 0)
            }
        }
    }

    @Test(.scratchDirectory(in: try! DiskFileSystem.path(NSTemporaryDirectory())) { DiskFileSystem() })
    func worksWithTheScratchDirectoryTrait() async throws {
        let scratch = try #require(ScratchDirectory.current)
        try await TreeBuilder.build(TreeBuilder.random(seed: 1), in: scratch.path, on: scratch.fileSystem)
        #expect(FileManager.default.fileExists(atPath: DiskFileSystem.filePath(scratch.path)))
    }
}
