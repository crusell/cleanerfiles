import Foundation
import Testing
import VFS

@testable import TestSupport

/// `Tests/Servers/seed/seed.sh`, which gives every test server its files, must make the tree of `SeedTree`.
@Suite(.tags(.unit, .vfs))
struct Unit_VFS_SeedScript {
    private let fileSystem = DiskFileSystem()
    private let manager = FileManager.default

    private static let script = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Servers/seed/seed.sh").path

    private func seed(_ arguments: [String], quiet: Bool = false) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [Self.script] + arguments
        if quiet { process.standardError = FileHandle.nullDevice }
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Runs `body` with a new empty directory, and removes it, mode 000 directory and all.
    private func withRoot(_ body: (URL) async throws -> Void) async throws {
        let url = manager.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)")
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        defer {
            try? manager.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: url.appendingPathComponent("denied/directory").path)
            try? manager.removeItem(at: url)
        }
        try await body(url)
    }

    private func attribute(_ key: FileAttributeKey, _ path: String) throws -> Any? {
        try manager.attributesOfItem(atPath: path)[key]
    }

    private func expect(_ nodes: [TreeNode], at directory: VFSPath) async throws {
        let entries = try await fileSystem.entries(directory)
        let listed = Dictionary(uniqueKeysWithValues: entries.map { ($0.name.raw, $0) })
        let path = DiskFileSystem.filePath(directory)
        let names = Set(nodes.map(\.name.raw))
        #expect(Set(listed.keys).subtracting(names).isEmpty, "extra names in \(path)")
        #expect(names.subtracting(listed.keys).isEmpty, "missing names in \(path)")

        let fixed = Date(timeIntervalSince1970: 1_577_836_800)  // 2020-01-01 00:00 UTC
        for node in nodes {
            guard let entry = listed[node.name.raw] else { continue }
            let child = try directory.appending(node.name)
            let childPath = DiskFileSystem.filePath(child)
            switch node.content {
            case .file(let size, let seed):
                #expect(entry.kind == .file, "\(childPath)")
                #expect(entry.size == size, "\(childPath)")
                let content = SeededContent(seed: seed).bytes(at: 0, count: Int(size))
                #expect(manager.contents(atPath: childPath) == content, "\(childPath)")
            case .directory(let children):
                #expect(entry.kind == .directory, "\(childPath)")
                try await expect(children, at: child)
            case .symlink(let target):
                #expect(entry.kind == .symlink, "\(childPath)")
                try #expect(manager.destinationOfSymbolicLink(atPath: childPath) == target)
                continue  // not every `touch` can set the time of a link
            }
            let modified = try attribute(.modificationDate, childPath) as? Date
            #expect(modified == fixed, "\(childPath)")
        }
    }

    private func expectLayout(_ root: URL) async throws {
        let seed = root.appendingPathComponent("seed").path
        try await expect(SeedTree.nodes(symlinks: true), at: try DiskFileSystem.path(seed))

        let denied = root.appendingPathComponent("denied").path
        let modes = try ["", "/file", "/directory"].map { try attribute(.posixPermissions, denied + $0) as? Int }
        #expect(modes == [0o755, 0, 0])
        let names = try manager.contentsOfDirectory(atPath: denied).sorted()
        #expect(names == ["directory", "file"])
        let scratch = try manager.contentsOfDirectory(atPath: root.appendingPathComponent("scratch").path)
        #expect(scratch == [])
    }

    @Test func theTreeIsSeedTree() async throws {
        try await withRoot { root in
            try #require(try seed([root.path]) == 0)
            try #expect(manager.contentsOfDirectory(atPath: root.path).sorted() == ["denied", "scratch", "seed"])
            try await expectLayout(root)
        }
    }

    @Test func aSecondRunRestoresTheTreeAndLeavesTheRestAlone() async throws {
        try await withRoot { root in
            try #require(try seed([root.path]) == 0)

            func path(_ name: String) -> String { root.appendingPathComponent(name).path }
            try manager.removeItem(atPath: path("seed/size-1"))
            try manager.removeItem(atPath: path("seed/many/file-17"))
            try Data("added".utf8).write(to: URL(fileURLWithPath: path("seed/empty/added")))
            try Data("changed".utf8).write(to: URL(fileURLWithPath: path("seed/.hidden")))
            try manager.createDirectory(atPath: path("scratch/left"), withIntermediateDirectories: false)
            try Data("left".utf8).write(to: URL(fileURLWithPath: path("scratch/left/file")))
            try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: path("scratch/left"))
            try Data("beside".utf8).write(to: URL(fileURLWithPath: path("beside")))
            try manager.createDirectory(atPath: path("full/left"), withIntermediateDirectories: true)
            try Data("left".utf8).write(to: URL(fileURLWithPath: path("full/.file")))

            try #require(try seed([root.path]) == 0)
            try await expectLayout(root)
            #expect(manager.contents(atPath: path("beside")) == Data("beside".utf8))
            try #expect(manager.contentsOfDirectory(atPath: path("full")) == [])
        }
    }

    @Test func aMissingRootAndTheFileSystemRootAreRefused() async throws {
        try await withRoot { root in
            try #expect(seed([], quiet: true) != 0)
            try #expect(seed([""], quiet: true) != 0)
            try #expect(seed([root.appendingPathComponent("absent").path], quiet: true) != 0)
            try #expect(seed(["/"], quiet: true) != 0)
            try #expect(manager.contentsOfDirectory(atPath: root.path) == [])
        }
    }
}
