import Foundation

/// How well a title fits what was typed, best first. Case and diacritics do not count.
enum PaletteMatch: Int, Comparable {
    case same, wordStart, inside, scattered

    static func < (first: Self, second: Self) -> Bool { first.rawValue < second.rawValue }

    /// Every word of `query` has to be there, in any order, and the worst one counts. nil when one is not.
    init?(_ query: String, in title: String) {
        let (query, title) = (Self.folded(query), Self.folded(title))
        if query == title {
            self = .same
            return
        }
        let titleWords = title.split { !$0.isLetter && !$0.isNumber }
        var worst = Self.wordStart
        for word in query.split(separator: " ") {
            if titleWords.contains(where: { $0.hasPrefix(word) }) { continue }
            if title.contains(word) {
                worst = max(worst, .inside)
            } else if Self.isScattered(word, in: title) {
                worst = .scattered
            } else {
                return nil
            }
        }
        self = worst
    }

    /// The letters in their order, with others between them.
    private static func isScattered(_ word: Substring, in title: String) -> Bool {
        var rest = word[...]
        for character in title where character == rest.first { rest = rest.dropFirst() }
        return rest.isEmpty
    }

    private static func folded(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespaces)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}
