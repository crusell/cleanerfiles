import Foundation
import TestSupport
import Testing
import VFS

/// One line for each entry: path, kind, content or target, and the time of files.
private func dump(_ fileSystem: any FileSystem, _ directory: VFSPath = .root) async throws -> [String] {
    var lines: [String] = []
    for try await batch in fileSystem.list(directory) {
        for entry in batch {
            let path = try directory.appending(entry.name)
            let name = path.components.map(\.display).joined(separator: "/")
            switch entry.kind {
            case .directory:
                lines.append("\(name)/")
                lines += try await dump(fileSystem, path)
            case .file:
                let content = try await fileSystem.readAll(path)
                lines.append("\(name) \(content.base64EncodedString()) \(String(describing: entry.modified))")
            case .symlink, .other:
                lines.append("\(name) -> \(entry.symlinkTarget ?? "")")
            }
        }
    }
    return lines
}

@Suite(.tags(.unit, .vfs))
struct Unit_VFS_TreeBuilder {
    @Test func buildsTheDescribedTree() async throws {
        let fs = InMemoryFileSystem()
        let stamp = Timestamp(seconds: 100, nanoseconds: 0, precision: .nanosecond, zoneKnown: true)
        let size = 2 * 1024 * 1024 + 3
        try await TreeBuilder.build(
            [
                TreeNode("big", .file(size: UInt64(size), seed: 7), modified: stamp),
                TreeNode("dir", .directory([TreeNode("empty", .file(size: 0, seed: 1))])),
                TreeNode("link", .symlink(target: "big")),
            ], in: .root, on: fs)

        let big = try VFSPath.root.appending("big")
        #expect(try await fs.readAll(big) == SeededContent(seed: 7).bytes(at: 0, count: size))
        #expect(try await fs.stat(big, followSymlinks: true).modified == stamp)
        let empty = try VFSPath.root.appending("dir").appending("empty")
        #expect(try await fs.stat(empty, followSymlinks: true).size == 0)
        let link = try VFSPath.root.appending("link")
        #expect(try await fs.stat(link, followSymlinks: false).symlinkTarget == "big")
    }

    @Test(arguments: [0, 1, 2, 3, 4] as [UInt64])
    func sameSeedBuildsTheSameTree(seed: UInt64) async throws {
        let first = TreeBuilder.random(seed: seed)
        let second = TreeBuilder.random(seed: seed)
        #expect(String(describing: first) == String(describing: second))
        #expect(!first.isEmpty)

        let one = InMemoryFileSystem()
        let two = InMemoryFileSystem()
        try await TreeBuilder.build(first, in: .root, on: one)
        try await TreeBuilder.build(second, in: .root, on: two)
        #expect(try await dump(one) == dump(two))
    }

    @Test func seedsGiveDifferentTrees() {
        #expect(Set((0..<20).map { String(describing: TreeBuilder.random(seed: $0)) }).count == 20)
    }

    @Test func holdingPropertyRecordsNothing() async {
        await TreeBuilder.checkProperty(seeds: 0..<5) { seed, tree in tree == TreeBuilder.random(seed: seed) }
    }

    @Test func failingPropertyPrintsItsSeed() async {
        await withKnownIssue {
            await TreeBuilder.checkProperty(seeds: 41..<43) { seed, _ in seed != 42 }
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("seed 42") }
        }
    }

    @Test func throwingPropertyPrintsItsSeed() async {
        await withKnownIssue {
            await TreeBuilder.checkProperty(seeds: 17..<18) { _, _ in throw VFSError.timedOut }
        } matching: { issue in
            issue.comments.contains { $0.rawValue.contains("seed 17") }
        }
    }
}
