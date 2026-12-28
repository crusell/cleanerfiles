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

@Suite(.tags(.localDisk, .local), ConformanceTreeTrait())
struct LocalDisk_Local_ReadConformance {
    /// The permissions of a file keep root from nothing, and a container runs the tests as root.
    static let isRoot = geteuid() == 0

    /// The checks that need no write by the file system under test.
    static let ids =
        (1...14).map { String(format: "C%02d", $0) } + ["C31", "C32", "C33", "C38", "C39", "C40"]
        + (isRoot ? [] : ["C35"])

    @Test(arguments: ListingMethod.allCases, ids)
    func check(_ method: ListingMethod, _ id: String) async throws {
        let check = try #require(Conformance.checks.first { $0.id == id })
        let subject = try #require(ConformanceTree.current).subject(method)
        #expect(await check.verify(subject) == .passed)
    }

    @Test func everyCheckExists() {
        #expect(Self.ids.count == (Self.isRoot ? 20 : 21))
        #expect(Set(Self.ids).subtracting(Conformance.checks.map(\.id)).isEmpty)
    }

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
    @Test(.enabled(if: !isRoot), arguments: ListingMethod.allCases)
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

/// The files that the conformance checks need, in one temporary directory.
struct ConformanceTree: Sendable {
    let directory: VFSPath

    @TaskLocal static var current: ConformanceTree?

    func subject(_ method: ListingMethod) throws -> ConformanceSubject {
        ConformanceSubject(
            name: "LocalFS \(method)", id: .local, scratch: try directory.appending("scratch"),
            seed: try directory.appending("seed"), deniedFile: try denied.appending("file"),
            deniedDirectory: try denied.appending("directory"), writer: { DiskFileSystem() },
            connect: { LocalFS(listing: method) })
    }

    private var denied: VFSPath {
        get throws { try directory.appending("denied") }
    }

    func build() async throws {
        let disk = DiskFileSystem()
        let nodes = [
            TreeNode("scratch", .directory([])),
            TreeNode("seed", .directory(SeedTree.nodes(symlinks: true))),
            TreeNode(
                "denied",
                .directory([TreeNode("file", .file(size: 1, seed: 0)), TreeNode("directory", .directory([]))])),
        ]
        try await disk.createDirectory(directory)
        try await TreeBuilder.build(nodes, in: directory, on: disk)
        try #require(try setDeniedModes(0))
    }

    func remove() async throws {
        // Fails when `build` did not get that far, and then there is nothing to restore.
        _ = try setDeniedModes(0o700)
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
        let tree = ConformanceTree(directory: try temporaryDirectory.appending("cfm-conformance-\(UUID().uuidString)"))
        try await withCleanup {
            try await tree.build()
            try await ConformanceTree.$current.withValue(tree) { try await function() }
            // The checks clean up with the writer, so that this suite depends on nothing but reading.
            let left = try await DiskFileSystem().entries(tree.directory.appending("scratch"))
            #expect(left.map(\.name.display) == [])
        } cleanup: {
            try await tree.remove()
        }
    }
}

let temporaryDirectory = try! DiskFileSystem.path(FileManager.default.temporaryDirectory.path)
