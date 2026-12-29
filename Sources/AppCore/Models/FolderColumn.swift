import Observation
import VFS

/// A folder whose rows a file view shows: that of a tab, or one column of it.
@MainActor package protocol ShownFolder: AnyObject, Observable {
    var location: Location { get }
    var listing: ListingModel { get }
    /// Raised by every change of `location`.
    var visit: Int { get }
    /// Whether this is the folder of the tab, which commands act on.
    var isActive: Bool { get }
    var selection: Selection { get set }
    var scrollAnchor: FileName? { get set }
}

extension TabModel: ShownFolder {
    package var isActive: Bool { true }
}

/// One folder of the column view (ui.md section 2.3). The column of the tab's own folder shares its listing and its
/// selection. A column before it has the folder selected that the next one shows, and the one after it has nothing
/// selected.
@MainActor @Observable
package final class FolderColumn: ShownFolder {
    package static let defaultWidth = 190.0

    package let location: Location
    package let listing: ListingModel
    package let visit = 0
    package var width = defaultWidth
    package var scrollAnchor: FileName? {
        didSet {
            if isActive { tab?.scrollAnchor = scrollAnchor }
        }
    }
    @ObservationIgnored private weak var tab: TabModel?

    init(_ location: Location, listing: ListingModel, scrollAnchor: FileName? = nil, of tab: TabModel) {
        self.location = location
        self.listing = listing
        self.tab = tab
        self.scrollAnchor = scrollAnchor
    }

    package var isActive: Bool { tab?.location == location }

    /// Whether the tab still has this column.
    var isShown: Bool { tab?.folderColumns.contains { $0 === self } == true }

    /// Changes only in the column of the tab's own folder.
    package var selection: Selection {
        get {
            guard let tab else { return Selection() }
            if isActive { return tab.selection }
            let depth = location.path.components.count
            let components = tab.location.path.components
            return depth < components.count
                ? Selection(names: [components[depth]], anchor: components[depth]) : Selection()
        }
        set {
            if isActive { tab?.selection = newValue }
        }
    }
}
