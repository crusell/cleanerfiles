import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ResultList {
    @Test("Results are a flat list with a Path column after Name, which goes with the search")
    func pathColumn() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        let columns = pane.columns
        #expect(!columns.contains("path"))

        try await pane.find(["a/b/deep", "c/w"], for: "e")
        try await eventually { pane.columns.contains("path") }
        #expect(pane.columns == [columns[0], "path"] + columns.dropFirst())
        #expect(pane.shown == ["deep", "w"])
        let path = pane.table.column(withIdentifier: ColumnSpec.Field.path.identifier)
        let cell = try #require(pane.table.view(atColumn: path, row: 0, makeIfNecessary: true) as? ListCellView)
        #expect(cell.content?.text == "/a/b")

        let menu = try #require(pane.table.headerView?.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        #expect(!menu.items.contains { $0.title == ColumnSpec.Field.path.title })

        pane.tab.endSearch()
        try await pane.showsFolder()
        try await eventually { pane.columns == columns }
    }

    @Test("Moving and resizing columns during a search stores no Path and loses no column")
    func storedColumns() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        try await pane.find(["c/w"], for: "w")
        try await eventually { pane.columns.contains("path") }
        let stored = pane.tab.columns

        // Path, whose width lasts as long as the search.
        pane.table.tableColumns[1].width = 333
        #expect(pane.tab.columns == stored)
        #expect(pane.tab.shownColumns[1] == ColumnSpec(.path, width: 333))

        pane.table.tableColumns[2].width = 171
        #expect(pane.tab.columns.map(\.field) == stored.map(\.field))
        #expect(pane.tab.columns[1].width == 171)

        pane.table.moveColumn(3, toColumn: 2)
        await pane.settle()
        var moved = stored.map(\.field)
        moved.swapAt(1, 2)
        #expect(pane.tab.columns.map(\.field) == moved)
        #expect(pane.tab.shownColumns.map(\.field) == [.name, .path] + moved.dropFirst())

        pane.tab.endSearch()
        try await pane.showsFolder()
        try await eventually { pane.columns == moved.map(\.identifier.rawValue) }
        #expect(pane.tab.columns.map(\.field) == moved)
    }

    @Test("Two results of one name are two rows that can be selected, typed to and previewed")
    func oneName() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        try await pane.find(["a/b/same", "c/same"], for: "same")
        #expect(pane.shown == ["same", "same"])
        pane.window.makeFirstResponder(pane.table)

        pane.model.perform(.selectAll)
        await pane.settle()
        #expect(pane.table.selectedRowIndexes == [0, 1])
        try await eventually { pane.status.hasPrefix("2 items, 2 selected") }
        let list = PreviewList(of: pane.tab)
        #expect([list.url(at: 0)?.path, list.url(at: 1)?.path] == ["/a/b/same", "/c/same"])

        pane.press(.up)
        #expect(pane.table.selectedRowIndexes == [0])
        pane.press(.down)
        #expect(pane.table.selectedRowIndexes == [1])
        #expect(PreviewList(of: pane.tab).url(at: 0)?.path == "/c/same")
        pane.press(.text("s"))
        #expect(pane.table.selectedRowIndexes == [0])
    }

    @Test("The search bar is asked for once per search and tab, and takes the focus back with it when it goes")
    func searchBar() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        #expect(pane.chrome.searchBars.isEmpty)
        try await pane.find(["c/w"], for: "w")
        try await eventually { pane.chrome.searchBars.count == 1 }
        let bar = try #require(pane.chrome.searchBars.first)
        #expect(bar.parent === pane.controller)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: pane.controller.view) }
        pane.window.update()
        #expect(frame(bar.view).maxY == frame(pane.controller.pathBar.view).minY)
        #expect(frame(bar.view).width == 700)

        // Above the filter bar.
        pane.model.perform(.filterInPane)
        pane.window.update()
        #expect(frame(bar.view).minY == frame(pane.controller.filterBar).maxY)
        pane.type("zz")
        try await eventually { pane.chrome.states.last == .noResults }
        pane.tab.filter = nil

        try await pane.find([], for: "nothing")
        try await pane.find(["c/w"], for: "w")
        pane.tab.setSearchScope(.thisFolder)
        await pane.settle()
        #expect(pane.chrome.searchBars.count == 1)

        pane.window.makeFirstResponder(bar.view.subviews[0])
        pane.tab.endSearch()
        try await eventually { bar.view.superview == nil && bar.parent == nil }
        #expect(pane.window.firstResponder === pane.table)

        pane.tab.search(for: "w")
        try await eventually { pane.chrome.searchBars.count == 2 }
        pane.model.perform(.newTab)
        try await eventually { pane.chrome.searchBars[1].view.superview == nil }
        pane.model.pane(.first).selectTab(at: 0)
        try await eventually { pane.chrome.searchBars.count == 3 }
        #expect(pane.chrome.searchBars[2].view.superview != nil)
    }

    @Test("A new query that finds nothing gets a new state view")
    func newQuery() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        try await pane.find([], for: "one")
        try await eventually { pane.chrome.count(of: .noResults) >= 1 }
        await pane.settle()
        var count = pane.chrome.count(of: .noResults)
        try await pane.find([], for: "two")
        try await eventually { pane.chrome.count(of: .noResults) > count }

        pane.tab.endSearch()
        try await pane.showsFolder()
        pane.tab.filter = "one"
        try await eventually { pane.status == "0 results" }
        await pane.settle()
        count = pane.chrome.count(of: .noResults)
        pane.tab.filter = "two"
        try await eventually { pane.chrome.count(of: .noResults) == count + 1 }
    }

    @Test("The status bar says that it searches, and how many are found so far")
    func status() async throws {
        let locale = Locale(identifier: "en-GB")
        func text(_ state: PaneState, isSearch: Bool) -> String {
            statusText(PaneSummary(state: state, isSearch: isSearch), locale: locale)
        }
        #expect(text(.loading, isSearch: true) == "Searching…")
        #expect(text(.loadingMore(count: 1), isSearch: true) == "Searching… 1 found so far")
        #expect(text(.loadingMore(count: 1200), isSearch: true) == "Searching… 1,200 found so far")
        #expect(text(.loading, isSearch: false) == "Loading…")
        #expect(text(.loadingMore(count: 2), isSearch: false) == "Loading… 2 items so far")
        #expect(text(.noResults, isSearch: true) == "0 results")

        let pane = try await SearchedPane()
        defer { pane.close() }
        pane.tab.search(for: "w")
        let search = try await pane.search(1)
        try await eventually { pane.status == "Searching…" }
        search.yield(try pane.found(["c/w", "a/x"]))
        try await eventually { pane.status == "Searching… 2 found so far" }
        search.finish()
        try await eventually { pane.status.hasPrefix("2 items") }
    }
}
