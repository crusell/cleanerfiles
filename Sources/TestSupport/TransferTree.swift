import Foundation
import VFS

/// The tree that the transfers between two servers copy, and how it is compared.
extension FileSystem {
    /// 6 files and 3 folders below `tree`, which is made too.
    package func makeTransferTree(_ tree: VFSPath) async throws {
        let inner = try tree.appending("inner +%20&")
        for folder in [tree, inner, try inner.appending("deep"), try tree.appending("empty")] {
            try await createDirectory(folder)
        }
        let large = SeededContent(seed: 5).bytes(at: 0, count: (5 << 20) + 1)
        for (file, content) in [
            (try tree.appending("large"), large), (try tree.appending(".hidden"), Data("a".utf8)),
            (try inner.appending("nothing"), Data()), (try inner.appending("\u{1F600} #?'%&+"), Data("b\r\n".utf8)),
            (try inner.appending("deep").appending("c"), Data("c".utf8)),
            (try tree.appending(" space"), Data("d".utf8)),
        ] {
            try await writeFile(file, content)
        }
    }

    /// Every entry below `folder`, by the path below it.
    package func entries(below folder: VFSPath) async throws -> [String: (path: VFSPath, entry: Entry)] {
        var result: [String: (path: VFSPath, entry: Entry)] = [:]
        for entry in try await entries(folder) {
            let path = try folder.appending(entry.name)
            result[entry.name.display] = (path, entry)
            guard entry.kind == .directory else { continue }
            for (name, below) in try await entries(below: path) {
                result["\(entry.name.display)/\(name)"] = below
            }
        }
        return result
    }

    /// The content of each file and nil for each folder, by the path below `folder`.
    package func contents(below folder: VFSPath) async throws -> [String: Data?] {
        var result: [String: Data?] = [:]
        for (name, found) in try await entries(below: folder) {
            let content = found.entry.kind == .directory ? nil : try await readAll(found.path)
            result.updateValue(content, forKey: name)
        }
        return result
    }
}
