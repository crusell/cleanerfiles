import Foundation
import TestSupport
import Testing
import VFS

@testable import LocalFS

@Suite(.tags(.localDisk, .local), .scratchDirectory(in: temporaryDirectory, on: { DiskFileSystem() }))
struct LocalDisk_Local_FreeSpace {
    @Test func theTemporaryDirectoryHasSpace() async throws {
        let directory = try #require(ScratchDirectory.current).path
        let fileSystem: any FileSystem = LocalFS()
        #expect(try await fileSystem.freeSpace(at: directory) > 0)
    }

    @Test func aMissingPathIsNotFound() async throws {
        let missing = try #require(ScratchDirectory.current).path.appending("missing")
        let fileSystem: any FileSystem = LocalFS()
        await #expect(throws: VFSError.notFound(missing)) { try await fileSystem.freeSpace(at: missing) }
    }

    /// The numbers come from the volume, which can say anything.
    @Test(
        arguments: [
            (3, 4096, 12288), (0, .max, 0), (.max, 1, .max), (.max, 2, .max), (2, .max, .max), (.max, .max, .max),
        ] as [(UInt64, UInt64, UInt64)])
    func theRawNumbersNeverTrap(_ blocks: UInt64, _ blockSize: UInt64, _ expected: UInt64) {
        #expect(availableBytes(blocks: blocks, blockSize: blockSize) == expected)
    }
}
