import AppCore
import Foundation
import VFS

/// What a table view would show: the entries in display order, changed only by the published index sets. It never copies
/// the new rows as a whole, except in `reload`.
struct ListingMirror {
    private(set) var entries: [Entry] = []

    /// The baseline, and what a reset does.
    init(_ rows: ListingRows) {
        reload(rows)
    }

    mutating func reload(_ rows: ListingRows) {
        entries = rows.order.map { rows.entries[Int($0)] }
    }

    /// Inserts at each ascending index the entry that the new rows show there.
    mutating func insert(_ inserted: IndexSet, from rows: ListingRows) {
        for index in inserted {
            entries.insert(rows.entries[Int(rows.order[index])], at: index)
        }
    }

    /// `removed` are old indexes; `inserted` and `updated` are new ones. False when an updated row holds another name, or
    /// does not differ at all.
    @discardableResult
    mutating func refresh(removed: IndexSet, inserted: IndexSet, updated: IndexSet, from rows: ListingRows) -> Bool {
        for index in removed.reversed() {
            entries.remove(at: index)
        }
        insert(inserted, from: rows)
        var isExact = true
        for index in updated {
            let new = rows.entries[Int(rows.order[index])]
            isExact = isExact && entries[index].name == new.name && entries[index] != new
            entries[index] = new
        }
        return isExact
    }

    /// Compares entries, not names, so that a missing `updated` index shows.
    func matches(_ rows: ListingRows) -> Bool {
        entries == rows.order.map { rows.entries[Int($0)] }
    }
}
