import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import PaneUI

/// A main window on injected services, shown off screen. Its folders are in memory: /a with the files x and y and the
/// folders b and d, and /c, which is also the one volume of the sidebar. A search finds what the test sends.
@MainActor private final class Journey {
    let chrome = SearchChrome()
    let searches = Recorder<AsyncStream<SearchEvent>.Continuation>()
    let requests = Recorder<SearchRequest>()
    let opened = Recorder<String>()
    let main: MainWindow
    let content: ContentSplitViewController
    let window: OffscreenWindow

    var model: WindowModel { main.model }
    var folder: PaneFolder { main.folders.first }
    var tab: TabModel { folder.tab }
    var controller: PaneViewController { content.paneArea.panes[0] }
    var list: ListViewController { controller.fileViewController as! ListViewController }
    var table: NSTableView { list.table }
    var status: String { controller.statusBar.label.stringValue }
    var shown: [String] { list.dataSource.rows.order.indices.map { list.dataSource.entry(at: $0).name.display } }
    var selected: [String] { tab.selectedEntries.compactMap { tab.path(of: $0)?.typed }.sorted() }

    init() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in ["a", "c"] { try await files.createDirectory(VFSPath.root.appending(folder)) }
        let a = try VFSPath.root.appending("a")
        let c = try VFSPath.root.appending("c")
        for folder in ["b", "d"] { try await files.createDirectory(a.appending(folder)) }
        for file in ["x", "y"] { try await files.writeFile(a.appending(file), Data(count: 1)) }
        try await files.writeFile(c.appending("z"), Data(count: 1))
        let (searches, requests, opened) = (searches, requests, opened)
        let services = FolderServices(
            fileSystem: { $0 == .local ? files : nil },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: {
                AsyncStream {
                    $0.yield([c: MountedVolume(name: "Other")])
                    $0.finish()
                }
            }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { request in
                let (events, continuation) = AsyncStream.makeStream(of: SearchEvent.self)
                requests.append(request)
                searches.append(continuation)
                return events
            })
        main = MainWindows(arguments: ["CleanerFiles", "-leftFolder", "/"], services: services, tags: ["Red"]) {
            opened.append($0.path)
        }.window(UUID())
        content = ContentSplitViewController(window: main, chrome: chrome)
        window = OffscreenWindow(showing: content, size: NSSize(width: 1001, height: 601))
        window.update()
        try await shows(["a", "c"])
        // So that there is a folder to go back to.
        tab.navigate(to: Location(fileSystem: .local, path: a))
        try await showsA()
    }

    func close() {
        window.close()
    }

    func shows(_ names: [String], at location: SourceLocation = #_sourceLocation) async throws {
        try await eventually({ folder.summary.state == .content && shown == names }, at: location)
        await settle()
    }

    /// The folder's own rows.
    func showsA(at location: SourceLocation = #_sourceLocation) async throws {
        try await eventually({ !folder.summary.isSearch }, at: location)
        try await shows(["b", "d", "x", "y"], at: location)
    }

    func settle() async {
        await updated()
        window.update()
    }

    /// The continuation of the search with this number, from 1.
    func search(_ number: Int) async throws -> AsyncStream<SearchEvent>.Continuation {
        try await eventually { searches.values.count >= number }
        return searches.values[number - 1]
    }

    func press(_ key: TestKey) async {
        window.sendEvent(key.event(in: window))
        await settle()
    }

    /// Files of 1 byte at these paths.
    func found(_ paths: [String]) throws -> SearchEvent {
        .found(
            try paths.map { text in
                let path = try VFSPath(components: text.split(separator: "/").map { name(String($0)) })
                return FoundItem(
                    path: path,
                    entry: Entry(
                        name: try #require(path.components.last), kind: .file, size: 1, isHidden: false,
                        backendSpecific: [:]))
            })
    }
}

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SearchJourney {
    @Test(
        "Results show as a list in place of icons and columns, which come back",
        arguments: [ViewMode.icons, .columns])
    func otherViews(mode: ViewMode) async throws {
        let journey = try await Journey()
        defer { journey.close() }
        journey.tab.viewMode = mode
        try await eventually { !(journey.controller.fileViewController is ListViewController) }

        journey.tab.search(for: "s")
        try await eventually { journey.controller.fileViewController is ListViewController }
        let search = try await journey.search(1)
        search.yield(try journey.found(["a/b/same", "a/d/same"]))
        search.finish()
        try await journey.shows(["same", "same"])
        #expect(journey.table.tableColumns.map(\.identifier.rawValue).contains("path"))

        journey.model.perform(.cancel)
        try await eventually { !(journey.controller.fileViewController is ListViewController) }
        #expect(journey.tab.viewMode == mode)
    }

    @Test("Results lead to their real folders, and Esc goes back one step at a time")
    func searchFilterEscape() async throws {
        let journey = try await Journey()
        defer { journey.close() }
        journey.tab.selection = Selection(names: [name("x")])
        await journey.settle()

        journey.tab.search(for: "s")
        let search = try await journey.search(1)
        search.yield(try journey.found(["a/b/same", "a/d/same", "a/b/others"]))
        search.finish()
        try await journey.shows(["others", "same", "same"])
        #expect(journey.tab.selection.names.isEmpty)

        journey.window.makeFirstResponder(journey.table)
        journey.model.perform(.selectAll)
        await journey.settle()
        let all = ["/a/b/others", "/a/b/same", "/a/d/same"]
        #expect(journey.table.selectedRowIndexes == [0, 1, 2])
        #expect(journey.selected == all)
        try await eventually { journey.status.hasPrefix("3 items, 3 selected") }
        let preview = PreviewList(of: journey.tab)
        #expect((0..<3).compactMap { preview.url(at: $0)?.path }.sorted() == all)
        journey.model.perform(.open)
        try await eventually { journey.opened.values.count == 3 }
        #expect(journey.opened.values.sorted() == all)

        journey.model.perform(.filterInPane)
        let editor = try #require(journey.controller.filterBar.field.currentEditor() as? NSTextView)
        editor.insertText("oth", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await journey.shows(["others"])
        try await eventually { journey.status.hasPrefix("1 ") }
        await journey.press(.down)
        #expect(journey.window.firstResponder === journey.table)

        // The filter.
        await journey.press(.escape)
        #expect(journey.tab.filter == nil)
        #expect(journey.controller.filterBar.isHidden)
        #expect(journey.tab.search?.text == "s")
        try await journey.shows(["others", "same", "same"])

        // The search.
        await journey.press(.escape)
        #expect(journey.tab.search == nil)
        try await journey.showsA()
        #expect(journey.selected == ["/a/x"])
        #expect(journey.table.selectedRowIndexes == [2])

        // Nothing: nothing is loading, and it does not go back a folder.
        let (folder, history, visit) = (journey.tab.location, journey.tab.history, journey.tab.visit)
        #expect(!history.back.isEmpty)
        #expect(!journey.model.state(of: .cancel).isEnabled)
        await journey.press(.escape)
        #expect(journey.tab.location == folder)
        #expect(journey.tab.history == history)
        #expect(journey.tab.visit == visit)
        #expect(journey.selected == ["/a/x"])
        #expect(journey.searches.values.count == 1)
    }

    @Test("A second search while the first still delivers shows only its own results")
    func secondSearch() async throws {
        let journey = try await Journey()
        defer { journey.close() }
        journey.tab.search(for: "o")
        let first = try await journey.search(1)
        first.yield(try journey.found(["a/b/one"]))
        try await eventually { journey.shown == ["one"] }

        journey.tab.search(for: "w")
        let second = try await journey.search(2)
        first.yield(try journey.found(["a/b/late"]))
        first.yield(.note(.incomplete))
        second.yield(try journey.found(["a/d/two"]))
        second.finish()
        try await journey.shows(["two"])
        first.finish()
        await journey.settle()
        #expect(journey.shown == ["two"])
        #expect(journey.tab.search?.note == nil)
    }

    @Test("Choosing a tag and then a folder in the sidebar shows the folder alone")
    func tagThenFolder() async throws {
        let journey = try await Journey()
        defer { journey.close() }
        try await eventually { journey.main.sidebar.sections[1].items.count == 1 }
        let volume = journey.main.sidebar.sections[1].items[0].id

        await journey.main.open(.tag(0))
        let search = try await journey.search(1)
        #expect(journey.requests.values == [SearchRequest(.tag("Red"), includesHidden: false)])
        search.yield(try journey.found(["c/tagged"]))
        // While the search is still delivering.
        try await eventually { journey.shown == ["tagged"] }

        await journey.main.open(volume)
        search.yield(try journey.found(["c/late"]))
        search.finish()
        try await journey.shows(["z"])
        #expect(journey.tab.search == nil)
        #expect(!journey.folder.summary.isSearch)
        #expect(journey.tab.location.path.typed == "/c")
        #expect(!journey.tab.shownColumns.contains { $0.field == .path })
    }

    @Test("A search goes on while another tab shows, and ends when its tab is closed")
    func tabs() async throws {
        let journey = try await Journey()
        defer { journey.close() }
        journey.tab.search(for: "o")
        let search = try await journey.search(1)
        search.yield(try journey.found(["a/b/one"]))
        try await eventually { journey.shown == ["one"] }

        journey.model.perform(.newTab)
        try await journey.showsA()
        search.yield(try journey.found(["a/d/two"]))
        await journey.settle()
        #expect(journey.shown == ["b", "d", "x", "y"])

        journey.model.pane(.first).selectTab(at: 0)
        try await eventually { journey.folder.summary.isSearch && journey.shown == ["one", "two"] }
        #expect(journey.searches.values.count == 1)

        journey.model.perform(.closeTab)
        try await journey.showsA()
        let late = try journey.found(["a/b/late"])
        try await eventually {
            if case .terminated = search.yield(late) { true } else { false }
        }
        await journey.settle()
        #expect(journey.shown == ["b", "d", "x", "y"])
        #expect(journey.tab.search == nil)
    }
}
