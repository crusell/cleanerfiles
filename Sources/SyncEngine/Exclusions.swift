import Foundation
import VFS

/// What a sync leaves alone (transfers.md section 18.4).
package struct Exclusions: Sendable {
    /// What the setup form starts with; the user can change it.
    package static let defaultPatterns = [".DS_Store", ".git", "node_modules", "*.tmp"]
    /// Always added, whatever the user chose.
    static let fixedPatterns = [
        ".*" + FileName.partSuffix, ".*" + FileName.oldSuffix, FileName.hashedPrefix + "*", ".Trashes",
        ".Spotlight-V100", ".fseventsd", ".TemporaryItems",
    ]
    private static let fixedNames = fixedPatterns.map { Glob($0[...]) }

    /// Matched against a name at any depth.
    private let names: [Glob]
    /// Matched against the path below the root, one glob for each name of it.
    private let paths: [[Glob]]
    private let includeHidden: Bool

    /// A pattern with a `/` in it is a path; a leading one only anchors it to the root. A trailing `/` is dropped,
    /// because ignoring `node_modules/` would let Mirror delete what the user meant to keep.
    init(patterns: [String], includeHidden: Bool) {
        var names = Self.fixedNames
        var paths: [[Glob]] = []
        for pattern in patterns {
            var text = Substring(pattern.trimmingCharacters(in: .whitespaces))
            while text.last == "/" { text.removeLast() }
            let parts = text.split(separator: "/")
            // Of only spaces and slashes it is as good as empty.
            if parts.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) { continue }
            if text.contains("/") {
                paths.append(parts.map(Glob.init))
            } else {
                names.append(Glob(parts[0]))
            }
        }
        self.names = names
        self.paths = paths
        self.includeHidden = includeHidden
    }

    /// `directory` holds the names below the root of the side that the entry is on.
    ///
    /// Judges only the entry itself: the walk never descends into an excluded directory, which is what excludes
    /// everything below one.
    func excludes(_ entry: Entry, in directory: [FileName]) -> Bool {
        if !includeHidden && entry.isHidden { return true }
        let name = MatchedName(entry.name)
        if names.contains(where: { $0.matches(name) }) { return true }
        return paths.contains { path in
            path.count == directory.count + 1 && path[directory.count].matches(name)
                && zip(path, directory).allSatisfy { $0.matches(MatchedName($1)) }
        }
    }
}

/// The text of a name, prepared once for all patterns. Most names are ASCII and need no folding.
private enum MatchedName {
    case ascii([UInt8])
    case folded([Character])

    init(_ name: FileName) {
        // CR LF is one `Character` of two bytes, so a name with a CR takes the long way.
        if name.display.utf8.allSatisfy({ $0 < 0x80 && $0 != 0x0D }) {
            self = .ascii(Array(name.display.utf8))
        } else {
            self = .folded(name.display.map(fold))
        }
    }
}

/// Without case. The Unicode form needs nothing: `Character` compares by canonical equivalence.
private func fold(_ character: Character) -> Character {
    let folded = String(character).folding(options: .caseInsensitive, locale: nil)
    if folded.count == 1, let only = folded.first { return only }
    // `ß` folds to two characters, and `?` has to stay one.
    let lower = String(character).lowercased()
    return lower.count == 1 ? lower.first ?? character : character
}

/// One name of a pattern: `*`, `?`, `[…]` and characters.
private struct Glob: Sendable {
    private struct Token: Sendable {
        var isStar = false
        private var negated = false
        private var ranges: [ClosedRange<Character>] = []
        /// Which ASCII characters it accepts, by their value.
        private var ascii: UInt128 = 0

        private static let foldedASCII = (0..<128 as Range<UInt8>).map { fold(Character(UnicodeScalar($0))) }

        static let star = Token(isStar: true)

        init(isStar: Bool) {
            self.isStar = isStar
        }

        /// `?` is a negated set of nothing.
        init(ranges: [ClosedRange<Character>], negated: Bool = false) {
            self.ranges = ranges
            self.negated = negated
            for (value, character) in Self.foldedASCII.enumerated() where accepts(character) {
                ascii |= 1 << value
            }
        }

        func accepts(_ character: Character) -> Bool {
            ranges.contains { $0.contains(character) } != negated
        }

        func accepts(ascii value: UInt8) -> Bool {
            ascii & (1 << value) != 0
        }
    }

    private let tokens: [Token]

    init(_ pattern: Substring) {
        let characters = Array(pattern)
        var tokens: [Token] = []
        var index = 0
        while index < characters.count {
            switch characters[index] {
            case "*":
                tokens.append(.star)
            case "?":
                tokens.append(Token(ranges: [], negated: true))
            case "[":
                if let (token, end) = Self.set(characters, from: index + 1) {
                    tokens.append(token)
                    index = end
                } else {
                    tokens.append(Token(ranges: ["["..."["]))
                }
            case let character:
                let folded = fold(character)
                tokens.append(Token(ranges: [folded...folded]))
            }
            index += 1
        }
        self.tokens = tokens
    }

    /// The set that begins behind a `[`, and where its `]` is; nil if it is not closed.
    private static func set(_ characters: [Character], from start: Int) -> (Token, Int)? {
        var index = start
        let negated = index < characters.count && (characters[index] == "!" || characters[index] == "^")
        if negated { index += 1 }
        let first = index
        var ranges: [ClosedRange<Character>] = []
        while index < characters.count {
            // A `]` that comes first is a member.
            if characters[index] == "]", index > first {
                return (Token(ranges: ranges, negated: negated), index)
            }
            let lower = fold(characters[index])
            if index + 2 < characters.count, characters[index + 1] == "-", characters[index + 2] != "]" {
                let upper = fold(characters[index + 2])
                if lower <= upper { ranges.append(lower...upper) }
                index += 3
            } else {
                ranges.append(lower...lower)
                index += 1
            }
        }
        return nil
    }

    func matches(_ name: MatchedName) -> Bool {
        switch name {
        case .ascii(let bytes): matches(count: bytes.count) { $0.accepts(ascii: bytes[$1]) }
        case .folded(let characters): matches(count: characters.count) { $0.accepts(characters[$1]) }
        }
    }

    /// With two positions and a way back to the last `*` only, so the time grows with the product of the lengths at
    /// worst, never exponentially.
    private func matches(count: Int, accepts: (Token, Int) -> Bool) -> Bool {
        var token = 0
        var position = 0
        var star: Int?
        var resume = 0
        while position < count {
            if token < tokens.count, tokens[token].isStar {
                star = token
                resume = position
                token += 1
            } else if token < tokens.count, accepts(tokens[token], position) {
                token += 1
                position += 1
            } else if let star {
                token = star + 1
                resume += 1
                position = resume
            } else {
                return false
            }
        }
        return tokens[token...].allSatisfy(\.isStar)
    }
}
