import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Filter {
    /// Sets the filter and returns the names that then show.
    private func filter(_ text: String?, in pane: SearchPane) async throws -> [String] {
        let changes = pane.tab.listing.changes
        pane.tab.filter = text
        return try await shownNames(changes) { $0.change == .reset }
    }

    @Test("The filter changes the order only, and lists nothing")
    func orderOnly() async throws {
        let pane = try await SearchPane()
        let entries = pane.tab.listing.entries
        #expect(pane.shown == ["b", "Résumé", "x", "y"])

        #expect(try await filter("RESUME", in: pane) == ["Résumé"], "Case and diacritics aside")
        try await pane.summary { $0.itemCount == 1 }
        #expect(pane.tab.listing.entries == entries)
        #expect(try await filter("", in: pane) == ["b", "Résumé", "x", "y"], "Open and empty")
        #expect(try await filter("x", in: pane) == ["x"])
        #expect(try await filter(nil, in: pane) == ["b", "Résumé", "x", "y"])
        #expect(pane.tab.listing.entries == entries)
        #expect(pane.files.listCount == 1)
        #expect(pane.search.runs.values.isEmpty)
    }

    @Test("A filter that nothing matches gives No results, and Esc clears it")
    func noResults() async throws {
        let pane = try await SearchPane()
        pane.window.perform(.filterInPane)
        pane.tab.filter = "nothing"
        try await pane.summary { $0.state == .noResults }
        #expect(pane.folder.summary.itemCount == 0)
        #expect(!pane.folder.summary.isSearch)

        #expect(pane.window.state(of: .cancel) == .enabled)
        pane.window.perform(.cancel)
        #expect(pane.tab.filter == nil)
        try await pane.summary { $0.state == .content && $0.itemCount == 4 }
        #expect(pane.window.state(of: .cancel) == .disabled(.nothingToCancel))
        #expect(pane.files.listCount == 1)
    }

    @Test("Select All, the selected items, Quick Look and the status bar agree with what is shown")
    func shownItems() async throws {
        let pane = try await SearchPane()
        pane.window.perform(.selectAll)
        try await pane.summary { $0.selectedCount == 4 }
        _ = try await filter("x", in: pane)
        try await pane.summary { $0.selectedCount == 1 && $0.itemCount == 1 }
        #expect(pane.tab.selectedEntries.map(\.name) == [name("x")])
        #expect(pane.folder.summary.selectedSize == 1)
        let preview = PreviewList(of: pane.tab)
        #expect(preview.count == 1)
        #expect(preview.url(at: 0)?.path == "/a/x")

        pane.window.perform(.selectAll)
        #expect(pane.tab.selection.names == [name("x")])
    }

    @Test("A navigation clears the filter")
    func navigation() async throws {
        let pane = try await SearchPane()
        _ = try await filter("x", in: pane)
        pane.tab.navigate(to: try location("c"))
        #expect(pane.tab.filter == nil)
        try await pane.summary { $0.state == .content && $0.itemCount == 2 }
        #expect(pane.shown == ["v", "w"])
    }

    @Test("Over results the first Esc closes the filter, and the second shows the folder without one")
    func overResults() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        let run = try await pane.search.run(1)
        run.send(try found("/a/b/readme", "/a/b/other"))
        run.finish()
        try await pane.summary { $0.isSearch && $0.state == .content && $0.itemCount == 2 }

        pane.window.perform(.filterInPane)
        pane.tab.filter = "read"
        try await pane.summary { $0.itemCount == 1 }
        #expect(pane.shown == ["readme"])
        pane.window.perform(.cancel)
        #expect(pane.tab.filter == nil)
        #expect(pane.tab.search?.text == "e")
        try await pane.summary { $0.itemCount == 2 }
        #expect(pane.search.runs.values.count == 1)

        pane.window.perform(.filterInPane)
        pane.tab.filter = "read"
        pane.window.perform(.cancel)
        pane.window.perform(.cancel)
        #expect(pane.tab.search == nil)
        try await pane.summary { !$0.isSearch && $0.state == .content && $0.itemCount == 4 }
        #expect(pane.tab.filter == nil)
    }

    @Test("In This Folder one Esc ends the search and its filter")
    func thisFolder() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "x")
        pane.tab.setSearchScope(.thisFolder)
        #expect(pane.tab.filter == "x")
        pane.window.perform(.cancel)
        #expect(pane.tab.search == nil)
        #expect(pane.tab.filter == nil)
        try await pane.summary { !$0.isSearch && $0.state == .content && $0.itemCount == 4 }
    }

    @Test("Filter in Pane turns a search in This Folder into a filter with its text")
    func becomesFilter() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "x")
        pane.tab.setSearchScope(.thisFolder)
        pane.window.perform(.filterInPane)
        #expect(pane.tab.search == nil)
        #expect(pane.tab.filter == "x")
    }
}
