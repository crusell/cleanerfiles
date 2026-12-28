import Foundation
import TestSupport
import Testing
import VFS

@testable import SFTPBackend

@Suite struct Unit_SFTP_Codec {
    // MARK: Round trip

    @Test(arguments: requests)
    func requestsRoundTrip(_ request: SFTPRequest) throws {
        try expectRoundTrip(request)
    }

    @Test(arguments: replies)
    func repliesRoundTrip(_ reply: SFTPReply) throws {
        try expectRoundTrip(reply)
    }

    @Test func theSamplesHaveEveryPacketType() {
        #expect(Set(requests.map(\.typeByte)) == requestTypes)
        #expect(Set(replies.map(\.typeByte)) == replyTypes)
    }

    // MARK: Vectors and captures

    @Test func theVectorsDecodeAndEncodeToTheSameBytes() throws {
        let vectors = try vectors().filter { $0.error == nil }
        #expect(vectors.count == 49)
        var types: [Direction: Set<UInt8>] = [:]
        for vector in vectors {
            let bytes = try vector.bytes()
            // The type sets show that the decoded type is the one on the wire.
            switch vector.direction {
            case .c2s:
                let packet = try #require(try decodeOne(SFTPRequest.self, bytes), "\(vector.name)")
                #expect(packet.encoded() == bytes, "\(vector.name)")
                types[.c2s, default: []].insert(packet.typeByte)
            case .s2c:
                let packet = try #require(try decodeOne(SFTPReply.self, bytes), "\(vector.name)")
                #expect(packet.encoded() == bytes, "\(vector.name)")
                types[.s2c, default: []].insert(packet.typeByte)
            }
        }
        #expect(types == [.c2s: requestTypes, .s2c: replyTypes])
    }

    @Test func theVectorsWithAnErrorFail() throws {
        let incomplete: Set = ["largest-allowed-packet-header-only", "stream-ends-in-packet"]
        let vectors = try vectors().filter { $0.error != nil }
        #expect(vectors.filter { incomplete.contains($0.name) }.count == 2)
        #expect(vectors.filter { !incomplete.contains($0.name) }.count == 10)
        for vector in vectors {
            let outcome = try outcome(vector.direction, [try vector.bytes()])
            #expect(outcome.packets.isEmpty, "\(vector.name)")
            if incomplete.contains(vector.name) {
                #expect(outcome.failure == nil, "\(vector.name)")
            } else {
                let details = try #require(vector.expectedDetails, "\(vector.name)")
                #expect(details.contains { outcome.failure == .protocolViolation(detail: $0) }, "\(vector.name)")
            }
        }
    }

    @Test(arguments: captures)
    func theCapturesDecodeAndEncodeToTheSameBytes(_ capture: String) throws {
        for direction in [Direction.c2s, .s2c] {
            let bytes = try captured(capture, direction)
            let outcome = try outcome(direction, [bytes])
            #expect(outcome.failure == nil)
            #expect(outcome.packets.count > 2)
            // Equal to the whole file, so nothing was left over either.
            #expect(Data(outcome.packets.joined()) == bytes)
        }
    }

    @Test func everyCaptureIsTested() throws {
        let files = try FileManager.default.contentsOfDirectory(atPath: Fixtures.url("sftp").path)
        #expect(
            Set(files.filter { $0.hasSuffix(".bin") })
                == Set(captures.flatMap { ["\($0).c2s.bin", "\($0).s2c.bin"] }))
    }

    // MARK: Fragments

    @Test func vectorsSplitAnywhereGiveTheSameResult() throws {
        for vector in try vectors() {
            try expectSameWhenSplit(vector.direction, try vector.bytes(), "\(vector.name)")
        }
    }

    @Test(arguments: ["openssh10.0-spike-put", "sftpgo2.7-spike-put"])
    func streamsSplitAnywhereGiveTheSameResult(_ capture: String) throws {
        for direction in [Direction.c2s, .s2c] {
            try expectSameWhenSplit(direction, try captured(capture, direction), "\(capture) \(direction)")
        }
    }

    // MARK: Limits

    @Test func aPacketOfTheLargestLengthDecodes() throws {
        #expect(sftpPacketLimit == 256 * 1024 + 1024)
        // 9 bytes for the type, the id and the length of the payload.
        let reply = SFTPReply.data(id: 1, data: Data(repeating: 7, count: sftpPacketLimit - 9))
        let bytes = reply.encoded()
        #expect(bytes.prefix(4) == Data(u32(UInt32(sftpPacketLimit))))
        #expect(try decodeOne(SFTPReply.self, bytes) == reply)
    }

    @Test func aStringEndsWithItsPacketAtTheLatest() throws {
        let fits = raw(102, u32(1), u32(4), bytes("abcd"))
        #expect(try decodeOne(SFTPReply.self, fits) == .handle(id: 1, handle: bytes("abcd")))

        // The next packet has the byte that is missing.
        let tooLong = raw(102, u32(1), u32(5), bytes("abcd"))
        #expect(throws: VFSError.self) { try decodeOne(SFTPReply.self, tooLong + fits) }
    }

    /// The smallest entry of a NAME packet has two empty strings and no attributes: 12 bytes.
    @Test func theCountOfNamesFitsThePacket() throws {
        let entries = [UInt8](repeating: 0, count: 3 * 12)
        let empty = SFTPName(filename: [], longname: [], attributes: SFTPAttributes())
        #expect(
            try decodeOne(SFTPReply.self, raw(104, u32(1), u32(3), entries))
                == .name(id: 1, names: [empty, empty, empty]))
        #expect(throws: countTooLarge) { try decodeOne(SFTPReply.self, raw(104, u32(1), u32(4), entries)) }
    }

    /// The smallest extended attribute is a pair of empty strings: 8 bytes.
    @Test func theCountOfExtendedAttributesFitsThePacket() throws {
        let pairs = [UInt8](repeating: 0, count: 3 * 8)
        let empty = SFTPExtensionPair(name: [], value: [])
        #expect(
            try decodeOne(SFTPReply.self, raw(105, u32(1), u32(0x8000_0000), u32(3), pairs))
                == .attributes(id: 1, attributes: SFTPAttributes(extended: [empty, empty, empty])))
        #expect(throws: countTooLarge) {
            try decodeOne(SFTPReply.self, raw(105, u32(1), u32(0x8000_0000), u32(4), pairs))
        }
    }

    /// None of these makes the decoder allocate much, which is asserted by the size of the input: each is at most
    /// 32 bytes, the reader copies bytes only after it has checked that the packet holds them, a count is checked
    /// against the bytes that are left, and no capacity is ever reserved from a value on the wire. So what is
    /// allocated is bounded by the input, not by the lengths and counts that it claims.
    @Test(arguments: hostile)
    func hostileInputIsAProtocolViolation(_ input: Hostile) throws {
        #expect(input.bytes.count <= 32)
        switch input.direction {
        case .c2s: try expectLastingFailure(SFTPRequest.self, input.bytes)
        case .s2c: try expectLastingFailure(SFTPReply.self, input.bytes)
        }
    }

    // MARK: Slices

    @Test func dataThatDoesNotStartAtIndexZero() throws {
        let payload = Data(bytes("--payload")).dropFirst(2)
        #expect(payload.startIndex != 0)
        let write = SFTPRequest.write(id: 1, handle: [9], offset: 3, data: payload)
        let encoded = write.encoded()
        #expect(encoded == raw(6, u32(1), u32(1), [9], u32(0), u32(3), u32(7), bytes("payload")))

        let input = (Data([1, 2, 3]) + encoded).dropFirst(3)
        #expect(input.startIndex != 0)
        #expect(try decodeOne(SFTPRequest.self, input) == write)
    }
}

// MARK: Samples

private let requestTypes = Set<UInt8>([1, 200]).union(3...20)
private let replyTypes = Set<UInt8>([2, 201]).union(101...105)

private let pair = SFTPExtensionPair(name: bytes("a@example.org"), value: [0, 0xff])
private let notUTF8: [UInt8] = [0xff, 0xfe, 0x0a]

private let attributeSamples = [
    SFTPAttributes(),
    SFTPAttributes(size: .max),
    SFTPAttributes(owner: .init(uid: 501, gid: 20)),
    SFTPAttributes(permissions: 0o100644),
    SFTPAttributes(times: .init(accessed: 1, modified: .max)),
    SFTPAttributes(extended: []),
    SFTPAttributes(extended: [pair, SFTPExtensionPair(name: [], value: [])]),
    SFTPAttributes(
        size: 0, owner: .init(uid: 0, gid: .max), permissions: 0, times: .init(accessed: 3, modified: 4),
        extended: [pair]),
]

private let requests: [SFTPRequest] =
    [
        .initialize(version: 3, extensions: []),
        .initialize(version: 3, extensions: [pair, pair]),
        .open(id: 1, path: notUTF8, flags: [.write, .create, .truncate], attributes: SFTPAttributes()),
        .open(id: 1, path: [], flags: SFTPOpenFlags(rawValue: 0xffff_ffc0), attributes: SFTPAttributes(size: 1)),
        .close(id: 2, handle: [0, 1]),
        .close(id: 2, handle: []),
        .read(id: 3, handle: [1], offset: .max, length: .max),
        .write(id: 4, handle: [1], offset: 1 << 40, data: Data([1, 2, 3])),
        .write(id: 4, handle: [], offset: 0, data: Data()),
        .lstat(id: 5, path: bytes("/lstat")),
        .fstat(id: 6, handle: bytes("fstat")),
        .fsetstat(id: 7, handle: [1], attributes: SFTPAttributes(permissions: 1)),
        .opendir(id: 8, path: bytes("/opendir")),
        .readdir(id: 9, handle: bytes("readdir")),
        .remove(id: 10, path: bytes("/remove")),
        .mkdir(id: 11, path: bytes("/mkdir"), attributes: SFTPAttributes(permissions: 0o755)),
        .rmdir(id: 12, path: bytes("/rmdir")),
        .realpath(id: 13, path: bytes(".")),
        .realpath(id: 13, path: []),
        .stat(id: 14, path: bytes("/stat")),
        .rename(id: 15, from: bytes("/from"), to: notUTF8),
        .readlink(id: 16, path: bytes("/readlink")),
        .symlink(id: 17, first: bytes("first"), second: bytes("second")),
        .extended(id: .max, name: bytes("x@example.org"), body: [1, 2, 3]),
        .extended(id: 0, name: [], body: []),
    ] + attributeSamples.map { .setstat(id: 18, path: bytes("/setstat"), attributes: $0) }

private let replies: [SFTPReply] =
    [
        .version(version: 3, extensions: []),
        .version(version: .max, extensions: [pair, pair]),
        .status(id: 1, code: .failure, text: nil),
        .status(id: 1, code: .endOfFile, text: SFTPStatusText(message: bytes("End"))),
        .status(id: 1, code: .ok, text: SFTPStatusText(message: [], language: [])),
        .status(
            id: 1, code: SFTPStatusCode(rawValue: 4000), text: SFTPStatusText(message: notUTF8, language: bytes("en"))),
        .handle(id: 2, handle: [0, 1]),
        .handle(id: 2, handle: []),
        .data(id: 3, data: Data([1, 2, 3])),
        .data(id: 3, data: Data()),
        .name(id: 4, names: []),
        .name(
            id: 4,
            names: attributeSamples.map {
                SFTPName(filename: notUTF8, longname: bytes("-rw-r--r--"), attributes: $0)
            }),
        .extendedReply(id: 5, body: [1, 2, 3]),
        .extendedReply(id: 5, body: []),
    ] + attributeSamples.map { .attributes(id: 6, attributes: $0) }

private let captures = ["openssh10.0", "sftpgo2.7"].flatMap { server in
    ["openssh", "spike-get", "spike-put"].map { "\(server)-\($0)" }
}

struct Hostile: CustomTestStringConvertible, Sendable {
    let name: String
    var direction = Direction.s2c
    let bytes: Data
    var testDescription: String { name }
}

private let hostile = [
    Hostile(name: "packet one byte above the limit, length only", bytes: Data(u32(UInt32(sftpPacketLimit) + 1))),
    Hostile(name: "packet of 4 GiB, length only", bytes: Data(u32(.max))),
    Hostile(name: "length 0", bytes: Data(u32(0))),
    Hostile(name: "packet without an id", bytes: raw(102)),
    Hostile(name: "string one byte too long", bytes: raw(102, u32(1), u32(5), bytes("abcd"))),
    Hostile(name: "string of 4 GiB", bytes: raw(102, u32(1), u32(.max), bytes("abcd"))),
    Hostile(name: "payload one byte too long", bytes: raw(103, u32(1), u32(5), bytes("abcd"))),
    Hostile(name: "payload of 4 GiB", bytes: raw(103, u32(1), u32(.max), bytes("abcd"))),
    Hostile(name: "2^32 - 1 names", bytes: raw(104, u32(1), u32(.max), [UInt8](repeating: 0, count: 12))),
    Hostile(name: "2^32 - 1 extended attributes", bytes: raw(105, u32(1), u32(0x8000_0000), u32(.max), u32(0), u32(0))),
    Hostile(name: "unknown attribute flag", bytes: raw(105, u32(1), u32(0x10))),
    Hostile(name: "extension name without a value", bytes: raw(2, u32(3), u32(1), bytes("a"))),
    Hostile(name: "bytes after the last field", bytes: raw(102, u32(1), u32(1), bytes("ab"))),
    Hostile(name: "unknown reply", bytes: raw(99)),
    Hostile(name: "unknown request", direction: .c2s, bytes: raw(21)),
    Hostile(name: "a request as a reply", bytes: SFTPRequest.close(id: 1, handle: [1]).encoded()),
    Hostile(name: "a reply as a request", direction: .c2s, bytes: SFTPReply.handle(id: 1, handle: [1]).encoded()),
]

// MARK: Helpers

enum Direction: String, Decodable, Sendable { case c2s, s2c }

private struct Vector: Decodable {
    let name: String
    let direction: Direction
    let hex: String
    let error: String?

    /// The details of the failures that `error` stands for, or nil if it is unknown. A count that does not fit is
    /// `truncated` too.
    var expectedDetails: [String]? {
        switch error?.prefix(while: { $0 != "(" }) {
        case "tooLong": ["SFTP packet too long"]
        case "badLength": ["SFTP packet without a type"]
        case "truncated":
            ["SFTP packet ends within a field", "SFTP packet is too short for its count of entries"]
        case "trailingBytes": ["SFTP packet with bytes after its last field"]
        case "unknownType": ["SFTP packet of an unknown type"]
        default: nil
        }
    }

    func bytes() throws -> Data {
        let digits = Array(hex.utf8)
        return Data(
            try stride(from: 0, to: digits.count, by: 2).map {
                try #require(UInt8(String(decoding: digits[$0..<$0 + 2], as: UTF8.self), radix: 16))
            })
    }
}

private func vectors() throws -> [Vector] {
    try JSONDecoder().decode([Vector].self, from: Fixtures.data("sftp/vectors.json"))
}

private func captured(_ name: String, _ direction: Direction) throws -> Data {
    try Fixtures.data("sftp/\(name).\(direction.rawValue).bin")
}

private let countTooLarge = VFSError.protocolViolation(detail: "SFTP packet is too short for its count of entries")

private func isProtocolViolation(_ error: VFSError?) -> Bool {
    if case .protocolViolation = error { true } else { false }
}

private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

private func u32(_ value: UInt32) -> [UInt8] {
    [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: value >> $0) }
}

/// A packet as it is on the wire, built without the codec.
private func raw(_ type: UInt8, _ fields: [UInt8]...) -> Data {
    let body = [type] + fields.joined()
    return Data(u32(UInt32(body.count)) + body)
}

/// The only packet in `bytes`, or nil if it is not complete.
private func decodeOne<Packet: SFTPPacket>(_: Packet.Type, _ bytes: Data) throws -> Packet? {
    var decoder = SFTPPacketDecoder<Packet>()
    decoder.append(bytes)
    let packet = try decoder.next()
    #expect(try decoder.next() == nil)
    return packet
}

private func expectRoundTrip<Packet: SFTPPacket>(_ packet: Packet) throws {
    let encoded = packet.encoded()
    #expect(encoded.prefix(4) == Data(u32(UInt32(encoded.count - 4))))
    #expect(encoded[4] == packet.typeByte)
    #expect(try decodeOne(Packet.self, encoded) == packet)
}

private func expectLastingFailure<Packet: SFTPPacket>(_: Packet.Type, _ bytes: Data) throws {
    var decoder = SFTPPacketDecoder<Packet>()
    decoder.append(bytes)
    let first = #expect(throws: VFSError.self) { try decoder.next() }
    #expect(isProtocolViolation(first))
    // More input does not make it recover.
    decoder.append(raw(102, u32(1), u32(0)))
    let second = #expect(throws: VFSError.self) { try decoder.next() }
    #expect(second == first)
}

/// What a decoder makes of a stream. The packets are encoded again, so that both directions have the same type;
/// equal bytes are equal packets.
private struct Outcome: Equatable {
    var packets: [Data] = []
    var failure: VFSError?
}

private func outcome(_ direction: Direction, _ chunks: [Data]) throws -> Outcome {
    switch direction {
    case .c2s: try outcome(SFTPRequest.self, chunks)
    case .s2c: try outcome(SFTPReply.self, chunks)
    }
}

private func outcome<Packet: SFTPPacket>(_: Packet.Type, _ chunks: [Data]) throws -> Outcome {
    var decoder = SFTPPacketDecoder<Packet>()
    var outcome = Outcome()
    do {
        for chunk in chunks {
            decoder.append(chunk)
            while let packet = try decoder.next() { outcome.packets.append(packet.encoded()) }
        }
    } catch let error as VFSError {
        outcome.failure = error
    }
    return outcome
}

private func expectSameWhenSplit(_ direction: Direction, _ bytes: Data, _ name: Comment) throws {
    let whole = try outcome(direction, [bytes])
    for index in 0...bytes.count {
        #expect(try outcome(direction, [bytes.prefix(index), bytes.dropFirst(index)]) == whole, name)
    }
    #expect(try outcome(direction, bytes.map { Data([$0]) }) == whole, name)
}
