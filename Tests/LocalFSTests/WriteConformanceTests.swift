import TestSupport
import Testing
import VFS

@testable import LocalFS

/// The portable core as the only writer, on every platform.
@Suite(.tags(.localDisk, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
struct LocalDisk_Local_WriteConformance {
    static let ids = (15...29).map { "C\($0)" } + ["C42"]

    @Test(arguments: ids)
    func check(_ id: String) async throws {
        let check = try #require(Conformance.checks.first { $0.id == id })
        let scratch = try #require(ScratchDirectory.current).path
        let subject = ConformanceSubject(
            name: "LocalFS portable", id: .local, scratch: scratch, seed: scratch,
            connect: { LocalFS(listing: .portable) })
        #expect(await check.verify(subject) == .passed)
    }
}
