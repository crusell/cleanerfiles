import Foundation
import VFS

/// The files and directories that every subject has from the start (`testing.md` section 1).
public enum SeedTree {
    struct File {
        let name: FileName
        let size: UInt64
        let seed: UInt64

        var content: Data { SeededContent(seed: seed).bytes(at: 0, count: Int(size)) }
        fileprivate var node: TreeNode { TreeNode(name: name, content: .file(size: size, seed: seed)) }
    }

    struct Link {
        let name: String
        let target: String

        fileprivate var node: TreeNode { TreeNode(name, .symlink(target: target)) }
    }

    static let emptyDirectory = "empty"
    static let manyDirectory = "many"
    static let manyNames = (0..<5_000).map { name("file-\($0)") }
    static let missing = "missing"  // not in the tree

    /// For C10.
    static let sizedFiles: [File] = [0, 1, 256 * 1024 - 1, 256 * 1024, 256 * 1024 + 1, 8 * 1024 * 1024].map {
        File(name: name("size-\($0)"), size: $0, seed: $0)
    }
    /// 256 KiB + 1 bytes: more than one chunk, and not a whole number of them.
    static let mediumFile = sizedFiles[4]
    static let largeFile = sizedFiles[5]
    static let hiddenFile = File(name: name(".hidden"), size: 16, seed: 1)

    static let goodLink = Link(name: "link-good", target: "size-1")
    static let danglingLink = Link(name: "link-dangling", target: missing)
    static let loopingLink = Link(name: "link-loop", target: "link-loop")

    /// The names of C32. The two forms of "é" have different prefixes, because some file systems treat them as equal.
    package static let specialNames: [FileName] = [
        "with some spaces", "-dash", ".dot", "hash#", "percent%41", "question?", "ampersand&", "plus+",
        "back\\slash", "single'quote", "double\"quote", String(repeating: "n", count: 200), "composed-\u{E9}",
        "decomposed-e\u{301}", "emoji-\u{1F600}",
    ].map(name)
    package static let namesDirectory = "names"
    /// One file for each special name, each with its own content.
    static let namedFiles = specialNames.enumerated().map { File(name: $1, size: 16, seed: 100 + UInt64($0)) }

    public static func nodes(symlinks: Bool) -> [TreeNode] {
        let many = manyNames.map { TreeNode(name: $0, content: .file(size: 1, seed: 0)) }
        let links = symlinks ? [goodLink, danglingLink, loopingLink].map(\.node) : []
        return [
            TreeNode(emptyDirectory, .directory([])),
            TreeNode(manyDirectory, .directory(many)),
            TreeNode(namesDirectory, .directory(namedFiles.map(\.node))),
            hiddenFile.node,
        ] + sizedFiles.map(\.node) + links
    }

    private static func name(_ text: String) -> FileName {
        FileName(raw: Data(text.utf8))
    }
}
