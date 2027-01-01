import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// F04 of `testing.md` section 8.2: the connection breaks in a transfer, and the queue goes on.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(5)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_Reset {
    private static let size = 4 * mebibyte
    private static let content = SeededContent(seed: 31).bytes(at: 0, count: size)
    private static let chunk = 256 << 10

    /// toxiproxy passes on exactly `bytes` of the first connection, what `ssh` adds to the data included, and then closes
    /// it. What the second one moves tells how much was sent twice. At full speed up to 1 MiB would still be on its way to
    /// `ssh`, which loses it with the reset.
    @Test(arguments: [0, 1, 262_144, size - 1], [true, false])
    func theTransferGoesOnWhereItBroke(after bytes: Int, upload: Bool) async throws {
        try await withFaultFolder { folder in
            let seen = Recorder<[String]>()
            let result = try await copyWithFault(Self.content, upload: upload, in: folder) { copy in
                let memory = copy.memory
                copy.onStart = {
                    let direction: Toxic.Direction = upload ? .upstream : .downstream
                    try await addToxic(.bandwidth(kilobytesPerSecond: 4_000, direction))
                    try await addToxic(.limitData(bytes: bytes, direction))
                }
                copy.afterFailure = {
                    try await removeFaults()
                    if !upload { return seen.append(try await memory.entries(.root).map(\.name.display)) }
                    try await onTheServer { files in
                        seen.append(try await files.entries(folder).map(\.name.display))
                    }
                }
            }
            #expect(result.errors == [.connectionLost])
            // Nothing has the final name.
            #expect(seen.values.count == 1)
            #expect(seen.values.allSatisfy { Set($0).isSubset(of: [".f.cfmpart"]) }, "\(seen.values)")
            try #require(result.traffic.count == 2)
            let again = upload ? result.traffic[1].sent.count : result.traffic[1].received.count
            let twice = bytes + Int(again) - Self.size
            print("Fault_SFTP_Reset: after \(bytes), upload \(upload): \(twice) bytes more than the file")
            #expect(twice <= Self.chunk + Self.size / 100, "More than a chunk and the overhead was sent twice")
        }
    }

    /// In the middle of the data, with a file that is more than the buffers on the way hold.
    @Test(arguments: [true, false]) func theTransferGoesOnAfterAReset(upload: Bool) async throws {
        try await withFaultFolder { folder in
            let content = SeededContent(seed: 32).bytes(at: 0, count: 64 * mebibyte)
            let result = try await copyWithFault(content, upload: upload, in: folder) {
                $0.atBytes = (
                    UInt64(24 * mebibyte), { try await addToxic(.resetPeer(upload ? .upstream : .downstream)) }
                )
            }
            #expect(result.errors == [.connectionLost])
        }
    }
}
