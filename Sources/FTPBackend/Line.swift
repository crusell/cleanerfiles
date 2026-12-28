import NIOCore
import VFS

extension ByteBuffer {
    /// Takes a line without its end, which is a line feed with or without a carriage return. nil if the buffer does
    /// not hold all of it yet. The longest line of a reply or a listing is 8 KiB (security.md section 4.2).
    mutating func readLine() throws -> [UInt8]? {
        let longest = 8 * 1024
        let tooLong = VFSError.protocolViolation(detail: "line from the FTP server too long")
        guard let end = readableBytesView.prefix(longest + 2).firstIndex(of: UInt8(ascii: "\n")) else {
            if readableBytes >= longest + 2 { throw tooLong }
            return nil
        }
        var line = readBytes(length: end - readerIndex + 1) ?? []
        line.removeLast()
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        guard line.count <= longest else { throw tooLong }
        return line
    }
}

func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

/// Digits only and at most five of them, so that it cannot overflow.
func number(_ digits: ArraySlice<UInt8>) -> Int? {
    guard (1...5).contains(digits.count), digits.allSatisfy(isDigit) else { return nil }
    return digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
}
