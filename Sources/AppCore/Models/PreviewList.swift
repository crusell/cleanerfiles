import Foundation
import LocalFS
import VFS

/// What Quick Look shows of a tab: the selected items in the order of the list, or the folder when there are none.
/// Nothing as long as the folder is read and the selected items are still to come, and for a folder on a server, whose files have no
/// URL here.
package struct PreviewList: Equatable {
    private let folder: VFSPath?
    private let names: [FileName]
    /// Whether `names` stand for results of a search.
    private let areResults: Bool
    private let isWaiting: Bool

    @MainActor package init(of tab: TabModel) {
        folder = tab.location.fileSystem == .local ? tab.location.path : nil
        names = folder == nil ? [] : tab.selectedEntries.map(\.name)
        areResults = tab.search?.showsResults == true
        // The selection also keeps the names of items that are gone.
        let isRead =
            switch tab.listing.state {
            case .idle, .loading, .partial: false
            case .loaded, .error, .disconnected: true
            }
        isWaiting = names.isEmpty && !tab.selection.names.isEmpty && !isRead
    }

    package var count: Int { folder == nil ? 0 : isWaiting ? 0 : max(names.count, 1) }

    /// Where the item at `index` of an earlier list is now.
    package func index(ofItem index: Int, in earlier: PreviewList) -> Int? {
        guard folder == earlier.folder, earlier.names.indices.contains(index) else { return nil }
        return names.firstIndex(of: earlier.names[index])
    }

    /// Made when it is asked for, because a selection can be large.
    package func url(at index: Int) -> URL? {
        guard let folder, (0..<count).contains(index) else { return nil }
        return names.isEmpty ? fileURL(folder) : folder.item(names[index], isResult: areResults).flatMap(fileURL)
    }
}
