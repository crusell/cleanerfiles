import Foundation
import VFS

/// The largest value of a packet's length field: 256 KiB of payload and 1 KiB for the rest (protocols.md section 4.2,
/// security.md section 4.2).
let sftpPacketLimit = 256 * 1024 + 1024

/// A packet of SFTP version 3 (draft-ietf-secsh-filexfer-02).
protocol SFTPPacket: Equatable, Sendable {
    var typeByte: UInt8 { get }
    /// Reads the type byte and the fields. The decoder checks that nothing is left after them.
    init(from reader: inout SFTPPacketReader) throws
    /// The whole packet with its length prefix.
    func encoded() -> Data
}

/// Cuts a stream of bytes into packets, however the bytes were split on the way. Every failure is a
/// `protocolViolation` and is final: the stream cannot be read past it, so `next` throws it again.
struct SFTPPacketDecoder<Packet: SFTPPacket> {
    private var buffer: [UInt8] = []
    /// Where the next packet starts. The bytes before it are used and go at the next `append`, not at every `next`,
    /// so that many packets in one chunk are not moved again and again.
    private var position = 0

    mutating func append(_ bytes: Data) {
        buffer.removeFirst(position)
        position = 0
        buffer.append(contentsOf: bytes)
    }

    /// nil if there is no whole packet yet.
    mutating func next() throws -> Packet? {
        guard buffer.count - position >= 4 else { return nil }
        var prefix = SFTPPacketReader(buffer, position..<position + 4)
        // Checked before the packet is waited for.
        let length = Int(try prefix.uint32())
        guard length <= sftpPacketLimit else { throw VFSError.protocolViolation(detail: "SFTP packet too long") }
        guard length > 0 else { throw VFSError.protocolViolation(detail: "SFTP packet without a type") }
        let start = position + 4
        guard buffer.count - start >= length else { return nil }
        var reader = SFTPPacketReader(buffer, start..<start + length)
        let packet = try Packet(from: &reader)
        try reader.expectEnd()
        position = start + length
        return packet
    }
}

/// Reads the fields of one packet and never past its end. The bytes come from the server: lengths and counts are
/// checked against what is left of the packet, and no capacity is reserved from them.
struct SFTPPacketReader {
    private let buffer: [UInt8]
    private var position: Int
    private let end: Int

    /// `packet` is the range of the packet in `buffer`, without the length prefix.
    init(_ buffer: [UInt8], _ packet: Range<Int>) {
        self.buffer = buffer
        position = packet.lowerBound
        end = packet.upperBound
    }

    var remaining: Int { end - position }

    /// Throws if something is left after the last field.
    func expectEnd() throws {
        guard remaining == 0 else {
            throw VFSError.protocolViolation(detail: "SFTP packet with bytes after its last field")
        }
    }

    /// All fields are taken here.
    private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
        guard count <= remaining else {
            throw VFSError.protocolViolation(detail: "SFTP packet ends within a field")
        }
        defer { position += count }
        return buffer[position..<position + count]
    }

    mutating func uint8() throws -> UInt8 {
        try take(1).first!
    }

    mutating func uint32() throws -> UInt32 {
        try take(4).reduce(0) { $0 << 8 | UInt32($1) }
    }

    mutating func uint64() throws -> UInt64 {
        try take(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    mutating func string() throws -> [UInt8] {
        Array(try take(Int(try uint32())))
    }

    /// A string that holds the content of a file.
    mutating func payload() throws -> Data {
        Data(try take(Int(try uint32())))
    }

    mutating func rest() throws -> [UInt8] {
        Array(try take(remaining))
    }

    /// The number of entries that follow, each of which takes at least `size` bytes.
    mutating func count(ofEntriesOfAtLeast size: Int) throws -> Int {
        let count = Int(try uint32())
        guard count <= remaining / size else {
            throw VFSError.protocolViolation(detail: "SFTP packet is too short for its count of entries")
        }
        return count
    }
}

extension VFSError {
    static let unknownSFTPPacketType = protocolViolation(detail: "SFTP packet of an unknown type")
}
