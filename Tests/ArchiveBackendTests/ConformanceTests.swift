import Foundation
import TestSupport
import Testing
import VFS

@testable import ArchiveBackend

/// The shared conformance suite against the seed tree in every format (`testing.md` section 4.2). Serialised, so that
/// the first check of a format makes its index and the others find it in the cache.
@Suite(.serialized, .timeLimit(.minutes(2)), .archives)
struct Integration_Archive_Conformance {
    @Test(arguments: formats, Conformance.checks)
    func browseSession(format: String, _ check: ConformanceCheck) async throws {
        try await verify(check, on: format) { $0 }
    }

    @Test(arguments: formats, Conformance.checks)
    func transferSession(format: String, _ check: ConformanceCheck) async throws {
        try await verify(check, on: format) { $0.transferSession() }
    }

    private static let passed = Set(
        (1...14).map { String(format: "C%02d", $0) } + ["C31", "C32", "C34", "C38", "C39"])
    /// With the reason that each check gives. Every other check writes.
    private static let skipped = ["C35": "no permissions", "C46": "nothing to connect to"]

    private func verify(
        _ check: ConformanceCheck, on format: String, session: @escaping @Sendable (ArchiveFS) -> ArchiveFS
    ) async throws {
        let folder = try #require(ArchivesTrait.folder)
        let file = try DiskFileSystem.path(folder.appending(path: "seed.\(format)").path)
        let container = Location(fileSystem: .local, path: file)
        let subject = ConformanceSubject(
            name: format, id: .archive(container: container), scratch: .root, seed: .root,
            connect: {
                session(
                    try ArchiveFS(
                        container: container, file: file, cache: folder.appending(path: "cache"),
                        needCredential: { _ in throw VFSError.cancelled }))
            })
        let expected: ConformanceOutcome =
            if Self.passed.contains(check.id) {
                .passed
            } else {
                .skipped(Self.skipped[check.id] ?? "the file system is read-only, so C34 replaces this check")
            }
        #expect(await check.verify(subject) == expected)
    }
}

/// Writes the archive of each format once for the whole suite, in a folder that also holds their indexes.
private struct ArchivesTrait: SuiteTrait, TestScoping {
    @TaskLocal static var folder: URL?

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "archive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for format in formats {
            try Data(fixture(format)).write(to: folder.appending(path: "seed.\(format)"))
        }
        try await Self.$folder.withValue(folder) { try await function() }
    }
}

extension Trait where Self == ArchivesTrait {
    fileprivate static var archives: Self { ArchivesTrait() }
}
