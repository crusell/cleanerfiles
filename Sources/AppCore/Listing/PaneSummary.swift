import VFS

/// What the status bar and the state view of a pane show.
public struct PaneSummary: Equatable, Sendable {
    public var state: PaneState
    public var itemCount: Int  // rows shown, after hidden files and filter
    public var selectedCount: Int
    public var selectedSize: UInt64?  // sum of the known sizes; nil when no selected item has one
    public var freeSpace: UInt64?  // nil while unknown
    public var note: PaneNote?
    public var isSearch: Bool  // the rows are what a search has found

    public init(
        state: PaneState = .loading, itemCount: Int = 0, selectedCount: Int = 0, selectedSize: UInt64? = nil,
        freeSpace: UInt64? = nil, note: PaneNote? = nil, isSearch: Bool = false
    ) {
        self.state = state
        self.itemCount = itemCount
        self.selectedCount = selectedCount
        self.selectedSize = selectedSize
        self.freeSpace = freeSpace
        self.note = note
        self.isSearch = isSearch
    }
}

/// Why the pane has left a folder on its own. The text belongs to whoever shows it.
public enum PaneNote: Equatable, Sendable {
    case folderGone(name: String)  // now in the nearest parent that exists
    case volumeGone(name: String)  // now in the home folder
    case notInShare(folder: String)  // the initial folder of an SMB connection; now at the top of the share
}

extension ListingRows {
    /// The selected items that are shown, and the sum of their known sizes. Takes long for a large listing, so call it
    /// off the main actor.
    package func measure(_ names: Set<FileName>) -> (count: Int, size: UInt64?) {
        var count = 0
        var size: UInt64?
        // Numbers, because hashing the name of every row takes many times longer.
        let selected = Set(names.compactMap { indexByName[$0] })
        guard !selected.isEmpty else { return (0, nil) }
        for index in order where selected.contains(index) {
            count += 1
            if let bytes = entries[Int(index)].size {
                let (sum, overflow) = (size ?? 0).addingReportingOverflow(bytes)
                size = overflow ? .max : sum
            }
        }
        return (count, size)
    }
}
