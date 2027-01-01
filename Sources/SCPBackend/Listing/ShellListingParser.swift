import Foundation
import VFS

/// Reads what `ls` printed between the markers (protocols.md section 5.5). Every line, the last one too, ends with a
/// newline. A listing that breaks a limit of security.md section 4.2 throws `VFSError.protocolViolation`.
package struct ShellListingParser: Sendable {
    /// Lines that do not parse.
    package private(set) var skippedLines = 0
    /// Lines that parsed, the folder itself and its parent included: a folder that `ls` could read has them.
    package private(set) var parsedLines = 0
    /// Entries that were dropped because their name could lead out of the folder.
    package private(set) var unsafeNames = 0

    private let format: ShellListingLine.Format
    private var lines: LineLimits
    private var pending: [UInt8] = []
    /// What the second pass over a BusyBox folder would list again.
    private var held: [ShellListingLine] = []

    /// `limit` is for the lines of the listing and the records of the second pass together.
    package init(_ variant: ListingVariant, now: Date, limit: Int = 1_000_000) {
        format = ShellListingLine.Format(variant, now: now)
        lines = LineLimits(limit: limit)
    }

    /// The entries in the lines that `bytes` completes, except those that `finish` returns. A throw is final: the whole
    /// listing has failed.
    package mutating func parse(_ bytes: Data) throws -> [Entry] {
        var result: [Entry] = []
        var start = 0
        var unread = pending.count  // there is no newline before it
        pending.append(contentsOf: bytes)
        while let end = pending[unread...].firstIndex(of: UInt8(ascii: "\n")) {
            try lines.add(length: end - start)
            if let entry = entry(pending[start..<end]) { result.append(entry) }
            start = end + 1
            unread = start
        }
        try LineLimits.check(length: pending.count - start)
        pending.removeFirst(start)
        return result
    }

    /// To be called at the end of the listing. Throws if more than half of the lines did not parse, because then this
    /// is no listing. `recovery` is not nil when a second pass is needed: it holds entries that `entries` lacks.
    package mutating func finish() throws -> (entries: [Entry], recovery: RecoveryPass?) {
        if !pending.isEmpty {
            // The last line was cut off.
            try lines.add(length: pending.count)
            skippedLines += 1
            pending = []
        }
        guard skippedLines <= lines.count - skippedLines else {
            throw VFSError.protocolViolation(detail: "unknown format of a shell listing")
        }
        defer { held = [] }
        guard held.contains(where: \.hasQuestionMark) else { return (held.map { $0.entry() }, nil) }
        return ([], RecoveryPass(held: held, format: format, lines: lines))
    }

    /// nil for a line that is dropped or held back.
    private mutating func entry(_ text: ArraySlice<UInt8>) -> Entry? {
        if lines.count == 1, Self.isTotal(text) { return nil }
        guard let line = ShellListingLine(text, format) else {
            skippedLines += 1
            return nil
        }
        parsedLines += 1
        // The folder itself and its parent.
        if line.kind == .directory, line.name.elementsEqual(".".utf8) || line.name.elementsEqual("..".utf8) {
            return nil
        }
        guard line.isNameSafe else {
            unsafeNames += 1
            return nil
        }
        if format.variant == .busybox, line.isListedAgain {
            held.append(line)
            return nil
        }
        return line.entry()
    }

    /// `total 112`.
    private static func isTotal(_ text: ArraySlice<UInt8>) -> Bool {
        let number = text.dropFirst(6)
        return text.starts(with: "total ".utf8) && !number.isEmpty && number.allSatisfy(isDigit)
    }
}

/// Counts the lines of a listing, and also those that give no entry, because a hostile server can send them without end.
struct LineLimits: Sendable {
    static let longest = 32 * 1024

    let limit: Int
    private(set) var count = 0

    init(limit: Int) {
        self.limit = limit
    }

    mutating func add(length: Int) throws {
        try Self.check(length: length)
        count += 1
        guard count <= limit else { throw VFSError.protocolViolation(detail: "shell listing with too many lines") }
    }

    static func check(length: Int) throws {
        guard length <= longest else {
            throw VFSError.protocolViolation(detail: "line of a shell listing too long")
        }
    }
}
