import VFS

/// One complete, immutable state of a listing's rows.
public struct ListingRows: Sendable {
    public let entries: [Entry]  // storage, arrival order, hidden entries included
    public let order: [Int32]  // display order: indexes into entries
    public let indexByName: [FileName: Int32]  // name to storage index
}
