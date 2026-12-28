import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

/// The seed decides the whole run, in every process: the corpus has a fixed order and every choice comes from the one
/// generator. Another version of the standard library may turn the same random numbers into other choices.
@Suite(.tags(.unit)) struct Unit_SFTP_DecoderFuzz {
    @Test func mutatedPacketsAreDecodedOrRefused() throws {
        try fuzz(mutations: 100_000, seed: 0x4D33_5431_33)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CFM_TEST_NIGHTLY"] == "1"))
    func mutatedPacketsAreDecodedOrRefusedNightly() throws {
        // To repeat a run, put the seed that it printed in the place of the random one.
        let seed = UInt64.random(in: .min ... .max)
        // Before the run and unbuffered, so that it is there even if the decoder traps.
        FileHandle.standardError.write(Data("Unit_SFTP_DecoderFuzz: random seed \(hex(seed))\n".utf8))
        try fuzz(mutations: 10_000_000, seed: seed)
    }

    /// Decodes `mutations` changed packets and stops at the first that is not handled as it should be.
    private func fuzz(mutations: Int, seed: UInt64) throws {
        let corpus = try corpus()
        var random = SeededGenerator(seed: seed)
        var counts = Counts()
        for round in 0..<mutations {
            let capture = corpus[Int.random(in: 0..<corpus.count, using: &random)]
            let input = mutatedInput(from: capture.packets, using: &random)
            // One chunk or two.
            let cut = Bool.random(using: &random) ? Int.random(in: 0...input.count, using: &random) : input.count
            do {
                switch capture.direction {
                case .c2s: try check(input, cut: cut, &counts, typed: checkExtension(of:_:_:) as Typed<SFTPRequest>)
                case .s2c: try check(input, cut: cut, &counts, typed: checkExtension(of:_:_:) as Typed<SFTPReply>)
                }
            } catch {
                Issue.record("seed \(hex(seed)), round \(round), \(capture.direction): \(error)")
                return
            }
        }
        print("Unit_SFTP_DecoderFuzz: seed \(hex(seed)), \(mutations) inputs: \(counts)")
        // Every way out was taken often: the limits are about half of what was measured.
        #expect(counts.decoded > mutations / 10)
        #expect(counts.refused > mutations / 3)
        #expect(counts.versions > mutations / 200)
        #expect(counts.requests > mutations / 200)
        #expect(counts.limits > mutations / 200)
        #expect(counts.statistics > mutations / 2000)
    }
}

// MARK: Corpus

private struct Capture {
    let direction: Direction
    let packets: [[UInt8]]
}

/// The captured packets, cut by their length prefix without the decoder.
private func corpus() throws -> [Capture] {
    let names = [
        "openssh10.0-openssh", "openssh10.0-spike-get", "openssh10.0-spike-put",
        "sftpgo2.7-openssh", "sftpgo2.7-spike-get", "sftpgo2.7-spike-put",
    ]
    var captures: [Capture] = []
    for name in names {
        for direction in [Direction.c2s, .s2c] {
            let bytes = Array(try Fixtures.data("sftp/\(name).\(direction.rawValue).bin"))
            var packets: [[UInt8]] = []
            var start = 0
            while start < bytes.count {
                try #require(bytes.count - start >= 4)
                let end = start + 4 + Int(uint32(bytes[start..<start + 4]))
                try #require(end <= bytes.count)
                packets.append(Array(bytes[start..<end]))
                start = end
            }
            try #require(!packets.isEmpty)
            captures.append(Capture(direction: direction, packets: packets))
        }
    }
    return captures
}

// MARK: Mutations

/// A packet with 1 to 4 changes, sometimes with an unchanged one after it.
private func mutatedInput(from packets: [[UInt8]], using random: inout SeededGenerator) -> Data {
    var bytes = packets[Int.random(in: 0..<packets.count, using: &random)]
    for _ in 0..<Int.random(in: 1...4, using: &random) { mutate(&bytes, using: &random) }
    // Without this most inputs would end at the framing check and never reach the fields.
    if Bool.random(using: &random) { write(UInt32(truncatingIfNeeded: bytes.count - 4), at: 0, in: &bytes) }
    if Int.random(in: 0..<4, using: &random) == 0 {
        bytes += packets[Int.random(in: 0..<packets.count, using: &random)]
    }
    return Data(bytes)
}

private func mutate(_ bytes: inout [UInt8], using random: inout SeededGenerator) {
    let place = Int.random(in: 0...bytes.count, using: &random)
    switch Int.random(in: 0..<5, using: &random) {
    case 0 where place < bytes.count: bytes[place] ^= 1 << UInt8.random(in: 0..<8, using: &random)
    case 1: bytes.removeSubrange(place...)
    case 2: write(length(before: bytes.count - 4, using: &random), at: 0, in: &bytes)
    case 3: write(length(before: bytes.count - place - 4, using: &random), at: place, in: &bytes)
    default:
        let count = Int.random(in: 1...16, using: &random)
        bytes.insert(contentsOf: (0..<count).map { _ in UInt8.random(in: 0...255, using: &random) }, at: place)
    }
}

/// A value for a length or a count that has `remaining` bytes after it: mostly one at the edge of what is allowed.
private func length(before remaining: Int, using random: inout SeededGenerator) -> UInt32 {
    let edges = [
        0, 1, remaining - 1, remaining, remaining + 1, sftpPacketLimit, sftpPacketLimit + 1, 64 << 20,
        0x7FFF_FFFF, 0x8000_0000, 0xFFFF_FFFF,
    ]
    let index = Int.random(in: 0...edges.count, using: &random)
    return index < edges.count
        ? UInt32(truncatingIfNeeded: edges[index]) : UInt32.random(in: .min ... .max, using: &random)
}

/// Changes nothing if there are no 4 bytes at `place`.
private func write(_ value: UInt32, at place: Int, in bytes: inout [UInt8]) {
    guard bytes.count - place >= 4 else { return }
    for index in 0..<4 { bytes[place + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
}

// MARK: Checks

private struct Counts: CustomStringConvertible {
    /// Inputs that ended without an error, with a packet or more.
    var decoded = 0
    /// Inputs that ended with a protocolViolation.
    var refused = 0
    /// Inputs that are the start of a packet.
    var incomplete = 0
    // Values that the typed decoders accepted.
    var versions = 0
    var requests = 0
    var limits = 0
    var statistics = 0

    var description: String {
        """
        \(decoded) decoded, \(refused) refused, \(incomplete) incomplete; accepted: \(versions) versions, \
        \(requests) extended requests, \(limits) limits, \(statistics) file system statistics
        """
    }
}

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

/// Checks what a packet of an extension holds. The last argument is the packet as it was on the wire.
private typealias Typed<Packet> = (Packet, inout Counts, Data) throws -> Void

/// Plain comparisons, because `#expect` is slow. Throws a `Failure`.
private func check<Packet: SFTPPacket>(
    _ input: Data, cut: Int, _ counts: inout Counts, typed: Typed<Packet>
) throws {
    var decoder = SFTPPacketDecoder<Packet>()
    /// The end of the last packet that was decoded.
    var position = 0
    for chunk in [0..<cut, cut..<input.count] {
        decoder.append(input[chunk])
        while true {
            let packet: Packet
            do {
                guard let next = try decoder.next() else { break }
                packet = next
            } catch {
                try checkIsProtocolViolation(error)
                do {
                    _ = try decoder.next()
                } catch let again {
                    guard again as? VFSError == error as? VFSError else { throw Failure(description: "another error") }
                    counts.refused += 1
                    return
                }
                throw Failure(description: "decoded after an error")
            }
            // Equal bytes show that nothing outside the packet was read, and bound the values by the packet's size.
            let encoded = packet.encoded()
            guard encoded == input[position..<chunk.upperBound].prefix(encoded.count) else {
                throw Failure(description: "not the bytes that were read: \(packet)")
            }
            position += encoded.count
            try typed(packet, &counts, encoded)
        }
        // The decoder waits only for a packet that is allowed and not there yet.
        let rest = input[position..<chunk.upperBound]
        if rest.count >= 4 {
            let length = Int(uint32(rest.prefix(4)))
            guard (1...sftpPacketLimit).contains(length), length > rest.count - 4 else {
                throw Failure(description: "waits for a packet of \(length) bytes with \(rest.count - 4) there")
            }
        }
    }
    if position > 0 { counts.decoded += 1 } else { counts.incomplete += 1 }
}

private func checkExtension(of request: SFTPRequest, _ counts: inout Counts, _ encoded: Data) throws {
    guard case .extended(let id, let name, let body) = request,
        let value = try accepted({ try SFTPExtendedRequest(name: name, body: body) }) ?? nil
    else { return }
    guard value.request(id: id).encoded() == encoded else {
        throw Failure(description: "not the body that was read: \(value)")
    }
    counts.requests += 1
}

private func checkExtension(of reply: SFTPReply, _ counts: inout Counts, _: Data) throws {
    switch reply {
    case .version(let version, let extensions):
        if try accepted({ try SFTPServerExtensions(version: version, extensions: extensions) }) != nil {
            counts.versions += 1
        }
    case .extendedReply(_, let body):
        if let limits = try accepted({ try SFTPLimits(body: body) }) {
            guard limits.body == body else { throw Failure(description: "not the body that was read: \(limits)") }
            counts.limits += 1
        }
        if let statistics = try accepted({ try SFTPFileSystemStatistics(body: body) }) {
            guard statistics.body == body else {
                throw Failure(description: "not the body that was read: \(statistics)")
            }
            counts.statistics += 1
        }
    default: break
    }
}

/// nil if the bytes were refused as they should be.
private func accepted<Value>(_ decode: () throws -> Value) throws -> Value? {
    do {
        return try decode()
    } catch {
        try checkIsProtocolViolation(error)
        return nil
    }
}

/// All details that the codec has. They are fixed, so none has text from the server.
private let details = [
    "SFTP packet too long",
    "SFTP packet without a type",
    "SFTP packet with bytes after its last field",
    "SFTP packet ends within a field",
    "SFTP packet is too short for its count of entries",
    "SFTP packet of an unknown type",
    "unknown flag in SFTP attributes",
    "SFTP server with a protocol version other than 3",
]

private func checkIsProtocolViolation(_ error: any Error) throws {
    guard case VFSError.protocolViolation(let detail) = error, details.contains(detail) else {
        throw Failure(description: "not a protocolViolation of the codec: \(error)")
    }
}

// MARK: Helpers

private func uint32(_ bytes: some Sequence<UInt8>) -> UInt32 {
    bytes.reduce(0) { $0 << 8 | UInt32($1) }
}

private func hex(_ seed: UInt64) -> String { "0x" + String(seed, radix: 16) }
