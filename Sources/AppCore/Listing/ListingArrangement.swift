/// How a listing is sorted and filtered for display.
public struct ListingArrangement: Equatable, Sendable {
    public var sort: SortDescriptor
    public var foldersFirst: Bool
    public var showsHiddenFiles: Bool
    public var filter: String?

    public init(
        sort: SortDescriptor = SortDescriptor(), foldersFirst: Bool = true, showsHiddenFiles: Bool = false,
        filter: String? = nil
    ) {
        self.sort = sort
        self.foldersFirst = foldersFirst
        self.showsHiddenFiles = showsHiddenFiles
        self.filter = filter
    }
}
