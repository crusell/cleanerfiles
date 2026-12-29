import VFS

/// One complete, immutable state of a listing's rows.
public struct ListingRows: Sendable {
    public let entries: [Entry]  // storage, arrival order, hidden entries included
    public let order: [Int32]  // display order: indexes into entries
    public let indexByName: [FileName: Int32]  // name to storage index

    /// In display order.
    package var orderedNames: some RandomAccessCollection<FileName> {
        order.lazy.map { [entries] in entries[Int($0)].name }
    }

    /// The first name in display order that starts with `prefix`, case and diacritics aside.
    package func firstName(startingWith prefix: String) -> FileName? {
        let prefix = NamePrefix(prefix)
        return orderedNames.first { prefix.matches($0.display) }
    }
}
