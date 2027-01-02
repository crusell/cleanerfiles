import Foundation
import InMemoryFS
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SelectByPattern {
    private let window: WindowModel
    private var tab: TabModel { window.panes.first.currentTab }

    /// On /left, with these files and a hidden one.
    init() async throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("left"))),
            second: PaneModel(tab: TabModel(location: try location("right"))))
        let files = InMemoryFileSystem()
        try await files.createDirectory(path("left"))
        for file in ["a.jpg", "B.JPG", "a.jpeg", "b.txt", "[x]", "é.png", ".hidden.jpg"] {
            try await files.writeFile(path("left", file), Data())
        }
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
    }

    @Test(
        "* stands for any text and ? for one character, and the whole name has to fit",
        arguments: [
            ("*.jpg", ["a.jpg", "B.JPG"]), ("?.jp*", ["a.jpg", "B.JPG", "a.jpeg"]), ("*", nil), ("", []),
            ("a", []), ("a*", ["a.jpg", "a.jpeg"]), ("??", []), ("*j?g", ["a.jpg", "B.JPG"]), ("[x]", ["[x]"]),
            ("**.*t", ["b.txt"]), ("e\u{301}.*", ["é.png"]), ("É*", ["é.png"]), (".hidden*", []), ("*.", []),
        ] as [(String, [String]?)])
    func patterns(_ pattern: String, _ expected: [String]?) throws {
        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        model.pattern = pattern
        let expected = expected ?? ["a.jpg", "B.JPG", "a.jpeg", "b.txt", "[x]", "é.png"]
        #expect(model.count == expected.count)
        #expect(Set(model.matches.map(\.display)) == Set(expected))
    }

    @Test("Select replaces the selection and closes the sheet")
    func select() throws {
        tab.selection.select(name("b.txt"))
        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        model.pattern = "nothing"
        model.select()
        #expect(window.patternSelection != nil, "Nothing matches")
        #expect(tab.selection.names == [name("b.txt")])
        model.pattern = "*.jpg"
        model.select()
        #expect(window.patternSelection == nil)
        #expect(tab.selection.names == [name("a.jpg"), name("B.JPG")])
    }

    @Test("Cancel leaves the selection, and a folder that the tab has left meanwhile has no matches")
    func cancel() throws {
        tab.selection.select(name("b.txt"))
        window.perform(.selectByPattern)
        try #require(window.patternSelection).pattern = "*.jpg"
        window.patternSelection?.cancel()
        #expect(window.patternSelection == nil && tab.selection.names == [name("b.txt")])

        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        model.pattern = "*.jpg"
        tab.navigate(to: try location("right"))
        #expect(model.count == 0)
        model.select()
        #expect(tab.selection.names.isEmpty)
    }

    @Test("Items that arrive while the sheet is open are counted and selected")
    func itemsArrive() async throws {
        window.perform(.selectByPattern)
        let model = try #require(window.patternSelection)
        model.pattern = "*.jpg"
        #expect(model.count == 2)
        let files = InMemoryFileSystem()
        try await files.createDirectory(path("left"))
        for file in ["b.jpg", "c.jpg", "d.jpg"] { try await files.writeFile(path("left", file), Data()) }
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
        let told = Recorder<Void>()
        withObservationTracking {
            _ = model.count
        } onChange: {
            told.append(())
        }
        tab.listingChanged()
        #expect(told.values.count == 1 && model.count == 3)
        model.select()
        #expect(tab.selection.names == [name("b.jpg"), name("c.jpg"), name("d.jpg")])
    }

    @Test("A pattern with many stars is fast")
    func stars() {
        let text = [Character](repeating: "a", count: 2_000)
        let pattern = Array(String(repeating: "*a", count: 30) + "b")
        #expect(!PatternSelection.matches(text[...], pattern))
    }

    @Test("Invert Selection takes what shows and was not selected, and Deselect All leaves nothing")
    func invert() {
        tab.selection = Selection(names: [name("a.jpg"), name("B.JPG"), name("[x]")])
        window.perform(.invertSelection)
        #expect(tab.selection.names == [name("a.jpeg"), name("b.txt"), name("é.png")])
        window.perform(.deselectAll)
        #expect(tab.selection.names.isEmpty)
        #expect(window.state(of: .deselectAll) == .disabled(.nothingSelected))
    }
}
