import Observation

/// One of the two panes of a window: its tabs and which of them shows.
@MainActor @Observable
public final class PaneModel {
    /// Never empty.
    public private(set) var tabs: [TabModel]
    /// Always one of `tabs`.
    public private(set) var currentTab: TabModel

    public var selectedTab: Int { tabs.firstIndex { $0 === currentTab }! }

    public init(tab: TabModel) {
        tabs = [tab]
        currentTab = tab
    }

    init(_ snapshot: WindowSnapshot.Pane) {
        let tabs = snapshot.tabs.map(TabModel.init)
        self.tabs = tabs
        currentTab = tabs[snapshot.selectedTab]
    }

    /// Appends `tab` and selects it. It shows hidden files if the other tabs of the window do.
    public func addTab(_ tab: TabModel) {
        let showsHiddenFiles = currentTab.listing.arrangement.showsHiddenFiles
        for listing in tab.listings { listing.arrangement.showsHiddenFiles = showsHiddenFiles }
        tabs.append(tab)
        currentTab = tab
    }

    public func selectTab(at index: Int) {
        currentTab = tabs[index]
    }

    /// `destination` is the index the tab has afterwards. The same tab stays selected.
    public func moveTab(from source: Int, to destination: Int) {
        // One assignment, so that no observer sees `tabs` without the current tab.
        var reordered = tabs
        reordered.insert(reordered.remove(at: source), at: destination)
        tabs = reordered
    }

    /// No observer sees `tabs` without the current tab, as for `moveTab`.
    func exchangeTabs(with other: PaneModel) {
        let (mine, shown) = (tabs, currentTab)
        (tabs, currentTab) = (mine + other.tabs, other.currentTab)
        tabs = other.tabs
        (other.tabs, other.currentTab) = (other.tabs + mine, shown)
        other.tabs = mine
    }

    /// `nil`, and nothing changes, for the only tab. The same tab stays selected; if it is the removed one, the tab
    /// that takes its index, or the last.
    func removeTab(at index: Int) -> TabModel? {
        guard tabs.count > 1 else { return nil }
        if tabs[index] === currentTab {
            currentTab = tabs[index + 1 < tabs.count ? index + 1 : index - 1]
        }
        return tabs.remove(at: index)
    }
}
