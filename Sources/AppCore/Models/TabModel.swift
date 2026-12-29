import Foundation
import Observation
import VFS

/// One tab of a pane: where it is, how it shows it and what is selected (ui.md section 1.4).
///
/// A change of location leaves `listing` idle and without rows. Whoever shows the tab then calls
/// `listing.list(location.path, on:)`, because the tab does not know the file system behind its location.
@MainActor @Observable
public final class TabModel {
    public private(set) var location: Location
    public private(set) var history = NavigationHistory()
    /// Raised by every navigation, also one to the same location, before anything else changes.
    package private(set) var visit = 0
    /// Where the history has the folder that the tab showed before this one. nil also after `cancelLoading`, so that a
    /// second one does not go back to the folder that the first one left.
    @ObservationIgnored private var cameFrom: HistoryDirection?
    private enum HistoryDirection { case back, forward }
    public let listing: ListingModel
    public var viewMode = ViewMode.list
    public var sort = SortDescriptor() {
        didSet { listing.arrangement.sort = sort }
    }
    public var foldersFirst = true {
        didSet { listing.arrangement.foldersFirst = foldersFirst }
    }
    /// The text of Filter in Pane.
    public var filter: String? {
        didSet { listing.arrangement.filter = filter }
    }
    /// nil without a search. `TabModel+Search.swift` changes it.
    public internal(set) var search: TabSearch?
    public var columns = ColumnSpec.defaults
    public var selection = Selection()
    /// The name of the top visible row.
    public var scrollAnchor: FileName?
    /// What the file system allows in this folder. nil until whoever lists the folder has set it.
    public var capabilities: Capabilities?

    /// Of the folder at `location`, to find it again after it has been moved. nil until the folder has been listed.
    package var bookmark: Data?
    /// Whether the tab comes from an earlier run of the app and has not shown since, so that nobody knows whether its
    /// folder is still there.
    @ObservationIgnored var isUnchecked = false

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

    /// The folder that Open enters: the only selected item, if it is shown and is a folder.
    var selectedFolder: Location? {
        let rows = listing.rows
        guard selection.names.count == 1, let name = selection.names.first, let index = rows.indexByName[name],
            rows.order.contains(index), rows.entries[Int(index)].isFolder, let path = path(of: rows.entries[Int(index)])
        else { return nil }
        return Location(fileSystem: location.fileSystem, path: path)
    }

    /// The selected items that are shown, in the order of the list.
    var selectedEntries: [Entry] {
        let rows = listing.rows
        let selected = Set(selection.names.compactMap { rows.indexByName[$0] })
        return rows.order.filter(selected.contains).map { rows.entries[Int($0)] }
    }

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

    private func show(_ entry: HistoryEntry) {
        visit += 1
        // Observers are called at each change, so the old folder's rows have to be gone before the location changes.
        listing.stop()
        search = nil
        filter = nil
        capabilities = nil
        bookmark = nil
        isUnchecked = false
        location = entry.location
        scrollAnchor = entry.scrollAnchor
        selection = entry.selection
    }
}
