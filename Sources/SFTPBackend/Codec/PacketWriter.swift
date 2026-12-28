import Foundation

/// Builds one packet: the length prefix, the type and the fields.
struct SFTPPacketWriter {
    private var bytes: Data

    /// `payload` is the size of the large field of the packet, if it has one, so that it is copied only once.
    init(type: UInt8, payload: Int = 0) {
        // 512 bytes hold the other fields of such a packet: a handle has at most 256.
        bytes = Data(capacity: payload + 512)
        uint32(0)  // the length, which `finish` fills in
        bytes.append(type)
    }

    mutating func uint32(_ value: UInt32) {
        for shift in stride(from: 24, through: 0, by: -8) { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }

    mutating func uint64(_ value: UInt64) {
        uint32(UInt32(truncatingIfNeeded: value >> 32))
        uint32(UInt32(truncatingIfNeeded: value))
    }

    mutating func string(_ value: [UInt8]) {
        uint32(UInt32(value.count))
        bytes.append(contentsOf: value)
    }

    mutating func payload(_ value: Data) {
        uint32(UInt32(value.count))
        bytes.append(value)
    }

    /// Bytes without a length, at the end of a packet.
    mutating func rest(_ value: [UInt8]) {
        bytes.append(contentsOf: value)
    }

    consuming func finish() -> Data {
        let length = UInt32(bytes.count - 4)
        for index in 0..<4 { bytes[index] = UInt8(truncatingIfNeeded: length >> (24 - 8 * index)) }
        return bytes
    }
}
