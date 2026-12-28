import Foundation
import TestSupport
import Testing
import VFS

@testable import LocalFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

/// The portable core on a temporary directory, on every platform. It writes what the checks need itself.
/// Serialised, because some checks demand a return within a second.
@Suite(.serialized, .tags(.localDisk, .local), ConformanceTreeTrait())
struct LocalDisk_Local_PortableConformance {
    /// The permissions of a file keep root from nothing, and a container runs the tests as root.
    static let isRoot = geteuid() == 0

    #if canImport(Darwin)
        // C30 moves a file to the Trash, and the temporary directory is on the startup volume, so that would be the
        // user's own Trash. `LocalDisk_Local_Conformance` runs it on disk images.
        static let excluded: Set = ["C30"]
    #else
        static let excluded: Set<String> = []
    #endif

    static let ids = Conformance.checks.map(\.id).filter { !excluded.contains($0) }

    /// With the reason that each check gives.
    static let alwaysSkipped = [
        "C34": "the file system is writable",
        "C45": "the sink does not publish atomically, so C18 applies",
        "C46": "nothing to connect to",
    ]

    @Test(arguments: ids)
    func check(_ id: String) async throws {
        let check = try #require(Conformance.checks.first { $0.id == id })
        let subject = try #require(ConformanceTree.current).subject(.portable)
        var skips = Self.alwaysSkipped
        if Self.isRoot { skips["C35"] = "no permissions" }
        let expected = skips[id].map { ConformanceOutcome.skipped($0) } ?? .passed
        #expect(await check.verify(subject) == expected)
    }

    @Test func everyCheckIsListed() {
        #expect(Self.ids.count + Self.excluded.count == 46)
    }
}

/// What the two listers make of the same tree, on a temporary directory.
@Suite(.tags(.localDisk, .local), ConformanceTreeTrait())
struct LocalDisk_Local_ListingAgreement {
    @Test(arguments: ListingMethod.allCases)
    func theFirstBatchIsSmall(_ method: ListingMethod) async throws {
        let directory = try #require(ConformanceTree.current).directory.appending("seed").appending("many")
        var sizes: [Int] = []
        for try await batch in LocalFS(listing: method).list(directory) { sizes.append(batch.count) }
        #expect(sizes == [200, 1000, 1000, 1000, 1000, 800])
    }

    /// Every field, and also when the directory is given as a symlink.
    @Test(arguments: ListingMethod.allCases)
    func listAndStatAgree(_ method: ListingMethod) async throws {
        let tree = try #require(ConformanceTree.current).directory
        let seed = try tree.appending("seed")
        let link = try tree.appending("link-\(method)")
        try await DiskFileSystem().createSymlink(at: link, target: DiskFileSystem.filePath(seed))
        let fileSystem = LocalFS(listing: method)
        for directory in [seed, link] {
            let entries = try await fileSystem.entries(directory)
            #expect(!entries.isEmpty)
            for entry in entries {
                #expect(try await fileSystem.stat(directory.appending(entry.name), followSymlinks: false) == entry)
            }
        }
    }

    /// The names of such a folder can be read, but nothing can be asked about its items.
    @Test(.enabled(if: !LocalDisk_Local_PortableConformance.isRoot), arguments: ListingMethod.allCases)
    func itemsThatCannotBeAskedAboutAreListed(_ method: ListingMethod) async throws {
        let disk = DiskFileSystem()
        let directory = try #require(ConformanceTree.current).directory.appending("names-only-\(method)")
        try await disk.createDirectory(directory)
        try await disk.createDirectory(directory.appending("folder"))
        try await disk.writeFile(directory.appending("file"), Data("x".utf8))
        let path = DiskFileSystem.filePath(directory)
        try #require(chmod(path, 0o400) == 0)
        defer { chmod(path, 0o700) }

        let entries = try await LocalFS(listing: method).entries(directory).sorted { $0.name.display < $1.name.display }
        #expect(entries.map(\.name.display) == ["file", "folder"])
        #expect(entries.map(\.kind) == [.file, .directory])
        #expect(entries.allSatisfy { $0.size == nil && $0.modified == nil && $0.permissions == nil })
    }

    @Test func capabilitiesOfAMissingPathThrow() async throws {
        let path = try #require(ConformanceTree.current).directory.appending("missing")
        await #expect(throws: VFSError.notFound(path)) { try await LocalFS().capabilities(at: path) }
    }
}

/// The files that the conformance checks need, in one directory.
struct ConformanceTree: Sendable {
    let directory: VFSPath
    /// Whether the volume has symlinks and permissions (exFAT has neither, and permissions do not stop root).
    var symlinks = true
    var permissions = true

    @TaskLocal static var current: ConformanceTree?

    func subject(_ method: ListingMethod) throws -> ConformanceSubject {
        ConformanceSubject(
            name: "LocalFS \(method)", id: .local, scratch: try directory.appending("scratch"),
            seed: try directory.appending("seed"),
            deniedFile: permissions ? try denied.appending("file") : nil,
            deniedDirectory: permissions ? try denied.appending("directory") : nil,
            connect: { LocalFS(listing: method) })
    }

    private var denied: VFSPath {
        get throws { try directory.appending("denied") }
    }

    func build() async throws {
        let disk = DiskFileSystem()
        var nodes = [
            TreeNode("scratch", .directory([])),
            TreeNode("seed", .directory(SeedTree.nodes(symlinks: symlinks))),
        ]
        if permissions {
            nodes.append(
                TreeNode(
                    "denied",
                    .directory([TreeNode("file", .file(size: 1, seed: 0)), TreeNode("directory", .directory([]))])))
        }
        try await disk.createDirectory(directory)
        try await TreeBuilder.build(nodes, in: directory, on: disk)
        if permissions { try #require(try setDeniedModes(0)) }
    }

    /// Fails when `build` did not get that far, and then there is nothing to restore.
    func restoreModes() throws {
        _ = try setDeniedModes(0o700)
    }

    func remove() async throws {
        if permissions { try restoreModes() }
        try await DiskFileSystem().removeTree(directory)
    }

    private func setDeniedModes(_ mode: mode_t) throws -> Bool {
        try ["file", "directory"].allSatisfy {
            chmod(DiskFileSystem.filePath(try denied.appending($0)), mode) == 0
        }
    }
}

/// Builds the tree before the suite, and removes it afterwards in every case.
private struct ConformanceTreeTrait: SuiteTrait, TestScoping {
    var isRecursive: Bool { false }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let tree = ConformanceTree(
            directory: try temporaryDirectory.appending("cfm-conformance-\(UUID().uuidString)"),
            permissions: !LocalDisk_Local_PortableConformance.isRoot)
        try await withCleanup {
            try await tree.build()
            try await ConformanceTree.$current.withValue(tree) { try await function() }
        } cleanup: {
            try await tree.remove()
        }
    }
}

let temporaryDirectory = try! DiskFileSystem.path(FileManager.default.temporaryDirectory.path)
