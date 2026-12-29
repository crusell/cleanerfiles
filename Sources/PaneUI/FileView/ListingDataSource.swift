import AppCore
import Foundation
import VFS

/// The rows a file view shows. Follows one ListingModel; shared by all view modes later.
///
/// A row is a place in the view. With the parent row that is one more than the place in `rows.order`, and only this class
/// knows of the difference.
@MainActor
package final class ListingDataSource {
    /// Always those of the baseline or the last applied update, never the live model's.
    package private(set) var rows: ListingRows
    /// Whether row 0 leads to the enclosing folder. It is no entry of the listing.
    private(set) var hasParentRow = false
    static let parentRow = 0

    package init(listing: ListingModel) {
        rows = listing.rows
    }

    /// The table has to be told in the same step.
    func show(_ rows: ListingRows) {
        self.rows = rows
    }

    /// The view has to reload in the same step.
    func showParentRow(_ isShown: Bool) {
        hasParentRow = isShown
    }

    /// Whether these are the rows shown. Fast, because the arrays are then the same ones.
    func shows(_ rows: ListingRows) -> Bool {
        self.rows.order == rows.order && self.rows.entries == rows.entries
    }

    /// In display order.
    package var names: some RandomAccessCollection<FileName> {
        rows.orderedNames
    }

    /// The row of the first entry.
    private var firstEntry: Int { hasParentRow ? 1 : 0 }

    /// What the view shows.
    package var rowCount: Int { rows.order.count + firstEntry }

    var allRows: Range<Int> { 0..<rowCount }

    /// The rows that are entries.
    var entryRows: Range<Int> { firstEntry..<rowCount }

    func isParentRow(_ row: Int) -> Bool { hasParentRow && row == Self.parentRow }

    /// The rows of these places in `rows.order`.
    func viewRows(_ places: IndexSet) -> IndexSet {
        guard hasParentRow else { return places }
        var rows = places
        rows.shift(startingAt: 0, by: firstEntry)
        return rows
    }

    /// Not for the parent row.
    package func entry(at row: Int) -> Entry {
        rows.entries[Int(rows.order[row - firstEntry])]
    }

    /// nil for the parent row.
    func listedEntry(at row: Int) -> Entry? { isParentRow(row) ? nil : entry(at: row) }

    /// Not for the parent row. Reads `rows` once, which matters for 100,000 of them.
    func names(ofRows viewRows: IndexSet) -> Set<FileName> {
        Set(viewRows.lazy.map { [rows, firstEntry] in rows.entries[Int(rows.order[$0 - firstEntry])].name })
    }

    /// `nil` also for an entry that is hidden or filtered out.
    package func row(of name: FileName) -> Int? {
        rows.indexByName[name].flatMap { rows.order.firstIndex(of: $0) }.map { $0 + firstEntry }
    }

    package func rows(of names: Set<FileName>) -> IndexSet {
        var found = IndexSet()
        let indexes = names.compactMap { rows.indexByName[$0] }
        guard !indexes.isEmpty else { return found }
        var isWanted = [Bool](repeating: false, count: rows.entries.count)
        for index in indexes {
            isWanted[Int(index)] = true
        }
        for (row, index) in zip(entryRows, rows.order) where isWanted[Int(index)] {
            found.insert(row)
        }
        return found
    }
}
