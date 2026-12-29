import Foundation

/// A name prepared for natural order (local-files.md section 3): case and diacritics folded away and numbers encoded so
/// that bytes compare by value. Names with equal keys still need `localizedStandardCompare`.
///
/// The order is the one of an English system in every language. What is not ASCII after folding, such as another script
/// or a typographic dash, comes after "z" by its UTF-8 bytes.
struct NameKey: Equatable, Sendable {
    /// The first 8 bytes, padded with zeros, for a fast first comparison.
    private let prefix: UInt64
    private let bytes: [UInt8]

    init(_ text: String) {
        var text = text.utf8.allSatisfy { $0 < 0x80 } ? text : Self.folded(text)
        let bytes = text.withUTF8(Self.encode)
        var prefix: UInt64 = 0
        for index in 0..<8 {
            prefix = prefix << 8 | UInt64(index < bytes.count ? bytes[index] : 0)
        }
        self.prefix = prefix
        self.bytes = bytes
    }

    /// Without case and diacritics.
    fileprivate static func folded(_ text: String) -> String {
        let text = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        guard text.unicodeScalars.contains(where: { baseLetters[$0] != nil }) else { return text }
        return text.unicodeScalars.reduce(into: "") { $0 += baseLetters[$1] ?? String($1) }
    }

    /// Negative, zero or positive, as `memcmp`.
    static func compare(_ first: NameKey, _ second: NameKey) -> Int {
        if first.prefix != second.prefix {
            return first.prefix < second.prefix ? -1 : 1
        }
        let common = min(first.bytes.count, second.bytes.count)
        let order = first.bytes.withUnsafeBytes { first in
            second.bytes.withUnsafeBytes { second in
                common == 0 ? 0 : memcmp(first.baseAddress!, second.baseAddress!, common)
            }
        }
        return order != 0 ? Int(order) : first.bytes.count - second.bytes.count
    }

    /// Lower-case letters that folding leaves alone and `localizedStandardCompare` treats as these letters at first.
    private static let baseLetters: [Unicode.Scalar: String] = [
        "æ": "ae", "ð": "d", "ø": "o", "đ": "d", "ħ": "h", "ł": "l", "œ": "oe",
    ]

    /// The order of ASCII characters, measured against `localizedStandardCompare`: control characters, then
    /// punctuation and symbols as listed, then digits, then letters. Upper case has the rank of lower case.
    private static let ranks: [UInt8] = {
        let order =
            Array(0..<32) + [127]
            + Array(" _-,;:!?.'\"()[]{}@*/\\&#%`^+<=>|~$0123456789abcdefghijklmnopqrstuvwxyz".utf8)
        var ranks = [UInt8](repeating: 0, count: 128)
        for (rank, byte) in order.enumerated() {
            ranks[Int(byte)] = UInt8(rank)
        }
        for byte in UInt8(ascii: "A")...UInt8(ascii: "Z") {
            ranks[Int(byte)] = ranks[Int(byte - UInt8(ascii: "A") + UInt8(ascii: "a"))]
        }
        return ranks
    }()

    /// ASCII bytes become their rank and bytes above them stay. A run of digits becomes the rank of "0", the count of
    /// its significant digits (at most 255) and those digits, so that a longer number sorts after a shorter one.
    private static func encode(_ text: UnsafeBufferPointer<UInt8>) -> [UInt8] {
        let ranks = ranks
        var bytes: [UInt8] = []
        bytes.reserveCapacity(text.count + 4)
        var index = text.startIndex
        while index < text.endIndex {
            let byte = text[index]
            guard isDigit(byte) else {
                bytes.append(byte < 0x80 ? ranks[Int(byte)] : byte)
                index += 1
                continue
            }
            while index < text.endIndex, text[index] == UInt8(ascii: "0") {
                index += 1
            }
            var end = index
            while end < text.endIndex, isDigit(text[end]) {
                end += 1
            }
            bytes.append(ranks[Int(UInt8(ascii: "0"))])
            bytes.append(UInt8(min(end - index, 255)))
            bytes.append(contentsOf: text[index..<end])
            index = end
        }
        return bytes
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9")
    }
}

/// The start of a name, folded as in `NameKey`. The keys themselves do not serve: they hold a number by its value, so
/// that the key of "1" does not start the key of "10".
struct NamePrefix {
    private let folded: String

    init(_ text: String) {
        folded = NameKey.folded(text)
    }

    /// Folds only a name that is not ASCII up to where the comparison ends, because folding is slow.
    func matches(_ name: String) -> Bool {
        var rest = name.utf8.makeIterator()
        for wanted in folded.utf8 {
            guard let byte = rest.next() else { return false }
            guard byte < 0x80 else {
                // No character folds to nothing, so more of them are not needed.
                return Self.decomposed(NameKey.folded(String(name.prefix(folded.count))))
                    .starts(with: Self.decomposed(folded))
            }
            let isUpperCase = byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")
            if (isUpperCase ? byte | 0x20 : byte) != wanted { return false }
        }
        return true
    }

    /// Not compared by characters: in some scripts a letter and the vowel sign after it are one. Decomposed, because the
    /// two sides can be in different Unicode forms.
    private static func decomposed(_ text: String) -> String.UTF8View {
        text.decomposedStringWithCanonicalMapping.utf8
    }
}
