import Dispatch
import Foundation
import VFS

/// The rows that a refresh changes. `removed` are display indexes in the old order, `inserted` and `updated` in the new.
package struct RowChanges: Equatable, Sendable {
    package let removed: IndexSet
    package let inserted: IndexSet
    package let updated: IndexSet

    package init(removed: IndexSet, inserted: IndexSet, updated: IndexSet) {
        self.removed = removed
        self.inserted = inserted
        self.updated = updated
    }
}

/// A listing's rows together with how they are arranged. A value: each change makes a new one off the main actor.
package struct ListingContents: Sendable {
    /// Above this many changed rows a refresh reloads the view (ui.md section 2.6).
    private static let changeLimit = 5_000

    package let rows: ListingRows
    package let arrangement: ListingArrangement
    private let keys: [NameKey]  // one per entry, computed when the entry arrives

    package init(arrangement: ListingArrangement = ListingArrangement()) {
        self.init(entries: [], order: [], indexByName: [:], keys: [], arrangement: arrangement)
    }

    private init(
        entries: [Entry], order: [Int32], indexByName: [FileName: Int32], keys: [NameKey],
        arrangement: ListingArrangement
    ) {
        rows = ListingRows(entries: entries, order: order, indexByName: indexByName)
        self.keys = keys
        self.arrangement = arrangement
    }

    /// The same entries, sorted and filtered another way.
    @concurrent package func arranged(by arrangement: ListingArrangement) async -> ListingContents {
        rearrange(by: arrangement)
    }

    /// One more batch. `inserted` holds the new rows' display indexes in the new order.
    @concurrent package func appending(_ batch: [Entry]) async -> (contents: ListingContents, inserted: IndexSet) {
        merge(batch)
    }

    /// A new listing of the same folder. `changes` is nil when too many rows changed to say which.
    @concurrent package func refreshed(with entries: [Entry]) async -> (
        contents: ListingContents, changes: RowChanges?
    ) {
        diff(entries)
    }

    private func rearrange(by arrangement: ListingArrangement) -> ListingContents {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let order = Sorter(rows.entries, keys, arrangement).order(of: rows.entries.indices)
        return ListingContents(
            entries: rows.entries, order: order, indexByName: rows.indexByName, keys: keys, arrangement: arrangement)
    }

    private func merge(_ batch: [Entry]) -> (contents: ListingContents, inserted: IndexSet) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        var entries = rows.entries
        var indexByName = rows.indexByName
        var keys = keys
        Self.add(batch, to: &entries, &indexByName, &keys)

        let sorter = Sorter(entries, keys, arrangement)
        let old = rows.order
        let new = sorter.order(of: rows.entries.count..<entries.count)
        // A linear merge of two sorted runs.
        var order: [Int32] = []
        order.reserveCapacity(old.count + new.count)
        var inserted = IndexSet()
        var oldIndex = 0
        var newIndex = 0
        while newIndex < new.count {
            if oldIndex < old.count, !sorter.precedes(new[newIndex], old[oldIndex]) {
                order.append(old[oldIndex])
                oldIndex += 1
            } else {
                inserted.insert(order.count)
                order.append(new[newIndex])
                newIndex += 1
            }
        }
        order.append(contentsOf: old[oldIndex...])
        let contents = ListingContents(
            entries: entries, order: order, indexByName: indexByName, keys: keys, arrangement: arrangement)
        return (contents, inserted)
    }

    private func diff(_ listing: [Entry]) -> (contents: ListingContents, changes: RowChanges?) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        var entries: [Entry] = []
        var indexByName: [FileName: Int32] = [:]
        var keys: [NameKey] = []
        Self.add(listing, to: &entries, &indexByName, &keys)
        let order = Sorter(entries, keys, arrangement).order(of: entries.indices)
        let contents = ListingContents(
            entries: entries, order: order, indexByName: indexByName, keys: keys, arrangement: arrangement)

        var oldRow = [Int?](repeating: nil, count: rows.entries.count)  // by storage index
        for (row, index) in rows.order.enumerated() {
            oldRow[Int(index)] = row
        }
        var removed = IndexSet(integersIn: 0..<rows.order.count)
        var inserted = IndexSet()
        var updated = IndexSet()
        var kinds = KindText()
        for (row, index) in order.enumerated() {
            let new = entries[Int(index)]
            guard let storage = rows.indexByName[new.name], let previousRow = oldRow[Int(storage)] else {
                inserted.insert(row)
                continue
            }
            // A row stays where it is among the others that stay when nothing that orders it has changed.
            let old = rows.entries[Int(storage)]
            guard old.name.display == new.name.display,
                SortValue(of: old, in: arrangement, &kinds) == SortValue(of: new, in: arrangement, &kinds)
            else {
                inserted.insert(row)
                continue
            }
            removed.remove(previousRow)
            if old != new {
                updated.insert(row)
            }
        }
        guard removed.count + inserted.count + updated.count <= Self.changeLimit else {
            return (contents, nil)
        }
        return (contents, RowChanges(removed: removed, inserted: inserted, updated: updated))
    }

    /// Appends the entries whose name is new. Names come from servers and may repeat: the first one wins.
    private static func add(
        _ batch: [Entry], to entries: inout [Entry], _ indexByName: inout [FileName: Int32], _ keys: inout [NameKey]
    ) {
        for entry in batch where indexByName[entry.name] == nil {
            indexByName[entry.name] = Int32(entries.count)
            entries.append(entry)
            keys.append(NameKey(entry.name.display))
        }
    }
}

/// The folder group of an entry and its value for the sort key: what orders it before its name does.
private struct SortValue: Equatable {
    private(set) var isAfterFolders = false
    private(set) var isMissing = false
    private(set) var number: Int64 = 0
    private(set) var nanoseconds: Int32 = 0
    private(set) var kind: NameKey?

    init(of entry: Entry, in arrangement: ListingArrangement, _ kinds: inout KindText) {
        isAfterFolders = arrangement.foldersFirst && !entry.isFolder
        switch arrangement.sort.key {
        case .name:
            break
        case .size:
            let size = entry.kind == .directory ? nil : entry.size
            isMissing = size == nil
            number = Int64(clamping: size ?? 0)
        case .modified, .created:
            let time = arrangement.sort.key == .modified ? entry.modified : entry.created
            isMissing = time == nil
            number = time?.seconds ?? 0
            nanoseconds = time?.nanoseconds ?? 0
        case .kind:
            kind = kinds.key(for: entry)
        }
    }

    /// The order of two values of one sort key, ascending, folder group aside. A missing value comes last.
    static func compare(_ first: SortValue, _ second: SortValue) -> Int {
        if first.isMissing != second.isMissing {
            return first.isMissing ? 1 : -1
        }
        if first.number != second.number {
            return first.number < second.number ? -1 : 1
        }
        if first.nanoseconds != second.nanoseconds {
            return first.nanoseconds < second.nanoseconds ? -1 : 1
        }
        if let first = first.kind, let second = second.kind {
            return NameKey.compare(first, second)
        }
        return 0
    }
}

/// The total order of one arrangement over one storage.
private struct Sorter {
    private let entries: [Entry]
    private let keys: [NameKey]
    private let values: [SortValue]
    private let arrangement: ListingArrangement

    init(_ entries: [Entry], _ keys: [NameKey], _ arrangement: ListingArrangement) {
        var kinds = KindText()
        values = entries.map { SortValue(of: $0, in: arrangement, &kinds) }
        self.entries = entries
        self.keys = keys
        self.arrangement = arrangement
    }

    /// The shown ones of these storage indexes, in display order.
    func order(of indexes: Range<Int>) -> [Int32] {
        let filter = arrangement.filter ?? ""
        var order: [Int32] = []
        order.reserveCapacity(indexes.count)
        for index in indexes {
            let entry = entries[index]
            if (arrangement.showsHiddenFiles || !entry.isHidden)
                && (filter.isEmpty || entry.name.display.localizedStandardContains(filter))
            {
                order.append(Int32(index))
            }
        }
        order.sort(by: precedes)
        return order
    }

    func precedes(_ first: Int32, _ second: Int32) -> Bool {
        let first = Int(first)
        let second = Int(second)
        if values[first].isAfterFolders != values[second].isAfterFolders {
            return values[second].isAfterFolders  // in both directions
        }
        let ascending = arrangement.sort.ascending
        var order = SortValue.compare(values[first], values[second])
        if order != 0 {
            return ascending ? order < 0 : order > 0
        }
        order = NameKey.compare(keys[first], keys[second])
        if order == 0 {
            order = entries[first].name.display.localizedStandardCompare(entries[second].name.display).rawValue
        }
        if order != 0 {
            // Descending by name reverses the name; under another key the tie-break by name stays ascending.
            return ascending || arrangement.sort.key != .name ? order < 0 : order > 0
        }
        return entries[first].name.raw.lexicographicallyPrecedes(entries[second].name.raw)
    }
}
