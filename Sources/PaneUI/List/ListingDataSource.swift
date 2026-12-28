import AppCore
import AppKit
import VFS

/// The rows a file view shows. Follows one ListingModel; shared by all view modes later.
@MainActor
package final class ListingDataSource: NSObject, NSTableViewDataSource {
    /// Always those of the baseline or the last applied update, never the live model's.
    package private(set) var rows: ListingRows
    /// Called when the user has clicked a header.
    var sortDescriptorsDidChange: (() -> Void)?

    package init(listing: ListingModel) {
        rows = listing.rows
    }

    /// The table has to be told in the same step.
    func show(_ rows: ListingRows) {
        self.rows = rows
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

    // MARK: - NSTableViewDataSource

    package func numberOfRows(in tableView: NSTableView) -> Int {
        rows.order.count
    }

    package func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        sortDescriptorsDidChange?()
    }
}
