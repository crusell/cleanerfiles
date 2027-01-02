import AppCore
import Observation
import TestSupport
import Testing
import VFS

@MainActor private func makeTab(_ name: String) throws -> TabModel {
    TabModel(location: try location(name))
}

/// A window whose first pane has `count` tabs, and whose second pane has one.
@MainActor private func makeWindow(firstPaneTabs count: Int = 1) throws -> WindowModel {
    let first = PaneModel(tab: try makeTab("tab0"))
    for index in 1..<count {
        first.addTab(try makeTab("tab\(index)"))
    }
    return WindowModel(first: first, second: PaneModel(tab: try makeTab("second")))
}

/// Compares tab objects, not their contents.
@MainActor private func identities(_ tabs: [TabModel]) -> [ObjectIdentifier] {
    tabs.map { ObjectIdentifier($0) }
}

@MainActor private func countCloseRequests(of window: WindowModel) -> Recorder<Void> {
    let requests = Recorder<Void>()
    window.onCloseRequest = { requests.append(()) }
    return requests
}

/// Reads the number of tabs at the start and again, at once, at every change.
@MainActor private final class TabCountWatcher {
    private let pane: PaneModel
    private(set) var counts: [Int] = []

    init(_ pane: PaneModel) {
        self.pane = pane
    }

    func watch() {
        withObservationTracking {
            counts.append(pane.tabs.count)
        } onChange: {
            MainActor.assumeIsolated { self.watch() }
        }
    }
}

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_WindowModel {
    @Test("A window has two panes, side by side with the first one active")
    func twoPanes() throws {
        let first = PaneModel(tab: try makeTab("left"))
        let second = PaneModel(tab: try makeTab("right"))
        let window = WindowModel(first: first, second: second)

        #expect(window.panes.first === first)
        #expect(window.panes.second === second)
        #expect(window.pane(.first) === first)
        #expect(window.pane(.second) === second)
        #expect(window.activePane == .first)
        #expect(window.layout == .sideBySide)
        #expect(window.id != (try makeWindow().id))
    }

    @Test("Switch Pane changes the active pane and back")
    func switchPane() throws {
        let window = try makeWindow()
        window.switchPane()
        #expect(window.activePane == .second)
        window.switchPane()
        #expect(window.activePane == .first)
    }

    @Test("Side by side and stacked show both panes", arguments: [PaneLayout.sideBySide, .stacked])
    func bothVisible(layout: PaneLayout) throws {
        let window = try makeWindow()
        window.layout = layout
        #expect(window.visiblePanes == [.first, .second])
        window.switchPane()
        #expect(window.visiblePanes == [.first, .second])
    }

    @Test("Single layout shows the active pane; Switch Pane shows the hidden one, which keeps its state")
    func singleLayout() throws {
        let window = try makeWindow(firstPaneTabs: 3)
        let pane = window.pane(.first)
        pane.selectTab(at: 1)
        pane.currentTab.navigate(to: try location("elsewhere"))
        pane.currentTab.selection.select(name("a"))
        let tabs = identities(pane.tabs)
        let location = pane.currentTab.location
        let selection = pane.currentTab.selection

        window.layout = .single
        #expect(window.visiblePanes == [.first])
        window.switchPane()
        #expect(window.visiblePanes == [.second])

        #expect(identities(pane.tabs) == tabs)
        #expect(pane.selectedTab == 1)
        #expect(pane.currentTab.location == location)
        #expect(pane.currentTab.selection == selection)
    }

    @Test("A new tab is added at the end and selected")
    func addTab() throws {
        let pane = PaneModel(tab: try makeTab("a"))
        #expect(pane.selectedTab == 0)
        let added = try makeTab("b")
        pane.addTab(added)
        #expect(pane.tabs.count == 2)
        #expect(pane.selectedTab == 1)
        #expect(pane.currentTab === added)

        pane.selectTab(at: 0)
        #expect(pane.currentTab === pane.tabs[0])
        pane.addTab(try makeTab("c"))
        #expect(pane.selectedTab == 2)
    }

    @Test("A new tab shows a list sorted by name, with four columns")
    func tabDefaults() throws {
        let tab = try makeTab("a")
        #expect(tab.viewMode == .list)
        #expect(tab.sort == .init(key: .name, ascending: true))
        #expect(tab.columns.map(\.field) == [.name, .modified, .size, .kind])
        #expect(tab.selection == Selection())
        #expect(tab.scrollAnchor == nil)
        #expect(tab.history == NavigationHistory())
    }

    @Test("The list starts at Regular density and a text size of 13")
    func listDefaults() throws {
        let window = try makeWindow()
        #expect(window.density == .regular)
        #expect(window.listTextSize == 13)
        #expect(Density.allCases == [.compact, .regular, .comfortable])
    }

    @Test("The list text size is limited to 10 to 18", arguments: [(9, 10), (10, 10), (18, 18), (19, 18)])
    func listTextSize(asked: Int, expected: Int) throws {
        let window = try makeWindow()
        window.listTextSize = asked
        #expect(window.listTextSize == expected)
    }

    @Test(
        "Closing a tab keeps the selected tab, or selects its neighbour",
        arguments: [
            // selected, closed, then the original index of the tab selected afterwards
            (1, 1, 2),  // the selected tab, in the middle
            (3, 3, 2),  // the selected tab, at the end
            (0, 0, 1),  // the selected tab, at the start
            (2, 0, 2),  // an earlier tab
            (1, 3, 1),  // a later tab
        ])
    func closeTab(selected: Int, closed: Int, expected: Int) throws {
        let window = try makeWindow(firstPaneTabs: 4)
        let requests = countCloseRequests(of: window)
        let pane = window.pane(.first)
        let tabs = pane.tabs
        pane.selectTab(at: selected)

        window.closeTab(at: closed, in: .first)

        var remaining = tabs
        remaining.remove(at: closed)
        #expect(identities(pane.tabs) == identities(remaining))
        #expect(pane.currentTab === tabs[expected])
        #expect(requests.values.isEmpty)
    }

    @Test("Closing a pane's last tab asks the window to close and keeps the tab")
    func closeLastTab() throws {
        let window = try makeWindow()
        let requests = countCloseRequests(of: window)
        let tab = window.pane(.second).currentTab

        window.closeTab(at: 0, in: .second)

        #expect(requests.values.count == 1)
        #expect(identities(window.pane(.second).tabs) == identities([tab]))
        #expect(window.pane(.second).selectedTab == 0)
    }

    @Test(
        "Reordering keeps the same tab selected",
        arguments: [
            // selected, from, to, then the original indexes in their new order
            (1, 1, 3, [0, 2, 3, 1]),  // the selected tab, towards the end
            (3, 3, 0, [3, 0, 1, 2]),  // the selected tab, towards the start
            (1, 0, 2, [1, 2, 0, 3]),  // another tab, across it towards the end
            (1, 3, 0, [3, 0, 1, 2]),  // another tab, across it towards the start
            (2, 2, 2, [0, 1, 2, 3]),  // nowhere
        ])
    func moveTab(selected: Int, source: Int, destination: Int, order: [Int]) throws {
        let pane = try makeWindow(firstPaneTabs: 4).pane(.first)
        let tabs = pane.tabs
        pane.selectTab(at: selected)

        pane.moveTab(from: source, to: destination)

        #expect(identities(pane.tabs) == identities(order.map { tabs[$0] }))
        #expect(pane.currentTab === tabs[selected])
    }

    @Test("Observers never see a tab missing while tabs are reordered")
    func moveTabIsOneChange() throws {
        let pane = try makeWindow(firstPaneTabs: 2).pane(.first)
        let watcher = TabCountWatcher(pane)
        watcher.watch()

        pane.moveTab(from: 1, to: 0)

        #expect(watcher.counts == [2, 2])
    }

    @Test("A tab moved to the other pane keeps its state and is selected there")
    func moveToOtherPane() throws {
        let window = try makeWindow(firstPaneTabs: 3)
        let requests = countCloseRequests(of: window)
        let source = window.pane(.first)
        let target = window.pane(.second)
        let tabs = source.tabs
        let moved = tabs[1]
        moved.navigate(to: try location("elsewhere"))
        moved.selection.select(name("a"))
        let history = moved.history
        let selection = moved.selection
        let other = target.currentTab
        source.selectTab(at: 1)

        window.moveTabToOtherPane(at: 1, from: .first)

        #expect(identities(source.tabs) == identities([tabs[0], tabs[2]]))
        #expect(source.currentTab === tabs[2])
        #expect(identities(target.tabs) == identities([other, moved]))
        #expect(target.currentTab === moved)
        #expect(moved.history == history)
        #expect(moved.selection == selection)
        #expect(window.activePane == .first)
        #expect(requests.values.isEmpty)
    }

    @Test("A pane's only tab is not moved to the other pane")
    func moveOnlyTab() throws {
        let window = try makeWindow()
        let requests = countCloseRequests(of: window)
        let first = identities(window.pane(.first).tabs)
        let second = identities(window.pane(.second).tabs)

        window.moveTabToOtherPane(at: 0, from: .second)

        #expect(identities(window.pane(.first).tabs) == first)
        #expect(identities(window.pane(.second).tabs) == second)
        #expect(requests.values.isEmpty)
    }

    // MARK: - Bottom panel

    @Test("Show Transfers toggles the panel and its check mark; hiding gives the focus to the active pane once")
    func showTransfers() throws {
        let window = try makeWindow()
        var focused = 0
        window.onFocusFileView = { focused += 1 }
        #expect(window.bottomPanel == BottomPanelState())
        #expect(window.state(of: .showTransfers) == .enabled)

        window.perform(.showTransfers)
        #expect(window.bottomPanel.tab == .transfers)
        #expect(window.state(of: .showTransfers) == CommandState(isChecked: true))
        #expect(focused == 0)
        #expect(window.bottomPanelHasFocus, "The panel that opens takes the focus")

        window.bottomPanel.height = 300
        window.perform(.showTransfers)
        #expect(window.bottomPanel == BottomPanelState(height: 300))
        #expect(!window.bottomPanelHasFocus)
        #expect(window.state(of: .showTransfers) == .enabled)
        #expect(focused == 1)
    }

    @Test("The default height is the header and seven rows, and more than the minimum")
    func panelHeight() {
        #expect(BottomPanelState.defaultHeight == 244)
        #expect(BottomPanelState.minimumHeight < BottomPanelState.defaultHeight)
    }

    @Test("Focus Next Region goes through a visible bottom panel after the panes, and leaves a hidden one out")
    func panelRegion() throws {
        let window = try makeWindow()
        // nil: the sidebar.
        func move(_ command: Command) -> String? {
            // As the views do.
            window.onFocusFileView = { window.sidebarHasFocus = false }
            window.perform(command)
            if window.sidebarHasFocus {
                #expect(!window.bottomPanelHasFocus)
                return nil
            }
            if window.bottomPanelHasFocus { return "panel" }
            return window.activePane == .first ? "first" : "second"
        }
        window.bottomPanel.tab = .transfers
        #expect(
            (1...5).map { _ in move(.focusNextRegion) } == ["second", "panel", nil, "first", "second"])
        #expect((1...4).map { _ in move(.focusPreviousRegion) } == ["first", nil, "panel", "second"])

        window.layout = .single
        #expect((1...3).map { _ in move(.focusNextRegion) } == ["panel", nil, "second"])

        window.layout = .sideBySide
        window.perform(.showTransfers)
        #expect((1...3).map { _ in move(.focusNextRegion) } == [nil, "first", "second"])
    }
}
