import Foundation
import Observation
import VFS

/// The sheet of Select by Pattern… while it is open: what is typed, and which names of the folder fit.
@MainActor @Observable
public final class PatternSelection: Identifiable {
    /// "*" stands for any text and "?" for one character. Case does not count.
    public var pattern = "" {
        didSet { if pattern != oldValue { find() } }
    }
    /// In the order of the folder.
    private(set) var matches: [FileName] = []
    public var count: Int { matches.count }

    /// The names that show when the sheet opens, in lower case.
    @ObservationIgnored private let names: [(name: FileName, text: [Character])]
    @ObservationIgnored private let onSelect: ([FileName]) -> Void
    @ObservationIgnored private let onClose: () -> Void

    init(
        names: some Sequence<FileName>, onSelect: @escaping ([FileName]) -> Void, onClose: @escaping () -> Void
    ) {
        self.names = names.map { ($0, Array($0.display.lowercased())) }
        self.onSelect = onSelect
        self.onClose = onClose
    }

    /// Replaces the selection. Does nothing while no name fits.
    public func select() {
        guard !matches.isEmpty else { return }
        onSelect(matches)
        onClose()
    }

    public func cancel() { onClose() }

    private func find() {
        let pattern = Array(pattern.lowercased())
        matches = names.filter { Self.matches($0.text[...], pattern) }.map(\.name)
    }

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
