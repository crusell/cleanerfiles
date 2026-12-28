import Observation
import VFS

/// One tab of a pane: where it is, how it shows it and what is selected (ui.md section 1.4).
@MainActor @Observable
public final class TabModel {
    public private(set) var location: Location
    public private(set) var history = NavigationHistory()
    public var viewMode = ViewMode.list
    public var sort = SortDescriptor()
    public var columns = ColumnSpec.defaults
    public var selection = Selection()
    /// The name of the top visible row.
    public var scrollAnchor: FileName?

    public init(location: Location) {
        self.location = location
    }

    /// Always adds a history entry, also when `location` is the current one.
    public func navigate(to location: Location) {
        navigate(to: HistoryEntry(location: location))
    }

    public func goBack() {
        if let entry = history.goBack(from: current) {
            show(entry)
        }
    }

    public func goForward() {
        if let entry = history.goForward(from: current) {
            show(entry)
        }
    }

    /// Selects the folder just left. Does nothing at the root of a file system.
    public func goToEnclosingFolder() {
        guard let parent = location.path.parent, let left = location.path.components.last else { return }
        navigate(
            to: HistoryEntry(
                location: Location(fileSystem: location.fileSystem, path: parent),
                selection: Selection(names: [left], anchor: left)))
    }

    private func navigate(to entry: HistoryEntry) {
        history.push(current)
        show(entry)
    }

    private var current: HistoryEntry {
        HistoryEntry(location: location, scrollAnchor: scrollAnchor, selection: selection)
    }

    private func show(_ entry: HistoryEntry) {
        location = entry.location
        scrollAnchor = entry.scrollAnchor
        selection = entry.selection
    }
}
