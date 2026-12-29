import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// What pipelining is worth on a link with a long round trip (protocols.md section 4.2).
@Suite(.tags(.fault, .ssh), .serialized, .timeLimit(.minutes(8)), .faultTier, .requires(.sshMain), .faultReset)
struct Fault_SFTP_Latency {
    private static let size = 64 << 20

    private struct Times {
        let upload: Duration
        let download: Duration
    }

    /// Chunks of one request each: a larger one is split, which costs a window of one request more round trips and
    /// flatters the factor.
    @Test(.disabled("Part of M3-T22")) func pipeliningIsAtLeast5TimesAsFastAsAWindowOfOneRequest() async throws {
        let toxiproxy = try #require(Toxiproxy.current)
        try await withSFTPChannel(to: .sshMain) { channel in
            let session = try await SFTPSession.open(on: channel)
            // Below the login folder.
            let file = try VFSPath(
                components: session.home.split(separator: UInt8(ascii: "/")).map { FileName(raw: Data($0)) }
            ).appending("scratch").appending("latency-\(UUID().uuidString.prefix(8))")
            let toxic = Toxic.latency(.milliseconds(300))
            do {
                try await toxiproxy.add(toxic, to: "sshd-main")
                let pipelined = try await transfer(file, session, window: SFTPPipeline.maximumRequests)
                let single = try await transfer(file, session, window: 1)
                #expect(single.upload >= pipelined.upload * 5)
                #expect(single.download >= pipelined.download * 5)
                try await toxiproxy.remove(toxic, from: "sshd-main")
            } catch {
                try? await toxiproxy.remove(toxic, from: "sshd-main")
                try? await remove(file, session)
                await session.pipeline.close()
                throw error
            }
            try await remove(file, session)
            await session.pipeline.close()
        }
    }

    private func remove(_ path: VFSPath, _ session: SFTPSession) async throws {
        let bytes = path.sftpBytes
        let reply = try await session.pipeline.request { .remove(id: $0, path: bytes) }
        try await session.pipeline.checkStatus(reply, path: path, operation: "REMOVE")
    }

    private func transfer(_ path: VFSPath, _ session: SFTPSession, window: Int) async throws -> Times {
        let content = SeededContent(seed: 15)
        var start = ContinuousClock.now
        let sink = try await session.openWrite(
            path, options: WriteOptions(mode: .truncate), syncsOnFinish: false, gaps: SFTPGapRecord(), window: window)
        for offset in stride(from: 0, to: Self.size, by: session.writeLength) {
            try await sink.write(
                content.bytes(at: UInt64(offset), count: min(session.writeLength, Self.size - offset)))
        }
        try await sink.finish()
        let upload = ContinuousClock.now - start
        report("upload", window, upload)

        start = .now
        let source = try await session.openRead(path, offset: 0, window: window)
        var count = 0
        while let data = try await source.read(upTo: session.readLength) { count += data.count }
        await source.close()
        let download = ContinuousClock.now - start
        #expect(count == Self.size)
        report("download", window, download)
        return Times(upload: upload, download: download)
    }

    private func report(_ direction: String, _ window: Int, _ duration: Duration) {
        let seconds = duration / .seconds(1)
        let rate = Double(Self.size) / 1_000_000 / seconds
        print(
            "Fault_SFTP_Latency: \(direction), window \(window): \(String(format: "%.1f", seconds)) s, "
                + "\(String(format: "%.2f", rate)) MB/s")
    }
}
