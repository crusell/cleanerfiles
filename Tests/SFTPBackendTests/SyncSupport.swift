import EngineProtocol
import Foundation
import LocalFS
import SyncEngine
import TestSupport
import Testing
import VFS

@testable import TransferEngine

/// Two folders on real file systems, which a sync compares and carries out as the engine does.
struct SyncedFolders: Sendable {
    struct Folder: Sendable {
        let side: TransferSide
        let root: VFSPath

        var location: Location { Location(fileSystem: side.files.id, path: root) }
        func held() async throws -> Tree { try await side.files.held(below: root) }
    }

    /// What one-way and Mirror copy from. Two-way has no source, and only the trees are named after it.
    let source: Folder
    let destination: Folder
    /// `.rightToLeft` puts the source on the right.
    let direction: SyncSpec.Direction
    /// A folder that is not there yet.
    let journal: URL

    private func spec(_ mode: SyncSpec.Mode) -> SyncSpec {
        let (left, right) = direction == .leftToRight ? (source, destination) : (destination, source)
        // Never with the Trash: on a local side it would be the real one of the user.
        return SyncSpec(
            left: left.location, right: right.location, mode: mode, direction: direction,
            exclude: SeededTrees.excludedPatterns, trashLocalDeletions: false)
    }

    private func build(_ trees: SeededTrees) async throws {
        try await TreeBuilder.build(trees.source, in: source.root, on: source.side.files)
        try await TreeBuilder.build(trees.destination, in: destination.root, on: destination.side.files)
    }

    private func compare(_ spec: SyncSpec) async throws -> TreeComparison.Result {
        let (left, right) =
            direction == .leftToRight ? (source.side, destination.side) : (destination.side, source.side)
        return try await TreeComparison(spec: spec, left: left.files, right: right.files)
            .run(id: UUID(), createdAt: Date())
    }

    /// Carries out the plan as one job of a real queue, which has to complete. Returns the items of the job.
    private func execute(_ plan: TreeComparison.Result) async throws -> [JobItem] {
        let job = try SyncExecution.job(
            for: plan.plan, entries: plan.entries,
            spec: JobSpec(operation: .syncExecution(plan: plan.plan.id, overrides: [])))
        // No choice of the performer: without this one nothing is looked at again.
        let transfers = try await Transfers.open(
            journal: journal, sides: [source.side, destination.side], performer: SyncPerformer())
        var items: [JobItem] = []
        try await withCleanup {
            let id = try await transfers.submit(job.spec, items: job.items, sync: plan.plan.spec)
            try await transfers.wait(for: .completed, of: id, within: .seconds(90))
            items = try await transfers.items(of: id)
        } cleanup: {
            _ = await transfers.end()
        }
        return items
    }

    /// Makes the trees, syncs them and expects what the mode leaves on both sides, and nothing more to do.
    func expectSynced(_ trees: SeededTrees, _ mode: SyncSpec.Mode) async throws {
        try await build(trees)
        let items = try await execute(try await compare(spec(mode)))

        #expect(items.filter { $0.state != .done }.map { "\(describe($0)): \($0.state) \($0.warnings)" } == [])
        let expected = trees.expected(mode)
        #expect(try await differences(source.held(), expected.source) == [], "source")
        #expect(try await differences(destination.held(), expected.destination) == [], "destination")
        try await expectNothingToDo(mode)
    }

    /// A Mirror that copies, overwrites and deletes files without a date of their own, for a server that sets none.
    func expectNewFilesMirrored() async throws {
        func file(_ name: String, _ size: UInt64, seed: UInt64) -> TreeNode {
            TreeNode(name, .file(size: size, seed: seed))
        }
        let nodes = [
            file("new.txt", 300, seed: 1), file("changed.txt", 200, seed: 2),
            TreeNode("folder", .directory([file("large", (1 << 20) + 1, seed: 3)])),
        ]
        try await TreeBuilder.build(nodes, in: source.root, on: source.side.files)
        try await TreeBuilder.build(
            [file("changed.txt", 100, seed: 4), file("gone.txt", 50, seed: 5)], in: destination.root,
            on: destination.side.files)
        let expected = try await source.held()
        #expect(expected.count == 4)

        let items = try await execute(try await compare(spec(.mirror)))

        #expect(items.filter { $0.state != .done }.map { "\(describe($0)): \($0.state) \($0.warnings)" } == [])
        #expect(try await differences(source.held(), expected) == [], "source")
        #expect(try await differences(destination.held(), expected) == [], "destination")
        try await expectNothingToDo(.mirror)
    }

    private func expectNothingToDo(_ mode: SyncSpec.Mode) async throws {
        let again = try await compare(spec(mode))
        #expect(
            again.entries.filter { $0.action != .skip || $0.isConflict }.map {
                "\(path($0.relativePath)): \($0.action) \($0.reason)"
            } == [])
    }

    /// Between the comparison and the run of a Mirror, one file that it would delete and one that it would overwrite
    /// get other content.
    func expectChangedEntriesToBeSkipped(_ trees: SeededTrees) async throws {
        try await build(trees)
        let plan = try await compare(spec(.mirror))
        let changed = [SeededTrees.onlyInDestination, SeededTrees.newerInSource]
        var expected = trees.expected(.mirror).destination
        for name in changed {
            let file = try destination.root.appending(FileName(raw: Data(name.utf8)))
            let content = Data("changed after the comparison".utf8)
            try await destination.side.files.remove(file)
            try await destination.side.files.writeFile(file, content)
            expected[name] = .file(content)
        }

        let items = try await execute(plan)

        let skipped = items.filter { $0.state == .skipped }
        #expect(skipped.map { describe($0) }.sorted() == changed.sorted())
        #expect(skipped.allSatisfy { $0.warnings == [SkipReason.changedSinceComparison.rawValue] })
        #expect(items.allSatisfy { $0.state == .done || $0.state == .skipped })
        #expect(try await differences(destination.held(), expected) == [], "destination")
        #expect(try await differences(source.held(), trees.expected(.mirror).source) == [], "source")
    }

    /// The path below the root that the item comes from.
    private func describe(_ item: JobItem) -> String {
        guard let location = item.source else { return "?" }
        let root = location.fileSystem == source.side.files.id ? source.root : destination.root
        return path(Array(location.path.components.dropFirst(root.components.count)))
    }

    private func path(_ names: [FileName]) -> String { names.map(\.display).joined(separator: "/") }
}

/// What is at a path below a root.
enum Held: Equatable, Sendable {
    case folder
    case file(Data)
    case link(to: String)
}

typealias Tree = [String: Held]

/// The paths that are not the same in both.
private func differences(_ first: Tree, _ second: Tree) -> [String] {
    Set(first.keys).union(second.keys).filter { first[$0] != second[$0] }.sorted()
}

extension FileSystem {
    /// Everything below `folder`, by the path below it. Links are not followed.
    fileprivate func held(below folder: VFSPath) async throws -> Tree {
        var result = Tree()
        for entry in try await entries(folder) {
            let path = try folder.appending(entry.name)
            let name = entry.name.display
            switch entry.kind {
            case .directory:
                result[name] = .folder
                for (below, held) in try await held(below: path) { result["\(name)/\(below)"] = held }
            case .symlink:
                result[name] = .link(to: try await stat(path, followSymlinks: false).symlinkTarget ?? "?")
            case .file, .other:
                result[name] = .file(try await readAll(path))
            }
        }
        return result
    }
}

extension TransferSide {
    /// As the pools of the engine have it.
    static var local: TransferSide {
        TransferSide(
            files: LocalFS(),
            status: SessionStatus(
                isConnected: true, transferSlots: nil, canResumeRead: true, canResumeWrite: true, canRemoveMany: false)
        ) {
            TransferSession(fileSystem: LocalFS()) {}
        }
    }
}

/// The two trees of a run, which depend only on the seed and the mode.
struct SeededTrees: Sendable {
    /// `*.log` is a file and `cache` a folder on both sides.
    static let excludedPatterns = ["*.log", "cache"]
    static let onlyInDestination = "only-destination.txt"
    static let newerInSource = "newer-in-source.txt"
    private static let newerInDestination = "newer-in-destination.txt"

    let source: [TreeNode]
    let destination: [TreeNode]

    /// Trees of the caller's own.
    init(source: [TreeNode], destination: [TreeNode]) {
        self.source = source
        self.destination = destination
    }

    /// A link is made only where the server can make one. Only a Mirror has a file against a folder, because that is a
    /// conflict in the other modes.
    init(seed: UInt64, mode: SyncSpec.Mode, sourceLink: Bool, destinationLink: Bool) {
        var generator = SeededGenerator(seed: seed)
        /// With content of its own.
        func file(_ name: String, size: UInt64? = nil, newer: Bool = false) -> TreeNode {
            let size = size ?? UInt64.random(in: 1...4096, using: &generator)
            // 2001 and 2010.
            let seconds: Int64 = newer ? 1_262_304_000 : 981_173_106
            return TreeNode(
                name, .file(size: size, seed: generator.next()),
                modified: Timestamp(seconds: seconds, nanoseconds: 0, precision: .second, zoneKnown: true))
        }
        func folder(_ name: String, _ children: [TreeNode]) -> TreeNode { TreeNode(name, .directory(children)) }
        let link = TreeNode.Content.symlink(target: "same.txt")

        let common = [
            file("same.txt"),
            folder("shared", [file("same"), folder("deeper", [file("same")]), folder("empty", [])]),
            folder("common", TreeBuilder.random(seed: seed)),
        ]
        var source =
            common + [
                file(Self.newerInSource, size: 300, newer: true),
                file(Self.newerInDestination, size: 100),
                folder(
                    "only-source",
                    [
                        folder("a", [folder("b", [file("c.txt")])]), folder("empty", []), file("nothing", size: 0),
                        file("large", size: (3 << 20) + 1), file("smörgås-é.txt"), file("trace.log"),
                    ]),
                folder("random-source", TreeBuilder.random(seed: seed &+ 1)),
                folder("empty-source", []),
                file("keep.log"),
                file("both.log", size: 10),
                folder("cache", [file("from-source")]),
            ]
        var destination =
            common + [
                file(Self.newerInSource, size: 200),
                file(Self.newerInDestination, size: 400, newer: true),
                file(Self.onlyInDestination),
                folder("only-destination", [folder("nested", [file("x")]), file("y")]),
                folder("empty-destination", []),
                // Mirror keeps the folder for what is excluded in it, and deletes the rest.
                folder("old", [file("data.txt"), file("trace.log")]),
                file("other.log"),
                file("both.log", size: 20),
                folder("cache", [file("from-destination")]),
            ]
        if sourceLink { source.append(TreeNode("link-source", link)) }
        if destinationLink { destination.append(TreeNode("link-destination", link)) }
        if mode == .mirror {
            source += [file("was-folder"), folder("was-file", [file("inside.txt")])]
            destination += [folder("was-folder", [folder("deeper", [file("x")]), file("y")]), file("was-file")]
        }
        self.source = source
        self.destination = destination
    }

    /// What is on each side after a sync of these trees.
    func expected(_ mode: SyncSpec.Mode) -> (source: Tree, destination: Tree) {
        let (source, destination) = (Self.tree(of: source), Self.tree(of: destination))
        /// What the other side is given.
        func copied(_ tree: Tree, without newer: String) -> Tree {
            tree.filter { !Self.isExcluded($0.key) && $0.key != newer }
        }
        func adding(_ added: Tree, to tree: Tree) -> Tree { tree.merging(added) { _, new in new } }
        switch mode {
        case .oneWay:
            return (source, adding(copied(source, without: Self.newerInDestination), to: destination))
        case .mirror:
            var kept = destination.filter { Self.isExcluded($0.key) }
            kept["old"] = .folder
            return (source, adding(copied(source, without: ""), to: kept))
        case .twoWay:
            return (
                adding(copied(destination, without: Self.newerInSource), to: source),
                adding(copied(source, without: Self.newerInDestination), to: destination)
            )
        }
    }

    private static func isExcluded(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0 == "cache" || $0.hasSuffix(".log") }
    }

    private static func tree(of nodes: [TreeNode]) -> Tree {
        var result = Tree()
        for node in nodes {
            let name = node.name.display
            switch node.content {
            case .file(let size, let seed):
                result[name] = .file(SeededContent(seed: seed).bytes(at: 0, count: Int(size)))
            case .symlink(let target): result[name] = .link(to: target)
            case .directory(let children):
                result[name] = .folder
                for (below, held) in tree(of: children) { result["\(name)/\(below)"] = held }
            }
        }
        return result
    }
}
