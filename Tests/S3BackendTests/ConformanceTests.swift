import Diagnostics
import Foundation
import TestSupport
import Testing
import VFS

@testable import S3Backend

/// The conformance suite of `testing.md` section 4.2, against each server. Serialised, because some checks demand a return
/// within a second.
@Suite(.serialized, .timeLimit(.minutes(5)))
struct Integration_S3_Conformance {
    @Test(.requires(.s3Main), .seeded(.s3Main), arguments: Conformance.checks)
    func seaweedFS(_ check: ConformanceCheck) async throws { try await verify(check, .s3Main) }

    @Test(.requires(.s3Second), .seeded(.s3Second), arguments: Conformance.checks)
    func garage(_ check: ConformanceCheck) async throws { try await verify(check, .s3Second) }

    /// With the reason that each check gives.
    private static let skipped = [
        "C09": "no symlinks", "C25": "no symlinks", "C34": "the file system is writable", "C35": "no permissions",
    ]

    private static let capabilities = Capabilities(
        caseSensitive: true, resumeRead: true, resumeWrite: true, atomicRename: false,
        sinkPublishesAtomically: true, bulkRemove: true, copyWithinFileSystem: true, checksums: [],
        setModifiedOnWrite: false, setModified: false, posixPermissions: false, symlinks: false, trash: false,
        freeSpace: false, maxConcurrentOperations: 4, readOnly: false, limited: false)

    private func verify(_ check: ConformanceCheck, _ server: TestServer) async throws {
        let folder = try #require(SeededFolder.current)
        // The smallest part that a store takes.
        let files = try await connect(server, sizes: PartSizes(part: 5 << 20))
        defer { files.disconnect() }
        #expect(files.capabilities(at: folder) == Self.capabilities)
        var subject = ConformanceSubject(
            name: server.name, id: files.id, scratch: folder, seed: try folder.appending("seed"), partSize: 5 << 20,
            hasImpliedFolders: true, connect: { files })
        // What `makeName` does. The servers keep the bytes of a name, which C32 checks.
        if check.id == "C41" {
            subject.normalise = { FileName(raw: Data($0.display.precomposedStringWithCanonicalMapping.utf8)) }
        }
        subject.connectErrors = .init(
            unresolvableHost: { try await Self.open("http://cfm-test.invalid") },
            closedPort: { try await Self.open("http://127.0.0.1:1") })
        let expected = Self.skipped[check.id].map { ConformanceOutcome.skipped($0) } ?? .passed
        #expect(await check.verify(subject) == expected)
    }

    private static func open(_ url: String) async throws {
        let configuration = S3Configuration(endpoint: URL(string: url)!, accessKeyID: "user")
        _ = try await S3FileSystem.connect(configuration, id: .local) { _ in Secret(bytes: "any".utf8) }
    }
}

/// A folder with the seed tree in `seed`, once for all cases of a test. The servers start with empty buckets.
private struct SeededFolder: TestTrait, TestScoping {
    @TaskLocal static var current: VFSPath?

    let server: TestServer

    func scopeProvider(for test: Test, testCase: Test.Case?) -> Self? { testCase == nil ? self : nil }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing body: @Sendable () async throws -> Void
    ) async throws {
        try await withFolder(server) { files, folder in
            let objects = try Self.objects(SeedTree.nodes(symlinks: false), in: folder.appending("seed"))
            // Not through the file system, which asks four times before each of the 5,000 files of one folder.
            try await inParallel(objects) { place, content in
                try await ObjectUploads(client: files.client, place: place).put(content)
            }
            try await Self.$current.withValue(folder) { try await body() }
        }
    }

    /// Each file, and the marker of each folder.
    private static func objects(_ nodes: [TreeNode], in folder: VFSPath) throws -> [(Place, Data)] {
        // Making one is slow, and most files have the same.
        var contents: [UInt64: SeededContent] = [:]
        return try [(#require(Place(folder)).marker, Data())]
            + nodes.flatMap { node -> [(Place, Data)] in
                let path = try folder.appending(node.name)
                switch node.content {
                case .directory(let children): return try objects(children, in: path)
                case .file(let size, let seed):
                    let content = contents[seed] ?? SeededContent(seed: seed)
                    contents[seed] = content
                    return [(try #require(Place(path)), content.bytes(at: 0, count: Int(size)))]
                case .symlink: return []
                }
            }
    }
}

extension Trait where Self == SeededFolder {
    fileprivate static func seeded(_ server: TestServer) -> Self { SeededFolder(server: server) }
}
