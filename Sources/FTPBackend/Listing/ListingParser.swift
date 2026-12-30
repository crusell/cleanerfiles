import Foundation
import NIOCore
import VFS

/// Reads what the server sends for `MLSD` or `LIST` into entries (protocols.md section 6.7). A listing that breaks a
/// limit of security.md section 4.2 throws `VFSError.protocolViolation`.
package struct ListingParser {
    package enum Command: Sendable {
        case mlsd, list
    }

    /// Lines that do not parse.
    package private(set) var skippedLines = 0
    /// Entries that were dropped because their name could lead out of the folder.
    package private(set) var unsafeNames = 0
    /// Lines that parse, also those that give no entry, such as the listed folder itself.
    private(set) var readLines = 0
    private var allLines = 0

    private let command: Command
    private let encoding: String.Encoding
    private let clock: ServerClock
    private let limit: Int
    private var pending = ByteBuffer()

    /// `encoding` is that of the names, whose bytes are kept, and of the dates. `timeZone` is for `LIST`, whose times name no zone.
    package init(
        _ command: Command, encoding: String.Encoding = .utf8, timeZone: TimeZone = .gmt, now: Date,
        limit: Int = 1_000_000
    ) {
        self.command = command
        self.encoding = encoding
        clock = ServerClock(timeZone: timeZone, encoding: encoding, now: now)
        self.limit = limit
    }

    /// The entries in the lines that `bytes` completes.
    package mutating func parse(_ bytes: ByteBuffer) throws -> [Entry] {
        pending.writeImmutableBuffer(bytes)
        var result: [Entry] = []
        while let line = try pending.readLine() {
            if let entry = try entry(line[...]) { result.append(entry) }
        }
        pending.discardReadBytes()
        return result
    }

    /// To be called at the end of the listing: the last line can lack its end. Throws if more than half of the lines
    /// did not parse, because then this is no listing.
    package mutating func finish() throws -> [Entry] {
        let last = pending.readableBytes > 0 ? try parse(ByteBuffer(string: "\n")) : []
        guard skippedLines <= readLines else {
            throw VFSError.protocolViolation(detail: "unknown format of an FTP listing")
        }
        return last
    }

    /// nil for a line that is dropped.
    private mutating func entry(_ text: ArraySlice<UInt8>) throws -> Entry? {
        // Lines that give no entry count too, because a hostile server can send them without end.
        allLines += 1
        guard allLines <= limit else {
            throw VFSError.protocolViolation(detail: "FTP listing with too many lines")
        }
        if text.isEmpty { return nil }
        guard let content = command == .mlsd ? ListingLine.facts(text) : ListingLine.list(text, clock) else {
            skippedLines += 1
            return nil
        }
        readLines += 1
        guard case .entry(let line) = content else { return nil }
        // Most listings start with the folder itself and its parent.
        if line.kind == .directory, line.name.elementsEqual(".".utf8) || line.name.elementsEqual("..".utf8) {
            return nil
        }
        let name = FileName(raw: Data(line.name), display: Self.decoded(line.name, encoding))
        guard name.isPathComponent else {
            unsafeNames += 1
            return nil
        }
        return Self.entry(line, named: name, encoding)
    }

    /// The entry in the one line of a reply to `MLST`, which can start with a space and name the whole path. nil for a line
    /// that is none.
    static func entry(mlst line: [UInt8], named name: FileName, _ encoding: String.Encoding) -> Entry? {
        let line = line.drop { $0 == UInt8(ascii: " ") }
        guard case .entry(let facts)? = ListingLine.facts(line, keepsFolder: true) else { return nil }
        return entry(facts, named: name, encoding)
    }

    private static func entry(_ line: ListingLine, named name: FileName, _ encoding: String.Encoding) -> Entry {
        let decoded = { (bytes: ArraySlice<UInt8>) in Self.decoded(bytes, encoding) }
        return Entry(
            name: name, kind: line.kind, size: line.kind == .directory ? nil : line.size, modified: line.modified,
            created: line.created,
            permissions: line.mode.map {
                POSIXPermissions(mode: $0 & 0o7777, owner: line.owner.map(decoded), group: line.group.map(decoded))
            },
            symlinkTarget: line.target.flatMap { $0.isEmpty ? nil : decoded($0) },
            isHidden: name.raw.first == UInt8(ascii: "."), backendSpecific: [:])
    }

    static func decoded(_ bytes: some Collection<UInt8>, _ encoding: String.Encoding) -> String {
        String(bytes: bytes, encoding: encoding) ?? String(decoding: bytes, as: UTF8.self)
    }
}
