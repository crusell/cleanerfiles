import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// F16 of `testing.md` section 8.2: no room on the server, in a tmpfs of 16 MB. The mapping is that of protocols.md section 4.5.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_DiskFull {
    @Test func anUploadIsNotRetriedAndLeavesNothing() async throws {
        try await withFaultFolder(in: "full") { folder in
            var copy = FaultedCopy(folder: folder)
            copy.afterFailure = {}
            try await copy.memory.writeFile(
                try inMemory("f"), SeededContent(seed: 35).bytes(at: 0, count: 32 * mebibyte))
            let result = try await copy.run(upload: true)
            // With the reason `destinationFull` (transfers.md section 8).
            #expect(result.state == .paused)
            #expect(result.errors == [.insufficientSpace])
            #expect(result.starts == 1)
            try await expectNothing(in: folder, but: [])
        }
    }

    @Test func aCopyOnTheServerLeavesNothing() async throws {
        try await withFaultFolder(in: "full") { folder in
            try await onTheServer { files in
                let (source, target) = (try folder.appending("f"), try folder.appending("copy"))
                try await files.writeFile(source, SeededContent(seed: 36).bytes(at: 0, count: 10 * mebibyte))
                await #expect(throws: VFSError.insufficientSpace) {
                    try await files.copyWithinFileSystem(source, to: target, progress: nil)
                }
            }
            try await expectNothing(in: folder, but: ["f"])
        }
    }

    private func expectNothing(in folder: VFSPath, but names: [String]) async throws {
        try await onTheServer { files in
            let found = try await files.entries(folder).map(\.name.display)
            #expect(found == names)
        }
    }
}
