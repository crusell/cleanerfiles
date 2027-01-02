import Foundation
import Observation
import VFS

/// The sheet of Select by Pattern… while it is open: what is typed, and which names of the folder fit.
@MainActor @Observable
public final class PatternSelection: Identifiable {
    /// "*" stands for any text and "?" for one character. Case does not count.
    public var pattern = ""

    @ObservationIgnored private let tab: TabModel
    /// The folder can have been moved or ejected meanwhile. Then nothing fits.
    @ObservationIgnored private let visit: Int
    @ObservationIgnored private let onClose: () -> Void
    /// The names of the rows in lower case, and what fitted last.
    @ObservationIgnored private var names: (change: Int, texts: [(name: FileName, text: [Character])])?
    @ObservationIgnored private var found: (change: Int, pattern: String, matches: [FileName])?

    init(tab: TabModel, onClose: @escaping () -> Void) {
        self.tab = tab
        visit = tab.visit
        self.onClose = onClose
    }

    /// In the order of the folder, also of items that came after the sheet was opened.
    var matches: [FileName] {
        let (change, typed) = (tab.rowChanges, pattern)
        guard tab.visit == visit else { return [] }
        if let found, found.change == change, found.pattern == typed { return found.matches }
        if names?.change != change {
            names = (change, tab.listing.rows.orderedNames.map { ($0, Array($0.display.lowercased())) })
        }
        let pattern = Array(typed.lowercased())
        let matches = names!.texts.filter { Self.matches($0.text[...], pattern) }.map(\.name)
        found = (change, typed, matches)
        return matches
    }
    public var count: Int { matches.count }

    /// Replaces the selection. Does nothing while no name fits.
    public func select() {
        let matches = matches
        guard !matches.isEmpty else { return }
        tab.selection = Selection(names: Set(matches), anchor: matches.first)
        onClose()
    }

    public func cancel() { onClose() }

    /// The whole text has to fit. Goes back only to the last "*", so that a pattern with many of them stays fast.
    nonisolated static func matches(_ text: ArraySlice<Character>, _ pattern: [Character]) -> Bool {
        var (position, place) = (text.startIndex, 0)
        var lastStar: (place: Int, position: Int)?
        while position < text.endIndex {
            if place < pattern.count, pattern[place] == "*" {
                lastStar = (place, position)
                place += 1
            } else if place < pattern.count, pattern[place] == "?" || pattern[place] == text[position] {
                position += 1
                place += 1
            } else if let star = lastStar {
                lastStar = (star.place, star.position + 1)
                position = star.position + 1
                place = star.place + 1
            } else {
                return false
            }
        }
        return pattern[place...].allSatisfy { $0 == "*" }
    }
}
