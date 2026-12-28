import NIOCore
import VFS

/// One reply on the control connection.
package struct Reply: Equatable, Sendable {
    package let code: Int
    /// The text of each line without its code, as the server sent it: it is not always valid UTF-8.
    package let lines: [[UInt8]]

    package init(code: Int, lines: [[UInt8]]) {
        self.code = code
        self.lines = lines
    }
}

/// Reads replies from the control connection. A reply that breaks a limit of security.md section 4.2, or that is none,
/// throws `VFSError.protocolViolation`, and the connection cannot be used after that.
package struct ReplyParser: NIOSingleStepByteToMessageDecoder {
    package typealias InboundOut = Reply

    private static let longestLine = 8 * 1024
    private static let mostLines = 1000

    /// The multi-line reply whose last line has not arrived yet.
    private var unfinished: (code: Int, lines: [[UInt8]])?

    package init() {}

    /// The next reply, or nil if `buffer` does not hold all of it yet.
    package mutating func decode(buffer: inout ByteBuffer) throws -> Reply? {
        while let line = try Self.line(from: &buffer) {
            let start = Self.start(of: line)
            guard let code = unfinished?.code, let count = unfinished?.lines.count else {
                guard let start else { throw VFSError.protocolViolation(detail: "not an FTP reply") }
                if start.isLast { return Reply(code: start.code, lines: [start.text]) }
                unfinished = (start.code, [start.text])
                continue
            }
            guard count < Self.mostLines else {
                throw VFSError.protocolViolation(detail: "FTP reply with too many lines")
            }
            // Some servers repeat the code in front of every line.
            let ownLine = start?.code == code ? start : nil
            unfinished?.lines.append(ownLine?.text ?? line)
            if ownLine?.isLast == true {
                defer { unfinished = nil }
                return unfinished.map(Reply.init)
            }
        }
        return nil
    }

    /// A reply that the end of the connection cut off is dropped. The end itself is what the session reports.
    package mutating func decodeLast(buffer: inout ByteBuffer, seenEOF: Bool) throws -> Reply? {
        if let reply = try decode(buffer: &buffer) { return reply }
        buffer.moveReaderIndex(to: buffer.writerIndex)
        return nil
    }

    /// Takes a line without its end, which is a line feed with or without a carriage return.
    private static func line(from buffer: inout ByteBuffer) throws -> [UInt8]? {
        let tooLong = VFSError.protocolViolation(detail: "FTP reply line too long")
        guard let length = buffer.readableBytesView.prefix(longestLine + 2).firstIndex(of: UInt8(ascii: "\n")) else {
            if buffer.readableBytes >= longestLine + 2 { throw tooLong }
            return nil
        }
        var line = buffer.readBytes(length: length - buffer.readerIndex + 1) ?? []
        line.removeLast()
        if line.last == UInt8(ascii: "\r") { line.removeLast() }
        guard line.count <= longestLine else { throw tooLong }
        return line
    }

    /// Splits `220 text` (the last or only line of a reply) and `220-text`. nil for any other line.
    private static func start(of line: [UInt8]) -> (code: Int, isLast: Bool, text: [UInt8])? {
        guard line.count >= 3, let code = number(line[..<3]), (100...599).contains(code) else { return nil }
        guard line.count > 3 else { return (code, true, []) }
        guard line[3] == UInt8(ascii: " ") || line[3] == UInt8(ascii: "-") else { return nil }
        return (code, line[3] == UInt8(ascii: " "), Array(line[4...]))
    }
}

extension Reply {
    /// The port in a `227` (`PASV`) or `229` (`EPSV`) reply. An address in the reply is not reported, because it must
    /// never be used, and a port below 1024 is refused (security.md section 4.2).
    package func passivePort() throws -> Int {
        let port = lines.lazy.compactMap { code == 229 ? Self.extendedPort($0) : Self.port($0) }.first
        guard let port, (1024...65535).contains(port) else {
            throw VFSError.protocolViolation(detail: "no usable port in the reply to PASV or EPSV")
        }
        return port
    }

    /// `h1,h2,h3,h4,p1,p2`, with or without brackets around it.
    private static func port(_ text: [UInt8]) -> Int? {
        let comma = UInt8(ascii: ",")
        for var run in text.split(whereSeparator: { !isDigit($0) && $0 != comma }) {
            // Punctuation of the text around the numbers.
            run = run.drop { $0 == comma }
            while run.last == comma { run.removeLast() }
            let fields = run.split(separator: comma, omittingEmptySubsequences: false)
            let bytes = fields.compactMap(number).filter { $0 <= 255 }
            if fields.count == 6, bytes.count == 6 { return bytes[4] * 256 + bytes[5] }
        }
        return nil
    }

    /// `(|||port|)`, or with a protocol and an address: `(|2|::1|port|)`. Any character can take the place of `|`.
    private static func extendedPort(_ text: [UInt8]) -> Int? {
        for open in text.indices where text[open] == UInt8(ascii: "(") {
            // Enough for the longest address, and a line full of brackets stays cheap.
            let inside = text[(open + 1)...].prefix(64)
            guard let delimiter = inside.first, !isDigit(delimiter) else { continue }
            let fields = inside.split(separator: delimiter, maxSplits: 4, omittingEmptySubsequences: false)
            if fields.count == 5, fields[4].first == UInt8(ascii: ")"), let port = number(fields[3]) { return port }
        }
        return nil
    }
}

/// What the server says it supports in its reply to `FEAT` (RFC 2389).
package struct Features: Equatable, Sendable {
    /// Parameters by command, in upper case. A server can list a command more than once, such as `AUTH`.
    private var parameters: [String: [String]] = [:]

    /// Empty for a server that does not know `FEAT` or has nothing to list.
    package init(_ reply: Reply) {
        guard reply.code == 211 else { return }
        for line in reply.lines.dropFirst().dropLast() {
            let words = line.split(separator: UInt8(ascii: " "), maxSplits: 1).map {
                String(decoding: $0, as: UTF8.self)
            }
            guard let command = words.first?.uppercased() else { continue }
            parameters[command, default: []] += words.dropFirst()
        }
    }

    package func supports(_ command: String) -> Bool { self[command] != nil }

    package subscript(_ command: String) -> [String]? { parameters[command.uppercased()] }

    /// The facts that the server sends with `MLSD` and `MLST`, in lower case (RFC 3659). Facts that it knows but does
    /// not send are left out.
    package var mlstFacts: Set<String> {
        let facts = (self["MLST"] ?? []).flatMap { $0.lowercased().split(separator: ";") }
        return Set(facts.filter { $0.hasSuffix("*") }.map { String($0.dropLast()) })
    }
}

private func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

/// Digits only and at most five of them, so that it cannot overflow.
private func number(_ digits: ArraySlice<UInt8>) -> Int? {
    guard (1...5).contains(digits.count), digits.allSatisfy(isDigit) else { return nil }
    return digits.reduce(0) { $0 * 10 + Int($1 - UInt8(ascii: "0")) }
}
