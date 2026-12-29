import Foundation
import VFS

/// The second pass over a BusyBox folder (protocols.md section 5.5), whose `ls` prints `?` for bytes that it finds
/// unprintable. A script prints a record for each link and each such name: the raw name, `/`, one line of
/// `ls -land --full-time` and, for a link, its raw target, each of the last two with a newline.
package struct RecoveryPass: Sendable {
    /// `backendSpecific` of an entry that is kept although its name or link target is uncertain.
    /// For display only: no engine or backend code may branch on it (architecture.md section 4.3).
    package static let uncertainMark = ["nameIsUncertain": "1"]

    private struct Record {
        /// The name in the listing.
        let listedName: [UInt8]
        let line: ShellListingLine
    }

    private let held: [ShellListingLine]
    private let format: ShellListingLine.Format
    private var lines: LineLimits
    private var pending: [UInt8] = []
    /// How long `pending` must be before it is read again.
    private var nextRead = 0
    private var records: [Record] = []
    private var hasFailed = false

    /// `lines` has counted those of the listing.
    init(held: [ShellListingLine], format: ShellListingLine.Format, lines: LineLimits) {
        self.held = held
        self.format = format
        self.lines = lines
    }

    /// A throw is final: the whole listing has failed.
    package mutating func parse(_ bytes: Data) throws {
        pending.append(contentsOf: bytes)
        // An unfinished record is read again from its start, so not for each of the tiny pieces that a server can send.
        guard pending.count >= nextRead else { return }
        try readRecords(isAtEnd: false)
        nextRead = min(pending.count * 2, LineLimits.longest + 1)
    }

    /// `succeeded`: the script ended with status 0. `unsafeNames` counts the records of this pass that were dropped
    /// because of their name; add it to the parser's count. `isIncomplete`: the listing may lack entries or show
    /// uncertain names.
    package consuming func finish(succeeded: Bool) -> (entries: [Entry], unsafeNames: Int, isIncomplete: Bool) {
        // Only a limit throws. The pass has then failed, as with any other record that cannot be read.
        if (try? readRecords(isAtEnd: true)) == nil { hasFailed = true }
        let isUsed = succeeded && !hasFailed && pending.isEmpty

        var places = Dictionary(grouping: held.indices.reversed()) { held[$0].name }
        var isReplaced = [Bool](repeating: false, count: held.count)
        var isUncertain = held.map(\.hasQuestionMark)
        var recovered: [Entry] = []
        var unsafeNames = 0
        for record in records {
            let place = places[record.listedName]?.popLast()
            if !record.line.isNameSafe {
                unsafeNames += 1
                if let place { isUncertain[place] = true }
            } else if isUsed {
                recovered.append(record.line.entry())
                if let place { isReplaced[place] = true }
            }
        }

        let kept = held.indices.filter { !isReplaced[$0] }
        let entries = kept.map { held[$0].entry(backendSpecific: isUncertain[$0] ? Self.uncertainMark : [:]) }
        return (
            entries + recovered, unsafeNames, !isUsed || unsafeNames > 0 || kept.contains { isUncertain[$0] }
        )
    }

    private mutating func readRecords(isAtEnd: Bool) throws {
        var start = 0
        while let end = readRecord(at: start, isAtEnd: isAtEnd) {
            try lines.add(length: end - start)
            start = end + 1
        }
        try LineLimits.check(length: pending.count - start)
        pending.removeFirst(start)
    }

    /// The index of the newline that ends the record at `start`; nil if more bytes are needed.
    private mutating func readRecord(at start: Int, isAtEnd: Bool) -> Int? {
        // What follows a record that does not parse is not kept, but it still counts as lines.
        if hasFailed { return newline(from: start) }
        guard let slash = pending[start...].firstIndex(of: UInt8(ascii: "/")), let lineEnd = newline(from: slash) else {
            return nil
        }
        guard var line = ShellListingLine(pending[(slash + 1)..<lineEnd], format) else {
            hasFailed = true
            return lineEnd
        }
        let listedName = line.name
        line.name = Array(pending[start..<slash])
        var end = lineEnd
        if line.kind == .symlink {
            guard let targetEnd = endOfTarget(from: lineEnd + 1, size: line.size, record: start, isAtEnd: isAtEnd)
            else {
                return nil
            }
            line.target = Array(pending[(lineEnd + 1)..<targetEnd])
            end = targetEnd
        }
        records.append(Record(listedName: listedName, line: line))
        return end
    }

    /// The target can hold newlines, so it has the length that the line says if a newline follows there. If not, the
    /// target has changed, could not be read or is in `/proc`, and goes to the next newline.
    private func endOfTarget(from start: Int, size: UInt64?, record: Int, isAtEnd: Bool) -> Int? {
        // One that would make the record too long is not waited for.
        if let size = size.flatMap({ Int(exactly: $0) }), size <= LineLimits.longest - (start - record) {
            let end = start + size
            if end < pending.count {
                if pending[end] == UInt8(ascii: "\n") { return end }
            } else if !isAtEnd {
                return nil
            }
        }
        return newline(from: start)
    }

    private func newline(from start: Int) -> Int? { pending[start...].firstIndex(of: UInt8(ascii: "\n")) }
}

extension ShellListingLine {
    /// The name or the target may have been changed by BusyBox.
    var hasQuestionMark: Bool { name.contains(UInt8(ascii: "?")) || target.contains(UInt8(ascii: "?")) }

    /// Whether the script of the second pass prints a record for this entry.
    var isListedAgain: Bool {
        kind == .symlink || name.contains { $0 == UInt8(ascii: "?") || !(0x20...0x7E).contains($0) }
    }
}
