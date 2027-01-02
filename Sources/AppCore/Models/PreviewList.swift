import Foundation
import LocalFS
import VFS

/// What Quick Look shows of a tab: the selected items in the order of the list, or the folder when there are none.
/// Nothing as long as the folder is read and the selected items are still to come, and for a folder in an archive, whose
/// members cannot be fetched yet.
package struct PreviewList: Equatable {
    private let folder: Location?
    private let names: [FileName]
    /// Of a server, for what the listing says of the files. Empty on the Mac.
    private let entries: [Entry]
    /// Whether `names` stand for results of a search.
    private let areResults: Bool
    private let isWaiting: Bool

    @MainActor package init(of tab: TabModel) {
        if case .archive = tab.location.fileSystem { folder = nil } else { folder = tab.location }
        // Of several the whole list is searched.
        let selected: [Entry] =
            switch folder == nil ? 0 : tab.selection.names.count {
            case 0: []
            case 1: [tab.selectedEntry].compactMap(\.self)
            default: tab.selectedEntries
            }
        names = selected.map(\.name)
        entries = folder?.fileSystem == .local ? [] : selected
        areResults = tab.showsResults
        // The selection also keeps the names of items that are gone.
        let isRead =
            switch tab.listing.state {
            case .idle, .loading, .partial: false
            case .loaded, .error, .disconnected: true
            }
        isWaiting = names.isEmpty && !tab.selection.names.isEmpty && !isRead
    }

    package var count: Int { folder == nil ? 0 : isWaiting ? 0 : max(names.count, 1) }

    /// Whether the items are on a server, so that they have no URL before they are fetched.
    package var isRemote: Bool { folder?.fileSystem.connectionID != nil }

    /// Where the item at `index` of an earlier list is now.
    package func index(ofItem index: Int, in earlier: PreviewList) -> Int? {
        guard folder == earlier.folder, earlier.names.indices.contains(index) else { return nil }
        return names.firstIndex(of: earlier.names[index])
    }

    /// Made when it is asked for, because a selection can be large.
    private func location(at index: Int) -> Location? {
        guard let folder, (0..<count).contains(index) else { return nil }
        guard !names.isEmpty else { return folder }
        return folder.path.item(names[index], isResult: areResults)
            .map { Location(fileSystem: folder.fileSystem, path: $0) }
    }

    /// Of an item on the Mac.
    package func url(at index: Int) -> URL? {
        isRemote ? nil : location(at: index).flatMap { fileURL($0.path) }
    }

    /// Of an item on a server. nil for the folder itself.
    package func entry(at index: Int) -> Entry? { entries.indices.contains(index) ? entries[index] : nil }

    /// What is to be fetched for it.
    package func item(at index: Int) -> QuickLookCache.Item? {
        guard let entry = entry(at: index), let location = location(at: index) else { return nil }
        return QuickLookCache.Item(entry, at: location)
    }
}
