import Foundation
import VFS

/// What is stored of a main window to open it again (ui.md section 1.6).
struct WindowSnapshot: Codable, Equatable {
    struct Pane: Codable, Equatable {
        /// Never empty.
        var tabs: [Tab]
        /// Always one of `tabs`.
        var selectedTab: Int
    }

    struct Tab: Codable, Equatable {
        var current: HistoryEntry
        /// Of the folder of `current`, to find it after it has been moved.
        var bookmark: Data?
        /// Newest last.
        var back: [HistoryEntry]
        var forward: [HistoryEntry]
        var viewMode: ViewMode
        var sort: SortDescriptor
        var foldersFirst: Bool
        var columns: [ColumnSpec]
    }

    static let historyLimit = 20
    /// Of all folders of a tab together.
    static let selectionLimit = 1_000

    var frame: String?
    var layout: PaneLayout
    var activePane: PaneSide
    var paneSplit: Double
    var density: Density
    var listTextSize: Int
    var showsTabBar: Bool
    var showsHiddenFiles: Bool
    var sidebarVisible: Bool
    var first: Pane
    var second: Pane

    private var isUsable: Bool { [first, second].allSatisfy { $0.tabs.indices.contains($0.selectedTab) } }

    /// nil for data that is damaged or of another version.
    init?(_ data: Data) {
        guard let snapshot = try? JSONDecoder().decode(Self.self, from: data), snapshot.isUsable else { return nil }
        self = snapshot
    }

    @MainActor init(_ window: WindowModel) {
        frame = window.frame
        layout = window.layout
        activePane = window.activePane
        paneSplit = window.paneSplit
        density = window.density
        listTextSize = window.listTextSize
        showsTabBar = window.showsTabBar
        showsHiddenFiles = window.showsHiddenFiles
        sidebarVisible = window.sidebarVisible
        first = Pane(window.panes.first)
        second = Pane(window.panes.second)
    }
}

extension WindowSnapshot.Pane {
    @MainActor fileprivate init(_ pane: PaneModel) {
        tabs = pane.tabs.map(WindowSnapshot.Tab.init)
        selectedTab = pane.selectedTab
    }
}

extension WindowSnapshot.Tab {
    @MainActor fileprivate init(_ tab: TabModel) {
        // The folders nearest to the current one keep their selection first.
        var names = WindowSnapshot.selectionLimit
        func limited(_ entry: HistoryEntry) -> HistoryEntry {
            var entry = entry
            if entry.selection.names.count > names {
                entry.selection.names = Set(entry.selection.names.prefix(names))
            }
            names -= entry.selection.names.count
            return entry
        }
        func limited(_ entries: [HistoryEntry]) -> [HistoryEntry] {
            entries.suffix(WindowSnapshot.historyLimit).reversed().map(limited).reversed()
        }
        current = limited(tab.current)
        bookmark = tab.bookmark
        back = limited(tab.history.back)
        forward = limited(tab.history.forward)
        viewMode = tab.viewMode
        sort = tab.sort
        foldersFirst = tab.foldersFirst
        columns = tab.columns
    }
}

extension WindowModel {
    convenience init(
        _ snapshot: WindowSnapshot, id: WindowID, homeFolder: VFSPath, recentFolders: RecentFolders
    ) {
        self.init(
            id: id, first: PaneModel(snapshot.first), second: PaneModel(snapshot.second), homeFolder: homeFolder,
            recentFolders: recentFolders)
        frame = snapshot.frame
        layout = snapshot.layout
        activePane = snapshot.activePane
        paneSplit = snapshot.paneSplit
        density = snapshot.density
        listTextSize = snapshot.listTextSize
        showsTabBar = snapshot.showsTabBar
        showsHiddenFiles = snapshot.showsHiddenFiles
        sidebarVisible = snapshot.sidebarVisible
    }
}
