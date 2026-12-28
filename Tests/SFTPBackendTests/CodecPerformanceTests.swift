import Foundation
import TestSupport
import Testing

@testable import SFTPBackend

/// testing.md section 14. No result file yet: a later roadmap task owns that writer.
@Suite(.tags(.unit), .serialized, .enabled(if: ProcessInfo.processInfo.environment["CFM_PERF"] == "1"))
struct Perf_SFTP_Codec {
    /// The request size with OpenSSH (protocols.md section 4.2).
    private static let size = 261_120
    /// Enough packets for 1 GiB of payload. All of them use one buffer, so that memory stays small.
    private static let count = (1 << 30) / size + 1
    private static let payload = Data(repeating: 0x5A, count: size)

    @Test("WRITE packets are encoded at 1 GiB/s or more")
    func encode() throws {
        let handle: [UInt8] = [0, 0, 0, 1]
        // The other fields: length, type, id, handle, offset and the length of the data.
        let packet = 4 + 1 + 4 + 4 + handle.count + 8 + 4 + Self.size
        try measure("encode") {
            var total = 0
            for number in 0..<Self.count {
                let request = SFTPRequest.write(
                    id: UInt32(number), handle: handle, offset: UInt64(number * Self.size), data: Self.payload)
                total += request.encoded().count
            }
            #expect(total == Self.count * packet)
        }
    }

    /// The chunks are of 64 KiB, as from a pipe, and do not start where the packets do.
    @Test("DATA replies are decoded at 1 GiB/s or more")
    func decode() throws {
        let packet = SFTPReply.data(id: 1, data: Self.payload).encoded()
        // A chunk can then run from the end of one packet into the next.
        let twice = packet + packet
        try measure("decode") {
            var decoder = SFTPPacketDecoder<SFTPReply>()
            var left = Self.count * packet.count
            var offset = 0
            var total = 0
            while left > 0 {
                let chunk = min(64 * 1024, left)
                decoder.append(twice[offset..<offset + chunk])
                offset = (offset + chunk) % packet.count
                left -= chunk
                while let reply = try decoder.next() {
                    guard case .data(_, let data) = reply else { continue }
                    total += data.count
                }
            }
            #expect(total == Self.count * Self.size)
        }
    }

    private func measure(_ name: String, _ body: () throws -> Void) rethrows {
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = ContinuousClock.now
            try body()
            times.append(.now - start)
        }
        let median = times.sorted()[2]
        let speed = Double(Self.count * Self.size) / Double(1 << 30) / (median / .seconds(1))
        let text = String(format: "%.2f", speed)
        print("Perf_SFTP_Codec: \(name): median of 5 runs \(text) GiB/s")
        if ProcessInfo.processInfo.environment["CFM_PERF_STRICT"] == "1" { #expect(speed >= 1) }
    }
}
