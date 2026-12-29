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
    public var columns = ColumnSpec.defaults
    public var selection = Selection()
    /// The name of the top visible row.
    public var scrollAnchor: FileName?
    /// What the file system allows in this folder. nil until whoever lists the folder has set it.
    public var capabilities: Capabilities?

    public init(location: Location, listing: ListingModel = ListingModel()) {
        self.location = location
        self.listing = listing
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
            rows.order.contains(index), rows.entries[Int(index)].isFolder, let path = try? location.path.appending(name)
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

    private var current: HistoryEntry {
        HistoryEntry(location: location, scrollAnchor: scrollAnchor, selection: selection)
    }

    private func show(_ entry: HistoryEntry) {
        visit += 1
        // Observers are called at each change, so the old folder's rows have to be gone before the location changes.
        listing.stop()
        filter = nil
        capabilities = nil
        location = entry.location
        scrollAnchor = entry.scrollAnchor
        selection = entry.selection
    }
}
