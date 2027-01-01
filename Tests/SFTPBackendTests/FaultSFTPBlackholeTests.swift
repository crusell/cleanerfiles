import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// F06 of `testing.md` section 8.2: the connection is open and nothing comes. What the pool makes of it is in
/// `Fault_SSH_Reconnection`.
@Suite(
    .tags(.fault, .ssh), .serialized, .timeLimit(.minutes(2)), .faultTier, .requires(.sshMain), .faultReset,
    .serverEvidence("sshd-main"))
struct Fault_SFTP_Blackhole {
    private static let content = SeededContent(seed: 33).bytes(at: 0, count: 32 * mebibyte)
    private static let silence: @Sendable () async throws -> Void = {
        try await addToxic(.timeout(.zero, .downstream))
    }

    private func expectTimeOut(_ limit: Duration, _ body: () async throws -> Void) async {
        let time = await ContinuousClock().measure { await #expect(throws: VFSError.timedOut) { try await body() } }
        #expect(time >= limit - .milliseconds(100) && time <= limit + .seconds(1))
    }

    @Test func connecting() async throws {
        try await Self.silence()
        await expectTimeOut(FaultTimeouts.connect) {
            _ = try await SFTPTestConnection.open(to: .sshMain, loginTimeLimit: FaultTimeouts.connect)
        }
    }

    @Test func authenticating() async throws {
        let silenced = Recorder<Void>()
        await expectTimeOut(FaultTimeouts.connect) {
            _ = try await SFTPTestConnection.open(to: .sshMain, loginTimeLimit: FaultTimeouts.connect) {
                try await Self.silence()
                silenced.append(())
            }
        }
        #expect(silenced.values.count == 1)
    }

    @Test func aQuietBrowseSession() async throws {
        try await withFaultedSession { files in
            try await Self.silence()
            await expectTimeOut(FaultTimeouts.reply) { _ = try await files.entries(.root) }
        }
    }

    @Test func theMiddleOfADownload() async throws {
        try await withFaultFolder { folder in
            try await withFaultedSession { files in
                let file = try folder.appending("f")
                try await files.writeFile(file, Self.content)
                let source = try await files.openRead(file, offset: 0)
                _ = try await source.read(upTo: 1)
                try await Self.silence()
                await expectTimeOut(FaultTimeouts.dataStall) { while try await source.read(upTo: mebibyte) != nil {} }
                await source.close()
            }
        }
    }

    @Test func theMiddleOfAnUpload() async throws {
        try await withFaultFolder { folder in
            try await withFaultedSession { files in
                let sink = try await files.openWrite(
                    try folder.appending("f"), options: WriteOptions(mode: .create))
                try await sink.write(Self.content.prefix(mebibyte))
                try await Self.silence()
                // `ssh` still takes some of it, and each write that it takes starts the limit anew.
                await #expect(throws: VFSError.timedOut) {
                    for _ in 0..<2 { try await sink.write(Self.content) }
                    try await sink.finish()
                }
                await sink.abort()
            }
        }
    }

    @Test func aCancelEndsTheWait() async throws {
        try await withFaultedSession { files in
            try await Self.silence()
            let request = Task { try await files.entries(.root) }
            try await waitUntil { await files.pipeline.load.outstanding == 1 }
            let time = await ContinuousClock().measure {
                request.cancel()
                await #expect(throws: VFSError.cancelled) { try await request.value }
            }
            #expect(time < .seconds(1))
        }
    }
}
