import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// F09 of `testing.md` section 8.2: the server is frozen for 5 s in the middle of a transfer.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(3)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_Stall {
    @Test(arguments: [true, false]) func theTransferGoesOnAfterTheStall(upload: Bool) async throws {
        // More than the buffers on the way hold.
        let content = SeededContent(seed: 34).bytes(at: 0, count: 64 * mebibyte)
        let frozen = Recorder<ContinuousClock.Instant>()
        try await withFaultFolder { folder in
            let result = try await copyWithFault(content, upload: upload, in: folder) { copy in
                copy.atBytes = (
                    UInt64(24 * mebibyte),
                    {
                        try await ComposeStack().pause(proxy)
                        frozen.append(.now)
                    }
                )
                copy.afterFailure = {
                    let start = try #require(frozen.values.first)
                    try await Task.sleep(until: start + .seconds(5), clock: .continuous)
                    try await ComposeStack().unpause(proxy)
                }
            }
            #expect(result.errors == [.timedOut])
            let time = try #require(result.failures.first) - #require(frozen.values.first)
            #expect(time <= .seconds(3))
        }
    }
}
