import Foundation
import VFS

/// What one line of a listing says. The name is not checked yet.
struct ListingLine {
    enum Content {
        case entry(ListingLine)
        /// Part of the listing, such as `total 112` or the listed folder itself.
        case other
    }

    var kind = Entry.Kind.other
    var size: UInt64?
    var modified: Timestamp?
    var created: Timestamp?
    var mode: UInt16?
    var owner: ArraySlice<UInt8>?
    var group: ArraySlice<UInt8>?
    var target: ArraySlice<UInt8>?
    var name: ArraySlice<UInt8>
}

// MARK: MLSD

extension ListingLine {
    /// `fact=value;fact=value; name` (RFC 3659 section 7). With `keepsFolder` the listed folder itself is an entry too.
    static func facts(_ line: ArraySlice<UInt8>, keepsFolder: Bool = false) -> Content? {
        // Without facts, the line is a space and the name.
        if line.first == UInt8(ascii: " ") { return .entry(ListingLine(name: line.dropFirst())) }
        // The target of a link can hold a space.
        guard let end = line.firstRange(of: Array("; ".utf8)) else { return nil }
        var result = ListingLine(name: line[end.upperBound...])

        var isListedFolder = false
        for fact in line[..<end.lowerBound].split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false) {
            guard let equals = fact.firstIndex(of: UInt8(ascii: "=")) else { return nil }
            let value = fact[(equals + 1)...]
            switch String(decoding: fact[..<equals], as: UTF8.self).lowercased() {
            case "type":
                // Not in the RFC, but common: `OS.unix=slink:/target` and `OS.unix=symlink`.
                let parts = value.split(separator: UInt8(ascii: ":"), maxSplits: 1)
                switch parts.first.map({ String(decoding: $0, as: UTF8.self).lowercased() }) {
                case "file": result.kind = .file
                case "dir": result.kind = .directory
                case "cdir", "pdir":
                    result.kind = .directory
                    isListedFolder = true
                case "os.unix=slink", "os.unix=symlink":
                    result.kind = .symlink
                    result.target = parts.dropFirst().first
                default: break
                }
            case "size": result.size = decimal(value)
            case "modify": result.modified = utc(value)
            case "create": result.created = utc(value)
            case "unix.mode": result.mode = UInt16(String(decoding: value, as: UTF8.self), radix: 8)
            case "unix.owner": result.owner = value
            case "unix.group": result.group = value
            default: break
            }
        }
        return isListedFolder && !keepsFolder ? .other : .entry(result)
    }

    /// `YYYYMMDDHHMMSS`, with a fraction that is not used.
    static func utc(_ value: ArraySlice<UInt8>) -> Timestamp? {
        let parts = value.split(separator: UInt8(ascii: "."), maxSplits: 1, omittingEmptySubsequences: false)
        guard let digits = parts.first, digits.count == 14, parts.dropFirst().allSatisfy({ $0.allSatisfy(isDigit) })
        else { return nil }
        let start = digits.startIndex
        let fields = [0..<4, 4..<6, 6..<8, 8..<10, 10..<12, 12..<14].compactMap {
            number(digits[(start + $0.lowerBound)..<(start + $0.upperBound)])
        }
        guard fields.count == 6 else { return nil }
        return secondsSince1970(
            year: fields[0], month: fields[1], day: fields[2], hour: fields[3], minute: fields[4], second: fields[5]
        ).map { Timestamp(seconds: $0, nanoseconds: 0, precision: .second, zoneKnown: true) }
    }
}

// MARK: LIST

// The rules follow the parsers of Apache Commons Net (Apache-2.0, Copyright 2001-2026 The Apache Software Foundation):
// UnixFTPEntryParser, NTFTPEntryParser and FTPTimestampParserImpl. The code is our own: it reads bytes, not text, and
// uses no regular expressions, which can take very long on a hostile line.
extension ListingLine {
    /// A line in the style of `ls -l` or of the DOS command `dir`. The first character tells them apart.
    static func list(_ line: ArraySlice<UInt8>, _ clock: ServerClock) -> Content? {
        let line = line.drop(while: isBlank)
        guard let first = line.first else { return .other }
        // `total 112`, in the language of the server.
        let words = line.split(maxSplits: 2, whereSeparator: isBlank)
        if words.count == 2, words[1].allSatisfy(isDigit) { return .other }
        return (isDigit(first) ? dos(line, clock) : unix(line, clock)).map(Content.entry)
    }

    /// `-rw-r--r--+ 1 owner group 1024 Jan 12 10:15 name`. The link count, owner and group can be missing, and the
    /// owner and group can hold spaces, so the line is read from the first size that a date follows.
    private static func unix(_ line: ArraySlice<UInt8>, _ clock: ServerClock) -> ListingLine? {
        guard let type = line.first, "-fdlbcempsS".utf8.contains(type), let mode = mode(line.dropFirst().prefix(9))
        else { return nil }
        let kind: Entry.Kind =
            switch Character(UnicodeScalar(type)) {
            case "-", "f": .file
            case "d": .directory
            case "l": .symlink
            default: .other
            }
        // A mark for an access control list or another attribute.
        let rest = line.dropFirst(10).trimmingPrefix(while: { "+.@".utf8.contains($0) })

        let words = rest.split(whereSeparator: isBlank)
        for (index, word) in words.enumerated() {
            guard let first = word.first, isDigit(first), word.allSatisfy({ isDigit($0) || $0 == UInt8(ascii: ",") }),
                let date = date(words[(index + 1)...], clock), date.end < line.endIndex
            else { continue }
            // `2 jan 10 4096 Jan 12 10:15 name`: not a size and a date, but a link count, an owner, a group and a size.
            if index == 0, words.count > 4, date.end == words[3].endIndex, Self.date(words[4...], clock) != nil {
                continue
            }
            var result = ListingLine(kind: kind, modified: date.modified, mode: mode, name: line[(date.end + 1)...])
            // For a device this is its number.
            if kind != .other { result.size = decimal(word) }
            // The size of a link is the length of its target, which finds the right arrow if a name holds one too.
            let arrows = kind == .symlink ? result.name.ranges(of: Array(" -> ".utf8)) : []
            let end = result.name.endIndex
            if let arrow = arrows.first(where: { result.size == UInt64(end - $0.upperBound) }) ?? arrows.first {
                result.target = result.name[arrow.upperBound...]
                result.name = result.name[..<arrow.lowerBound]
            }
            var before = words[..<index]
            if before.first?.allSatisfy(isDigit) == true { before.removeFirst() }  // the link count
            if before.last?.last == UInt8(ascii: ",") { before.removeLast() }  // the first half of `0, 27`
            // Two blanks separate the columns. Where there is only one, the owner is one word.
            let ownerWords =
                before.indices.dropFirst().first { before[$0].startIndex - before[$0 - 1].endIndex > 1 }
                .map { $0 - before.startIndex } ?? 1
            result.owner = joined(before.prefix(ownerWords))
            result.group = joined(before.dropFirst(ownerWords))
            return result
        }
        return nil

        /// The part of the line from the first word to the last.
        func joined(_ words: ArraySlice<ArraySlice<UInt8>>) -> ArraySlice<UInt8>? {
            guard let first = words.first, let last = words.last else { return nil }
            return line[first.startIndex..<last.endIndex]
        }
    }

    /// `rwxr-xr-x`. In place of `x`, a small letter stands for the special bit with the execute bit, a capital one for
    /// the special bit alone.
    private static func mode(_ letters: ArraySlice<UInt8>) -> UInt16? {
        guard letters.count == 9 else { return nil }
        var mode: UInt16 = 0
        for (index, letter) in letters.enumerated() {
            let bit: UInt16 = 0o400 >> index
            let special: UInt16 = 0o4000 >> (index / 3)
            switch (Character(UnicodeScalar(letter)), index % 3) {
            case ("-", _): break
            case ("r", 0), ("w", 1), ("x", 2): mode |= bit
            case ("s", 2), ("t", 2): mode |= bit | special
            case ("S", 2), ("T", 2), ("L", 2): mode |= special
            default: return nil
            }
        }
        return mode
    }

    /// The date at the start of `words` and the index after it: `Jan 12 10:15`, `Jan 12 2016`, `12 Jan 10:15`,
    /// `2016-01-12 10:15`, or in Japanese and Chinese `1月 12日 2016年`. `modified` is nil for a date that does not
    /// exist, such as 36 August.
    private static func date(
        _ words: ArraySlice<ArraySlice<UInt8>>, _ clock: ServerClock
    ) -> (modified: Timestamp?, end: Int)? {
        let words = Array(words.prefix(3))
        guard words.count >= 2 else { return nil }
        // Every number in a line comes here, so the lengths are checked before anything is split.
        let numbers =
            !(8...10).contains(words[0].count)
            ? [] : words[0].split(omittingEmptySubsequences: false) { "-/".utf8.contains($0) }
        if numbers.count == 3, numbers[0].count == 4, let year = number(numbers[0]), let month = short(numbers[1]),
            let day = short(numbers[2]), let time = time(words[1])
        {
            return (clock.timestamp(year: year, month: month, day: day, time: time), words[1].endIndex)
        }

        guard words.count == 3 else { return nil }
        let month: Int
        let day: Int
        if let name = monthNumber(words[0]), let number = short(words[1]) {
            (month, day) = (name, number)
        } else if let number = short(words[0]), let name = monthNumber(words[1]) {
            (month, day) = (name, number)
        } else if let first = without(clock.monthMark, words[0]).flatMap(short),
            let second = short(without(clock.dayMark, words[1]) ?? words[1])
        {
            (month, day) = (first, second)
        } else {
            return nil
        }
        let time = time(words[2])
        let digits = without(clock.yearMark, words[2]) ?? words[2]
        let year = digits.count == 4 ? number(digits) : nil
        guard time != nil || year != nil else { return nil }
        return (clock.timestamp(year: year, month: month, day: day, time: time), words[2].endIndex)
    }

    /// `01-12-16  02:30PM  <DIR>  name`, with a size in place of `<DIR>`, a year of two or four digits, or as
    /// `2016-01-12  14:30`.
    private static func dos(_ line: ArraySlice<UInt8>, _ clock: ServerClock) -> ListingLine? {
        let words = line.split(maxSplits: 3, whereSeparator: isBlank)
        guard words.count == 4 else { return nil }
        let fields = words[0].split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        let numbers = fields.compactMap(number)
        guard numbers.count == 3, fields.count == 3 else { return nil }

        let half = String(decoding: words[1].suffix(2), as: UTF8.self)
        let isAfternoon = half == "PM" || half == "pm"
        let hasTwelveHours = isAfternoon || half == "AM" || half == "am"
        guard var time = time(words[1].dropLast(hasTwelveHours ? 2 : 0)) else { return nil }
        if hasTwelveHours {
            // 13 o'clock in the afternoon does not exist, and neither does 24.
            time.hour = (1...12).contains(time.hour) ? time.hour % 12 + (isAfternoon ? 12 : 0) : 24
        }

        var result = ListingLine(name: words[3])
        if words[2].elementsEqual("<DIR>".utf8) {
            result.kind = .directory
            result.name = words[3].drop(while: isBlank)
        } else {
            // One blank ends the size, and any other belongs to the name. Some servers write `9,730`.
            guard words[2].allSatisfy({ isDigit($0) || $0 == UInt8(ascii: ",") }) else { return nil }
            result.kind = .file
            result.size = decimal(ArraySlice(words[2].filter(isDigit)))
        }
        if fields[0].count == 4 {
            result.modified = clock.timestamp(year: numbers[0], month: numbers[1], day: numbers[2], time: time)
        } else {
            let year = numbers[2] + (fields[2].count > 2 ? 0 : numbers[2] < 70 ? 2000 : 1900)
            result.modified = clock.timestamp(year: year, month: numbers[0], day: numbers[1], time: time)
        }
        return result
    }

    /// `9:05` or `10:15`. The numbers can be too high.
    private static func time(_ word: ArraySlice<UInt8>) -> (hour: Int, minute: Int)? {
        guard (4...5).contains(word.count) else { return nil }
        let fields = word.split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
        guard fields.count == 2, fields[1].count == 2, let hour = short(fields[0]), let minute = number(fields[1])
        else { return nil }
        return (hour, minute)
    }

    private static let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// Only known names, because an owner, a numeric group and a size look like a date too: `root 99 4096`.
    private static func monthNumber(_ word: ArraySlice<UInt8>) -> Int? {
        guard word.count == 3 else { return nil }
        return months.firstIndex(of: String(decoding: word, as: UTF8.self).lowercased()).map { $0 + 1 }
    }

    private static func short(_ digits: ArraySlice<UInt8>) -> Int? { digits.count <= 2 ? number(digits) : nil }

    private static func without(_ suffix: Data, _ word: ArraySlice<UInt8>) -> ArraySlice<UInt8>? {
        word.suffix(suffix.count).elementsEqual(suffix) ? word.dropLast(suffix.count) : nil
    }
}

private func isBlank(_ byte: UInt8) -> Bool { byte == UInt8(ascii: " ") || byte == UInt8(ascii: "\t") }

/// nil for anything but digits, and for a number that is too large.
private func decimal(_ digits: ArraySlice<UInt8>) -> UInt64? {
    digits.allSatisfy(isDigit) ? UInt64(String(decoding: digits, as: UTF8.self)) : nil
}
