import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// A tab that has been somewhere before, is at /a/b and has a folder to go forward to.
@MainActor private func usedTab(_ viewMode: ViewMode = .list) throws -> TabModel {
    let tab = TabModel(location: try location("old"))
    tab.viewMode = viewMode
    tab.navigate(to: try location("a", "b"))
    tab.navigate(to: try location("later"))
    tab.goBack()
    // As the view does it.
    let folder: any ShownFolder = tab.folderColumns.last ?? tab
    folder.scrollAnchor = name("top")
    tab.selection = Selection(names: [name("x"), name("y")], anchor: name("x"), focusRow: name("y"))
    return tab
}

/// What the user sees of where a tab is.
private struct Place: Equatable {
    let location: Location
    let scrollAnchor: FileName?
    let selection: Selection
    let history: NavigationHistory

    @MainActor init(_ tab: TabModel) {
        (location, scrollAnchor, selection, history) = (tab.location, tab.scrollAnchor, tab.selection, tab.history)
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SpringLoading {
    private let clock = ManualClock()
    private let opened = Recorder<String>()

    private func hover(_ spring: SpringLoading, _ id: String) {
        spring.hover(id) { [opened] in opened.append(id) }
    }

    private func waitForOpening() async {
        while opened.values.isEmpty, !Task.isCancelled { await Task.yield() }
    }

    // MARK: - Waiting

    @Test("A target opens once after 0.6 s and not before")
    func opensAfterDelay() async {
        let spring = SpringLoading(clock: clock)
        hover(spring, "a")
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(599))
        hover(spring, "a")
        await mainActorTurns()
        #expect(opened.values.isEmpty)
        #expect(clock.sleeperCount == 1)

        clock.advance(by: .milliseconds(1))
        await waitForOpening()
        hover(spring, "a")
        await mainActorTurns()
        #expect(opened.values == ["a"])
        #expect(clock.sleeperCount == 0)
    }

    @Test("Another target starts anew")
    func changeOfTarget() async {
        let spring = SpringLoading(clock: clock)
        hover(spring, "a")
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(500))
        hover(spring, "b")
        await clock.waitForSleeper()
        #expect(clock.sleeps == [SpringLoading.delay])
        clock.advance(by: .milliseconds(599))
        await mainActorTurns()
        #expect(opened.values.isEmpty)
        clock.advance(by: .milliseconds(1))
        await waitForOpening()
        #expect(opened.values == ["b"])
    }

    @Test("No target, and the end of the drag, stop the waiting", arguments: [true, false])
    func stops(byEnd: Bool) async {
        let spring = SpringLoading(clock: clock)
        hover(spring, "a")
        await clock.waitForSleeper()
        if byEnd { spring.end() } else { spring.hover(nil) {} }
        #expect(clock.sleeperCount == 0)
        clock.advance(by: .seconds(10))
        await mainActorTurns()
        #expect(opened.values.isEmpty)
    }

    @Test("A target does not open when its time has come just before the end of the drag")
    func endsInTheSameTurn() async {
        let spring = SpringLoading(clock: clock)
        hover(spring, "a")
        await clock.waitForSleeper()
        clock.advance(by: SpringLoading.delay)
        spring.end()
        await mainActorTurns()
        #expect(opened.values.isEmpty)
    }

    // MARK: - Going back

    @Test(
        "The end of the drag returns to the folder at its start, with the history as it was",
        arguments: [ViewMode.list, .icons, .columns])
    func returns(viewMode: ViewMode) throws {
        let tab = try usedTab(viewMode)
        let start = Place(tab)
        let spring = SpringLoading(clock: clock)
        #expect(!spring.isAway)
        for folder in [["a", "b", "c"], ["a"], ["a", "b"], ["d"]] {
            let folder = Location(fileSystem: .local, path: try VFSPath(components: folder.map(name)))
            spring.navigate(tab, to: folder)
            #expect(tab.location == folder)
        }
        #expect(spring.isAway)

        spring.end()
        #expect(Place(tab) == start)
        #expect(!spring.isAway)
        #expect(!tab.canCancelLoading)

        // The next drag starts from here again, and a second end does nothing.
        tab.navigate(to: try location("new"))
        let visit = tab.visit
        spring.end()
        #expect(tab.visit == visit)
        #expect(tab.location == (try location("new")))
    }

    @Test("The folder that the tab shows already is no navigation")
    func sameFolder() throws {
        let tab = try usedTab()
        let (start, visit) = (Place(tab), tab.visit)
        let spring = SpringLoading(clock: clock)
        spring.navigate(tab, to: tab.location)
        #expect(!spring.isAway)
        #expect(tab.visit == visit)
        #expect(Place(tab) == start)
    }

    @Test("A tab that the user has moved meanwhile stays, and another one goes back")
    func movedByUser() throws {
        let (moved, other) = (try usedTab(), try usedTab())
        let start = Place(other)
        let spring = SpringLoading(clock: clock)
        for tab in [moved, other] { spring.navigate(tab, to: try location("spring")) }
        moved.navigate(to: try location("user"))
        let stays = Place(moved)
        spring.end()
        #expect(Place(moved) == stays)
        #expect(Place(other) == start)
    }

    @Test("A closed tab is not kept")
    func closedTab() throws {
        let spring = SpringLoading(clock: clock)
        weak var closed: TabModel?
        do {
            let tab = try usedTab()
            closed = tab
            spring.navigate(tab, to: try location("spring"))
        }
        #expect(closed == nil)
        #expect(!spring.isAway)
        spring.end()
    }

    @Test("In column view the column of the folder comes back with its scroll position")
    func columns() throws {
        let tab = try usedTab(.columns)
        let spring = SpringLoading(clock: clock)
        // The column of /a/b goes, and comes back as a new one at its top.
        spring.navigate(tab, to: try location("a"))
        spring.navigate(tab, to: try location("a", "b"))
        let atTop = try #require(tab.folderColumns.last)
        #expect(atTop.scrollAnchor == nil)

        spring.end()
        let column = try #require(tab.folderColumns.last)
        #expect(tab.folderColumns.map(\.location.path.typed) == ["/", "/a", "/a/b"])
        #expect(column !== atTop)
        #expect(column.scrollAnchor == name("top"))
        #expect(column.listing === tab.listing)
        #expect(tab.scrollAnchor == name("top"))
    }

    @Test("In column view the column stays when the tab went to a folder inside")
    func columnStays() throws {
        let tab = try usedTab(.columns)
        let column = try #require(tab.folderColumns.last)
        let spring = SpringLoading(clock: clock)
        spring.navigate(tab, to: try location("a", "b", "c"))
        spring.end()
        #expect(tab.folderColumns.last === column)
        #expect(tab.listing === column.listing)
    }

    @Test("Results of a search come back, also in column view", arguments: [ViewMode.list, .columns])
    func results(viewMode: ViewMode) throws {
        let tab = try usedTab(viewMode)
        tab.search(for: "text")
        tab.selection = Selection(names: [name("/a/b/c")], anchor: name("/a/b/c"))
        tab.scrollAnchor = name("/a/b/a")
        let start = Place(tab)
        let spring = SpringLoading(clock: clock)
        spring.navigate(tab, to: try location("a", "b", "c"))
        #expect(tab.search == nil)
        spring.end()
        #expect(Place(tab) == start)
        #expect(tab.search?.text == "text")
        #expect(tab.showsResults)
        #expect(tab.folderColumns.isEmpty)
        #expect(tab.listing.state == .idle)

        // The folder under the results is still known.
        tab.endSearch()
        #expect(tab.selection.names == [name("x"), name("y")])
        #expect(tab.scrollAnchor == name("top"))
    }

    @Test("A filter comes back")
    func filter() throws {
        let tab = try usedTab()
        tab.filter = "x"
        let spring = SpringLoading(clock: clock)
        spring.navigate(tab, to: try location("spring"))
        #expect(tab.filter == nil)
        spring.end()
        #expect(tab.filter == "x")
        #expect(tab.listing.arrangement.filter == "x")
    }

    @Test("The folder is listed again in the pane that shows it", arguments: [ViewMode.list, .columns])
    func listsAgain(viewMode: ViewMode) async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in [["a"], ["a", "b"], ["c"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        try await files.writeFile(VFSPath(components: ["a", "b", "x"].map(name)), Data())
        let tab = TabModel(location: try location("a", "b"))
        tab.viewMode = viewMode
        let window = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: try location())))
        let folder = PaneFolder(window: window, side: .first, services: testServices(files))
        func waitUntilListed() async {
            while tab.listing.state != .loaded, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
        }
        await waitUntilListed()
        tab.selection.select(name("x"))

        let spring = SpringLoading(clock: clock)
        spring.navigate(tab, to: try location("c"))
        await waitUntilListed()
        #expect(tab.listing.rows.names.isEmpty)
        spring.end()
        await waitUntilListed()
        #expect(tab.listing.rows.names == ["x"])
        #expect(tab.selection.names == [name("x")])
        withExtendedLifetime(folder) {}
    }
}
