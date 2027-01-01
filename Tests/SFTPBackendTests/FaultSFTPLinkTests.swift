import EngineProtocol
import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// F02 of `testing.md` section 8.2, and what one transfer on a slow link does to another.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(4)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_Bandwidth {
    private static let kilobytesPerSecond = 512

    @Test(arguments: [true, false]) func aCappedTransferReportsItsSpeed(upload: Bool) async throws {
        // An upload hands a window of data to the sink at once, so it needs more.
        let content = SeededContent(seed: 41).bytes(at: 0, count: (upload ? 16 : 6) * mebibyte)
        try await withFaultFolder { folder in
            let result = try await copyWithFault(content, upload: upload, in: folder) { copy in
                // Those of the app: on so slow a link a reply takes longer than in the other tests.
                copy.limits = SFTPTimeLimits()
                copy.onStart = {
                    try await addToxic(
                        .bandwidth(kilobytesPerSecond: Self.kilobytesPerSecond, upload ? .upstream : .downstream))
                }
            }
            #expect(result.errors == [])
            let start = try #require(result.progress.first).at
            let end = try #require(result.progress.last).at
            #expect(Double(result.progress.count) <= 10 * ((end - start) / .seconds(1)) + 1)
            // While data goes into the sink. At the end of an upload its last window is on the way.
            let speeds = result.progress.filter {
                $0.at - start >= .seconds(6) && $0.1.bytesDone < $0.1.bytesTotal
            }.map { $0.1.bytesPerSecond ?? 0 }
            try #require(speeds.count > 20)
            // toxiproxy counts 1,000 bytes to the kilobyte.
            let cap = Double(Self.kilobytesPerSecond) * 1_000
            print("Fault_SFTP_Bandwidth: upload \(upload): \(speeds.min() ?? 0) to \(speeds.max() ?? 0) bytes/s")
            #expect(speeds.allSatisfy { (cap * 0.8...cap * 1.2).contains($0) })
        }
    }
}

/// F03 of `testing.md` section 8.2: the stream comes in pieces of one byte.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_Fragments {
    @Test func noReplyIsLostOrMerged() async throws {
        try await withFaultFolder { folder in
            for direction in [Toxic.Direction.upstream, .downstream] {
                try await addToxic(.slicer(averageSize: 1, direction))
            }
            try await withSFTPFileSystem(on: .sshMain, id: .connection(UUID())) { files in
                let names = (0..<20).map { "f\($0)" }
                for (index, name) in names.enumerated() {
                    try await files.writeFile(
                        try folder.appending(name), SeededContent(seed: UInt64(index)).bytes(at: 0, count: index * 500))
                }
                let found = try await files.entries(folder)
                #expect(Set(found.map(\.name.display)) == Set(names))
                for (index, name) in names.enumerated() {
                    let content = try await files.readAll(try folder.appending(name))
                    #expect(content == SeededContent(seed: UInt64(index)).bytes(at: 0, count: index * 500))
                }
            }
        }
    }
}
