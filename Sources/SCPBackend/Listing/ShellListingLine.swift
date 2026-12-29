import Foundation
import VFS

/// What one line of `ls` says (protocols.md section 5.5). The name is not checked, because `stat` reads a line whose
/// name is a whole path.
struct ShellListingLine: Sendable {
    /// How the lines of one listing are read.
    struct Format: Sendable {
        let variant: ListingVariant
        /// The latest time that a date without a year can mean, one day from now, and the year that it is in.
        fileprivate let latest: Int64
        fileprivate let latestYear: Int

        init(_ variant: ListingVariant, now: Date) {
            self.variant = variant
            let latest = now + 86_400
            self.latest = Int64(latest.timeIntervalSince1970.rounded(.down))
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = .gmt
            latestYear = calendar.component(.year, from: latest)
        }
    }

    let kind: Entry.Kind
    /// nil for folders and devices.
    let size: UInt64?
    /// nil for a date that does not exist or lies outside the years 1 to 9999.
    let modified: Timestamp?
    let permissions: POSIXPermissions
    var name: [UInt8]
    /// Of a link. Empty if it is not known.
    var target: [UInt8] = []

    /// nil for a line that does not parse. `text` is the line without its newline.
    init?(_ text: ArraySlice<UInt8>, _ format: Format) {
        guard let type = text.first, type == UInt8(ascii: "-") || isLetter(type),
            let mode = Self.mode(text.dropFirst().prefix(9))
        else { return nil }
        kind =
            switch type {
            case UInt8(ascii: "-"): .file
            case UInt8(ascii: "d"): .directory
            case UInt8(ascii: "l"): .symlink
            default: .other
            }
        var fields = Fields(rest: text.dropFirst(10))
        // A mark for an access control list or another attribute.
        if let mark = fields.rest.first, "+.@".utf8.contains(mark) { fields.rest.removeFirst() }

        guard let links = fields.next(), decimal(links) != nil, let owner = fields.next(), isID(owner),
            let group = fields.next(), isID(group), let first = fields.next()
        else { return nil }
        permissions = POSIXPermissions(
            mode: mode, owner: String(decoding: owner, as: UTF8.self), group: String(decoding: group, as: UTF8.self))
        if type == UInt8(ascii: "b") || type == UInt8(ascii: "c") {
            guard Self.isDeviceNumber(first, &fields) else { return nil }
            size = nil
        } else {
            guard let number = decimal(first) else { return nil }
            size = kind == .directory ? nil : number
        }
        guard let date = Self.date(&fields, format), fields.rest.first == space else { return nil }
        modified = date.modified

        let rest = fields.rest.dropFirst()
        switch format.variant {
        case .gnu:
            guard let quoted = Self.quoted(rest) else { return nil }
            name = quoted.text
            if kind == .symlink {
                guard quoted.rest.starts(with: arrow), let end = Self.quoted(quoted.rest.dropFirst(arrow.count)),
                    end.rest.isEmpty
                else { return nil }
                target = end.text
            } else {
                guard quoted.rest.isEmpty else { return nil }
            }
        case .bsd, .busybox, .plain:
            guard let text = format.variant == .bsd ? Self.withoutOctalEscapes(rest) : Array(rest) else { return nil }
            name = text
            if kind == .symlink {
                guard let range = Self.arrowRange(in: text, targetSize: size) else { return nil }
                name = Array(text[..<range.lowerBound])
                target = Array(text[range.upperBound...])
            }
        }
    }

    /// Whether the name stays in the folder that is listed.
    var isNameSafe: Bool { (try? VFSPath.root.appending(FileName(raw: Data(name)))) != nil }

    /// For a line whose name is safe.
    func entry(backendSpecific: [String: String] = [:]) -> Entry {
        Entry(
            name: FileName(raw: Data(name)), kind: kind, size: size, modified: modified, permissions: permissions,
            symlinkTarget: target.isEmpty ? nil : String(decoding: target, as: UTF8.self),
            isHidden: name.first == UInt8(ascii: "."), backendSpecific: backendSpecific)
    }
}

// MARK: Fields

/// Takes the fields of a line, each with the spaces before it.
private struct Fields {
    var rest: ArraySlice<UInt8>

    mutating func next() -> ArraySlice<UInt8>? {
        guard rest.first == space else { return nil }
        let field = rest.drop { $0 == space }.prefix { $0 != space }
        rest = rest[field.endIndex...]
        return field.isEmpty ? nil : field
    }
}

extension ShellListingLine {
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
            case ("s", 2) where index < 8, ("t", 2) where index == 8: mode |= bit | special
            case ("S", 2) where index < 8, ("T", 2) where index == 8: mode |= special
            default: return nil
            }
        }
        return mode
    }

    /// `major, minor` with or without spaces between them, or one hexadecimal number. A BSD `ls` prints the number 0
    /// without its `0x`, as for `/dev/console` on macOS.
    private static func isDeviceNumber(_ first: ArraySlice<UInt8>, _ fields: inout Fields) -> Bool {
        if first.elementsEqual("0".utf8) { return true }
        if first.starts(with: "0x".utf8) {
            let digits = first.dropFirst(2)
            return digits.first != UInt8(ascii: "+") && digits.first != UInt8(ascii: "-")
                && UInt64(String(decoding: digits, as: UTF8.self), radix: 16) != nil
        }
        guard let comma = first.firstIndex(of: UInt8(ascii: ",")), decimal(first[..<comma]) != nil else { return false }
        let minor = first[(comma + 1)...]
        return (minor.isEmpty ? fields.next() : minor).flatMap(decimal) != nil
    }
}

// MARK: Dates

extension ShellListingLine {
    /// A date field that has the right form.
    private struct ListedDate {
        var modified: Timestamp?
    }

    /// nil if the next fields do not have the form of a date in this variant.
    private static func date(_ fields: inout Fields, _ format: Format) -> ListedDate? {
        switch format.variant {
        case .gnu, .bsd: epoch(&fields)
        case .busybox: full(&fields)
        case .plain: short(&fields, format)
        }
    }

    /// Seconds since 1970.
    private static func epoch(_ fields: inout Fields) -> ListedDate? {
        guard let field = fields.next(), isID(field) else { return nil }
        return ListedDate(modified: timestamp(Int64(String(decoding: field, as: UTF8.self)), .second))
    }

    /// `2023-11-14 22:13:20 +0000`.
    private static func full(_ fields: inout Fields) -> ListedDate? {
        guard let date = fields.next(), let time = fields.next(), let zone = fields.next(),
            // A year before the year 0 starts with a minus.
            let yearEnd = date.dropFirst().firstIndex(of: UInt8(ascii: "-")), let year = Year(date[..<yearEnd]),
            let day = numbers(date[(yearEnd + 1)...], 2, UInt8(ascii: "-")),
            let clock = numbers(time, 3, UInt8(ascii: ":")),
            let sign = zone.first, "+-".utf8.contains(sign), zone.count == 5,
            let hours = twoDigits(zone.dropFirst().prefix(2)), let minutes = twoDigits(zone.suffix(2))
        else { return nil }
        guard hours < 24, minutes < 60,
            let local = seconds(year.number, day[0], day[1], clock[0], clock[1], clock[2])
        else { return ListedDate(modified: nil) }
        let offset = Int64(hours * 60 + minutes) * 60
        return ListedDate(modified: timestamp(sign == UInt8(ascii: "+") ? local - offset : local + offset, .second))
    }

    /// `Nov 14 22:13` or `Nov 14  2023`.
    private static func short(_ fields: inout Fields, _ format: Format) -> ListedDate? {
        let names = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let word = fields.next(), word.count == 3,
            let index = names.firstIndex(of: String(decoding: word, as: UTF8.self).lowercased()),
            let dayDigits = fields.next(), dayDigits.count <= 2, let day = decimal(dayDigits).map({ Int($0) }),
            let last = fields.next()
        else { return nil }
        let month = index + 1
        if let year = Year(last) {
            return ListedDate(modified: timestamp(seconds(year.number, month, day, 0, 0, 0), .day))
        }
        guard let clock = numbers(last, 2, UInt8(ascii: ":")) else { return nil }
        // The last such date up to a day from now. 29 February can be eight years back.
        let found = (0...8).lazy.compactMap { seconds(format.latestYear - $0, month, day, clock[0], clock[1], 0) }
            .first { $0 <= format.latest }
        return ListedDate(modified: timestamp(found, .minute))
    }

    /// Four digits or more, and a sign, which some C libraries print outside the years 0 to 9999.
    private struct Year {
        /// nil for one that is far too large.
        let number: Int?

        init?(_ text: ArraySlice<UInt8>) {
            let digits = text.first.map("+-".utf8.contains) == true ? text.dropFirst() : text
            guard digits.count >= 4, digits.allSatisfy(isDigit) else { return nil }
            number = Int(String(decoding: text, as: UTF8.self))
        }
    }

    /// `count` numbers of two digits.
    private static func numbers(_ text: ArraySlice<UInt8>, _ count: Int, _ separator: UInt8) -> [Int]? {
        guard text.count == count * 3 - 1 else { return nil }
        let result = text.split(separator: separator, omittingEmptySubsequences: false).compactMap(twoDigits)
        return result.count == count ? result : nil
    }

    private static func twoDigits(_ text: ArraySlice<UInt8>) -> Int? {
        text.count == 2 ? decimal(text).map { Int($0) } : nil
    }

    /// nil outside the years 1 to 9999.
    private static func timestamp(_ seconds: Int64?, _ precision: Timestamp.Precision) -> Timestamp? {
        guard let seconds, (-62_135_596_800...253_402_300_799).contains(seconds) else { return nil }
        // The script sets the zone to UTC.
        return Timestamp(seconds: seconds, nanoseconds: 0, precision: precision, zoneKnown: true)
    }

    /// Since 1970. nil for a date or time that does not exist in the Gregorian calendar.
    private static func seconds(
        _ year: Int?, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int, _ second: Int
    ) -> Int64? {
        guard let year, (1...9999).contains(year), (1...12).contains(month) else { return nil }
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard (1...lengths[month - 1]).contains(day), hour < 24, minute < 60, second < 60 else { return nil }
        let before = year - 1
        let days =
            before * 365 + before / 4 - before / 100 + before / 400 + lengths[..<(month - 1)].reduce(0, +) + day - 1
            - 719_162  // days from the year 1 to 1970
        return Int64(((days * 24 + hour) * 60 + minute) * 60 + second)
    }
}

// MARK: Names

extension ShellListingLine {
    /// The text in double quotes at the start of `text`, without its C escapes, and what follows it.
    private static func quoted(_ text: ArraySlice<UInt8>) -> (text: [UInt8], rest: ArraySlice<UInt8>)? {
        guard text.first == UInt8(ascii: "\"") else { return nil }
        var rest = text.dropFirst()
        var result: [UInt8] = []
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "\"") { return (result, rest) }
            guard byte == UInt8(ascii: "\\") else {
                result.append(byte)
                continue
            }
            let digits = rest.prefix(3).prefix(while: isOctalDigit)
            if !digits.isEmpty {
                guard let value = octal(digits) else { return nil }
                result.append(value)
                rest = rest.dropFirst(digits.count)
                continue
            }
            guard let escape = rest.popFirst() else { return nil }
            switch escape {
            case UInt8(ascii: "a"): result.append(0x07)
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "v"): result.append(0x0B)
            case UInt8(ascii: "f"): result.append(0x0C)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "\\"), UInt8(ascii: "\""): result.append(escape)
            default: return nil
            }
        }
        return nil
    }

    /// nil if a backslash stands before anything but three octal digits.
    private static func withoutOctalEscapes(_ text: ArraySlice<UInt8>) -> [UInt8]? {
        var rest = text
        var result: [UInt8] = []
        while let byte = rest.popFirst() {
            guard byte == UInt8(ascii: "\\") else {
                result.append(byte)
                continue
            }
            let digits = rest.prefix(3)
            guard digits.count == 3, digits.allSatisfy(isOctalDigit), let value = octal(digits) else { return nil }
            result.append(value)
            rest = rest.dropFirst(3)
        }
        return result
    }

    /// nil for more than 255.
    private static func octal(_ digits: ArraySlice<UInt8>) -> UInt8? {
        UInt8(exactly: digits.reduce(0) { $0 * 8 + Int($1 - UInt8(ascii: "0")) })
    }

    /// The arrow between a name and its target. The size of a link is the length of the target, which finds the right
    /// arrow if the name or the target holds one too. In `/proc` the size is 0, and then it is the first one.
    private static func arrowRange(in text: [UInt8], targetSize: UInt64?) -> Range<Int>? {
        if let size = targetSize.flatMap({ Int(exactly: $0) }), size <= text.count - arrow.count {
            let start = text.count - size - arrow.count
            if text[start...].starts(with: arrow) { return start..<(start + arrow.count) }
        }
        return text.indices.first { text[$0...].starts(with: arrow) }.map { $0..<($0 + arrow.count) }
    }
}

private let space = UInt8(ascii: " ")
private let arrow = Array(" -> ".utf8)

private func isDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) }

private func isOctalDigit(_ byte: UInt8) -> Bool { (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(byte) }

private func isLetter(_ byte: UInt8) -> Bool {
    (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte | 0x20)
}

/// Digits, with or without a minus before them. Some systems print the owner -2.
private func isID(_ text: ArraySlice<UInt8>) -> Bool {
    let digits = text.first == UInt8(ascii: "-") ? text.dropFirst() : text
    return !digits.isEmpty && digits.allSatisfy(isDigit)
}

/// nil for anything but digits, and for a number that is too large.
private func decimal(_ digits: ArraySlice<UInt8>) -> UInt64? {
    digits.allSatisfy(isDigit) ? UInt64(String(decoding: digits, as: UTF8.self)) : nil
}
