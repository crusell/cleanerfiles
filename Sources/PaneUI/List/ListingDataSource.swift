import AppCore
import Foundation
import VFS

/// The rows a file view shows. Follows one ListingModel; shared by all view modes later.
@MainActor
package final class ListingDataSource {
    /// Always those of the baseline or the last applied update, never the live model's.
    package private(set) var rows: ListingRows

    package init(listing: ListingModel) {
        rows = listing.rows
    }

    /// The table has to be told in the same step.
    func show(_ rows: ListingRows) {
        self.rows = rows
    }

    /// Whether these are the rows shown. Fast, because the arrays are then the same ones.
    func shows(_ rows: ListingRows) -> Bool {
        self.rows.order == rows.order && self.rows.entries == rows.entries
    }

    /// In display order.
    package var names: some RandomAccessCollection<FileName> {
        rows.orderedNames
    }

    package func entry(at row: Int) -> Entry {
        rows.entries[Int(rows.order[row])]
    }

    /// `nil` also for an entry that is hidden or filtered out.
    package func row(of name: FileName) -> Int? {
        rows.indexByName[name].flatMap { rows.order.firstIndex(of: $0) }
    }

    package func rows(of names: Set<FileName>) -> IndexSet {
        var found = IndexSet()
        let indexes = names.compactMap { rows.indexByName[$0] }
        guard !indexes.isEmpty else { return found }
        var isWanted = [Bool](repeating: false, count: rows.entries.count)
        for index in indexes {
            isWanted[Int(index)] = true
        }
        for (row, index) in rows.order.enumerated() where isWanted[Int(index)] {
            found.insert(row)
        }
        return found
    }
}
