import Foundation
import Observation
import VFS

/// Where a tab was and what it showed there, to take it back without a trace (`TabModel.goBack(to:)`).
package struct TabPlace {
    /// What shows, also of results.
    fileprivate let shown: HistoryEntry
    fileprivate let history: NavigationHistory
    fileprivate let search: TabSearch?
    fileprivate let filter: String?
}

/// One tab of a pane: where it is, how it shows it and what is selected (ui.md section 1.4).
///
/// A change of location leaves `listing` idle and without rows. Whoever shows the tab then calls
/// `listing.list(location.path, on:)`, because the tab does not know the file system behind its location.
@MainActor @Observable
public final class TabModel {
    public private(set) var location: Location
    public private(set) var history = NavigationHistory()
    /// Raised by every navigation, also one to the same location, before anything else changes.
    package private(set) var visit = 0 {
        didSet { leaveParentRow() }
    }
    /// Where the history has the folder that the tab showed before this one. nil also after `cancelLoading`, so that a
    /// second one does not go back to the folder that the first one left.
    @ObservationIgnored private var cameFrom: HistoryDirection?
    private enum HistoryDirection { case back, forward }
    /// In column view another one after a navigation: that of the column.
    public private(set) var listing: ListingModel
    public var viewMode = ViewMode.list {
        didSet { updateFolderColumns() }
    }
    /// How many items the icon view shows in a line. Set by that view.
    @ObservationIgnored package var iconsInLine = 1
    /// The items from one line of the file view to the next, by which ↑ and ↓ move.
    var lineLength: Int { shownViewMode == .icons ? iconsInLine : 1 }
    /// Whether the first item is to be selected when the folder has been read. Any other selection ends it.
    @ObservationIgnored private var selectsFirst = false
    /// The columns of the column view: the folders from the root to `location`, and the selected folder. Empty in the
    /// other view modes, and while results show.
    package private(set) var folderColumns: [FolderColumn] = []
    /// Of all folders that the tab shows.
    var listings: [ListingModel] { folderColumns.isEmpty ? [listing] : folderColumns.map(\.listing) }
    public var sort = SortDescriptor() {
        didSet {
            for listing in listings { listing.arrangement.sort = sort }
        }
    }
    public var foldersFirst = true {
        didSet {
            for listing in listings { listing.arrangement.foldersFirst = foldersFirst }
        }
    }
    /// The text of Filter in Pane.
    public var filter: String? {
        didSet { listing.arrangement.filter = filter }
    }
    /// nil without a search. `TabModel+Search.swift` changes it.
    public internal(set) var search: TabSearch?
    public var columns = ColumnSpec.defaults
    public var selection = Selection() {
        didSet {
            selectsFirst = false
            // Not compared with the old value, which would copy the names of a large selection.
            if !selection.names.isEmpty || selection.focusRow != nil { leaveParentRow() }
            updateFolderColumns()
        }
    }
    /// Counts the calls of `listingChanged`, for whoever waits for a row.
    private(set) var rowChanges = 0
    /// Whether the keyboard is at the parent row. Never stored, and no part of `selection`, which holds names.
    package private(set) var isAtParentRow = false
    /// The name of the top visible row.
    public var scrollAnchor: FileName?
    /// What the file system allows in this folder. nil until whoever lists the folder has set it.
    public var capabilities: Capabilities?

    /// Of the folder at `location`, to find it again after it has been moved. nil until the folder has been listed.
    package var bookmark: Data?
    /// Whether the tab comes from an earlier run of the app and has not shown since, so that nobody knows whether its
    /// folder is still there.
    @ObservationIgnored var isUnchecked = false
    /// The last visit to a server that a pane has shown, or that began with a connect. Only the first show of a visit
    /// connects.
    @ObservationIgnored var shownVisit: Int?
    /// The SMB connection whose share macOS mounts for the tab, by name, and the mount, which Esc cancels. The tab
    /// shows Connecting at its folder meanwhile (ui.md section 2.2).
    var shareMount: (name: String, task: Task<VFSPath, any Error>)?

    public init(location: Location, listing: ListingModel = ListingModel()) {
        self.location = location
        self.listing = listing
    }

    convenience init(_ snapshot: WindowSnapshot.Tab) {
        self.init(location: snapshot.current.location)
        history = NavigationHistory(back: snapshot.back, forward: snapshot.forward)
        selection = snapshot.current.selection
        scrollAnchor = snapshot.current.scrollAnchor
        bookmark = snapshot.bookmark
        viewMode = snapshot.viewMode
        sort = snapshot.sort
        foldersFirst = snapshot.foldersFirst
        columns = snapshot.columns
        isUnchecked = true
    }

    /// The folder has another path now. Not a navigation: the history, the selection and the scroll position stay.
    func folderMoved(to path: VFSPath) {
        show(
            HistoryEntry(
                location: Location(fileSystem: location.fileSystem, path: path), scrollAnchor: current.scrollAnchor,
                selection: current.selection))
    }

    /// Always adds a history entry, also when `location` is the current one.
    public func navigate(to location: Location) {
        navigate(to: HistoryEntry(location: location))
    }

    public func goBack() {
        // Also a call that changes nothing would tell the observers of `history`.
        if !history.back.isEmpty, let entry = history.goBack(from: current) {
            cameFrom = .forward
            show(entry)
        }
    }

    public func goForward() {
        if !history.forward.isEmpty, let entry = history.goForward(from: current) {
            cameFrom = .back
            show(entry)
        }
    }

    package var place: TabPlace {
        TabPlace(
            shown: HistoryEntry(location: location, scrollAnchor: scrollAnchor, selection: selection),
            history: history, search: search, filter: filter)
    }

    /// Unlike Back, this leaves no trace of the navigations since then in the history. The folder is listed again, and
    /// a search runs again.
    package func goBack(to place: TabPlace) {
        history = place.history
        cameFrom = nil
        show(place.shown, search: place.search, keepsScrollPosition: true)
        filter = place.filter
    }

    /// Whether the folder is still being read, or waits to be, and there is one before it.
    var canCancelLoading: Bool {
        switch listing.state {
        case .idle, .loading, .partial: cameFrom != nil
        case .loaded, .error, .disconnected: false
        }
    }

    /// Returns from a folder that is still being read to the one before it.
    func cancelLoading() {
        switch cameFrom {
        case .back: goBack()
        case .forward: goForward()
        case nil: return
        }
        cameFrom = nil
    }

    /// Selects the folder just left. Does nothing at the root of a file system.
    public func goToEnclosingFolder() {
        guard let parent = location.path.parent, let left = location.path.components.last else { return }
        navigate(
            to: HistoryEntry(
                location: Location(fileSystem: location.fileSystem, path: parent),
                selection: Selection(names: [left], anchor: left)))
    }

    /// Where a drop on the tab goes. nil for results, which come from many folders.
    package var dropFolder: Location? { showsResults ? nil : location }

    /// Whether Move to Trash puts items into the Trash and does not delete them. Also while that is not known, and for
    /// results, which can be on other volumes than the folder: the engine then says what it could not trash.
    public var movesToTrash: Bool { showsResults || capabilities?.trash != false }

    /// The only selected item, if it is shown.
    var selectedEntry: Entry? {
        let rows = listing.rows
        guard selection.names.count == 1, let name = selection.names.first, let index = rows.indexByName[name],
            rows.order.contains(index)
        else { return nil }
        return rows.entries[Int(index)]
    }

    /// The folder that Open enters: the only selected item, if it is shown and is a folder.
    var selectedFolder: Location? {
        guard let entry = selectedEntry, entry.isFolder, let path = path(of: entry) else {
            return nil
        }
        return Location(fileSystem: location.fileSystem, path: path)
    }

    /// What the preview column shows: the only selected item, if it is shown and is no folder.
    package var selectedFile: Entry? {
        selectedEntry.flatMap { $0.isFolder ? nil : $0 }
    }

    /// The selected items that are shown, in the order of the list.
    var selectedEntries: [Entry] {
        let rows = listing.rows
        let selected = Set(selection.names.compactMap { rows.indexByName[$0] })
        return rows.order.filter(selected.contains).map { rows.entries[Int($0)] }
    }

    /// What a command acts on.
    var selectedLocations: [Location] {
        selectedEntries.compactMap(path(of:)).map { Location(fileSystem: location.fileSystem, path: $0) }
    }

    // MARK: - Parent row

    /// Empties the selection and moves the keyboard to the parent row.
    package func goToParentRow() {
        selection = Selection()
        isAtParentRow = true
    }

    package func leaveParentRow() {
        if isAtParentRow { isAtParentRow = false }
    }

    // MARK: - Columns

    /// To be called when the rows of `listing` have changed, which is not observable.
    func listingChanged() {
        rowChanges += 1
        selectFirst()
        updateFolderColumns()
    }

    /// Does what `enterNextColumn` asked for, once the folder has been read: before that the first item may still come.
    /// What appears in an empty folder later is not selected.
    private func selectFirst() {
        guard selectsFirst, listing.state == .loaded else { return }
        selectsFirst = false
        if let first = listing.rows.orderedNames.first { selection.select(first) }
    }

    /// Brings the columns in line with the location and the selection. Whether the selected item is a folder is known
    /// only when it has been read.
    private func updateFolderColumns() {
        var folders: [Location] = []
        if shownViewMode == .columns {
            folders = sequence(first: location.path, next: \.parent).reversed().map {
                Location(fileSystem: location.fileSystem, path: $0)
            }
            if let selectedFolder { folders.append(selectedFolder) }
        }
        guard folders != folderColumns.map(\.location) else { return }
        let old = folderColumns
        folderColumns = folders.map { folder in
            if let column = old.first(where: { $0.location == folder }) { return column }
            let isActive = folder == location
            return FolderColumn(
                folder, listing: isActive ? listing : newListing(), scrollAnchor: isActive ? scrollAnchor : nil,
                of: self)
        }
        for column in old where !column.isShown && column.listing !== listing { column.listing.stop() }
    }

    /// For another folder, which shows its rows as this one does.
    private func newListing() -> ListingModel {
        let new = ListingModel()
        new.arrangement = listing.arrangement
        new.arrangement.filter = nil
        return new
    }

    /// Makes the folder of `column` that of the tab, and keeps what is selected in the column.
    package func enter(_ column: FolderColumn) {
        guard !column.isActive else { return }
        navigate(to: HistoryEntry(location: column.location, selection: column.selection))
    }

    /// Enters the column of the selected folder and selects its first item, or does that when the folder has been read. Returns false when no folder is selected.
    package func enterNextColumn() -> Bool {
        guard let column = folderColumns.last, !column.isActive else { return false }
        enter(column)
        selectsFirst = true
        selectFirst()
        return true
    }

    // MARK: - Navigation

    private func navigate(to entry: HistoryEntry) {
        history.push(current)
        cameFrom = .back
        show(entry)
    }

    /// The folder as the history and a stored window keep it, also while results show in its place.
    var current: HistoryEntry {
        search?.folder ?? HistoryEntry(location: location, scrollAnchor: scrollAnchor, selection: selection)
    }

    /// The rows are about to come from elsewhere in the same place: results instead of the folder, or the folder again.
    /// Not a navigation: the history, the capabilities and the bookmark stay.
    func beginVisit() {
        visit += 1
        listing.stop()
        cameFrom = nil  // so that Esc after a search does not go back a folder
    }

    /// A column that shows the folder already keeps its rows and its scroll position. With `keepsScrollPosition` one
    /// that is scrolled elsewhere gives way to a new one, because its view would not follow.
    private func show(_ entry: HistoryEntry, search newSearch: TabSearch? = nil, keepsScrollPosition: Bool = false) {
        visit += 1
        filter = nil
        var column = folderColumns.first { $0.location == entry.location }
        if let old = column, keepsScrollPosition, old.scrollAnchor != entry.scrollAnchor {
            folderColumns.removeAll { $0 === old }
            old.listing.stop()
            column = nil
        }
        // Results have no columns, and must not come into the listing of one.
        if newSearch?.showsResults == true { column = nil }
        // Observers are called at each change, so the old folder's rows have to be gone before the location changes.
        if folderColumns.isEmpty { listing.stop() } else { listing = column?.listing ?? newListing() }
        search = newSearch
        search?.note = nil  // of the run before
        capabilities = nil
        bookmark = nil
        isUnchecked = false
        location = entry.location
        scrollAnchor = if let column { column.scrollAnchor } else { entry.scrollAnchor }
        selection = entry.selection
    }
}
