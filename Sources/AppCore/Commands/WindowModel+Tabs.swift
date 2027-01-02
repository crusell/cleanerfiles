/// The commands that move tabs, and what the two panes show.
extension WindowModel {
    var stateForTabs: CommandState {
        pane(activePane).tabs.count > 1 ? .enabled : .disabled(.onlyTab)
    }

    /// In the layout with one pane the tab would go where nobody sees it.
    var stateForMovingToOtherPane: CommandState {
        layout == .single ? .disabled(.onePaneShows) : stateForTabs
    }

    /// Goes round at the ends.
    func showTab(by step: Int) {
        let pane = pane(activePane)
        pane.selectTab(at: (pane.selectedTab + step + pane.tabs.count) % pane.tabs.count)
    }

    /// Each pane keeps its side and its place as the active one.
    func swapPanes() { panes.first.exchangeTabs(with: panes.second) }

    /// Does nothing for a pane's only tab, or where nobody can open a window.
    public func moveTabToNewWindow(at index: Int, from side: PaneSide) {
        guard let onTabForNewWindow, let tab = pane(side).removeTab(at: index) else { return }
        onTabForNewWindow(tab)
    }
}
