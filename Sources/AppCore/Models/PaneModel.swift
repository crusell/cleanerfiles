import Observation

/// One of the two panes of a window: its tabs and which of them shows.
@MainActor @Observable
public final class PaneModel {
    /// Never empty.
    public private(set) var tabs: [TabModel]
    /// Always a valid index of `tabs`.
    public private(set) var selectedTab = 0

    public var currentTab: TabModel { tabs[selectedTab] }

    public init(tab: TabModel) {
        tabs = [tab]
    }

    /// Appends `tab` and selects it.
    public func addTab(_ tab: TabModel) {
        tabs.append(tab)
        selectedTab = tabs.count - 1
    }

    public func selectTab(at index: Int) {
        precondition(tabs.indices.contains(index))
        selectedTab = index
    }

    /// `destination` is the index the tab has afterwards. The same tab stays selected.
    public func moveTab(from source: Int, to destination: Int) {
        let selected = currentTab
        tabs.insert(tabs.remove(at: source), at: destination)
        selectedTab = tabs.firstIndex { $0 === selected } ?? selectedTab
    }

    /// The same tab stays selected; if it is the removed one, the tab that takes its index, or the last.
    /// The caller must not remove the only tab.
    func removeTab(at index: Int) -> TabModel {
        let selected = currentTab
        let removed = tabs.remove(at: index)
        selectedTab = tabs.firstIndex { $0 === selected } ?? min(index, tabs.count - 1)
        return removed
    }
}
