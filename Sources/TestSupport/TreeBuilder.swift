import Foundation
import Testing
import VFS

/// One entry of a tree description. A file's content is `SeededContent(seed:)`.
public struct TreeNode: Sendable, Equatable {
    public enum Content: Sendable, Equatable {
        case file(size: UInt64, seed: UInt64)
        case directory([TreeNode])
        case symlink(target: String)
    }

    public var name: FileName
    public var content: Content
    public var modified: Timestamp?

    public init(name: FileName, content: Content, modified: Timestamp? = nil) {
        self.name = name
        self.content = content
        self.modified = modified
    }

    public init(_ name: String, _ content: Content, modified: Timestamp? = nil) {
        self.init(name: FileName(raw: Data(name.utf8)), content: content, modified: modified)
    }
}

public enum TreeBuilder {
    private static let chunkSize: UInt64 = 1 << 20

    /// Creates the nodes in an existing directory. `modified` is applied to files only.
    public static func build(_ nodes: [TreeNode], in directory: VFSPath, on fileSystem: any FileSystem) async throws {
        var last: (seed: UInt64, content: SeededContent)?
        try await build(nodes, in: directory, on: fileSystem, last: &last)
    }

    /// `last` is the content of the last file: making one is slow, and neighbours often have the same seed.
    private static func build(
        _ nodes: [TreeNode], in directory: VFSPath, on fileSystem: any FileSystem,
        last: inout (seed: UInt64, content: SeededContent)?
    ) async throws {
        for node in nodes {
            let path = try directory.appending(node.name)
            switch node.content {
            case .file(let size, let seed):
                let content = if let last, last.seed == seed { last.content } else { SeededContent(seed: seed) }
                last = (seed, content)
                try await write(content, size: size, modified: node.modified, to: path, on: fileSystem)
            case .directory(let children):
                try await fileSystem.createDirectory(path)
                try await build(children, in: path, on: fileSystem, last: &last)
            case .symlink(let target):
                try await fileSystem.createSymlink(at: path, target: target)
            }
        }
    }

    private static func write(
        _ content: SeededContent, size: UInt64, modified: Timestamp?, to path: VFSPath, on fileSystem: any FileSystem
    ) async throws {
        let options = WriteOptions(mode: .create, expectedSize: size, modified: modified)
        let sink = try await fileSystem.openWrite(path, options: options)
        do {
            var offset: UInt64 = 0
            while offset < size {
                let count = min(chunkSize, size - offset)
                try await sink.write(content.bytes(at: offset, count: Int(count)))
                offset += count
            }
            try await sink.finish()
        } catch {
            await sink.abort()
            throw error
        }
    }

    /// A tree of files and directories, at most three levels deep, that depends only on the seed.
    public static func random(seed: UInt64) -> [TreeNode] {
        var generator = SeededGenerator(seed: seed)
        return nodes(depth: 0, using: &generator)
    }

    private static func nodes(depth: Int, using generator: inout SeededGenerator) -> [TreeNode] {
        let suffixes = ["", ".txt", " with space", "-é", "-🎈", "#%?&+"]
        let count = Int.random(in: (depth == 0 ? 1 : 0)...5, using: &generator)
        return (0..<count).map { index in
            // The index keeps the names of a directory apart, also without case.
            let name = "n\(index)" + suffixes[Int.random(in: suffixes.indices, using: &generator)]
            if depth < 2, Int.random(in: 0..<4, using: &generator) == 0 {
                return TreeNode(name, .directory(nodes(depth: depth + 1, using: &generator)))
            }
            let size = UInt64.random(in: 0...4096, using: &generator)
            let seconds = Int64.random(in: 0...2_000_000_000, using: &generator)
            return TreeNode(
                name, .file(size: size, seed: generator.next()),
                modified: Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true))
        }
    }

    /// Runs the property for each seed; a false result or a thrown error records an Issue whose text contains the seed.
    public static func checkProperty(
        seeds: Range<UInt64>, sourceLocation: SourceLocation = #_sourceLocation,
        _ property: @Sendable (_ seed: UInt64, _ tree: [TreeNode]) async throws -> Bool
    ) async {
        for seed in seeds {
            do {
                if try await !property(seed, random(seed: seed)) {
                    Issue.record("Property failed for seed \(seed)", sourceLocation: sourceLocation)
                }
            } catch {
                Issue.record("Property threw for seed \(seed): \(error)", sourceLocation: sourceLocation)
            }
        }
    }
}
