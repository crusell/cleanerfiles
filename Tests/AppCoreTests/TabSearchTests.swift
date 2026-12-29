import EngineProtocol
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

// MARK: - A search that does what the test says

final class FakeSearch: Sendable {
    /// One search. Like a call that blocks, it delivers what comes next also after it was cancelled.
    final class Run: Sendable {
        let request: SearchRequest
        private let source = AsyncStream.makeStream(of: SearchEvent.self)
        private let cancellations = Recorder<Void>()

        init(_ request: SearchRequest) { self.request = request }

        var isCancelled: Bool { !cancellations.values.isEmpty }

        func send(_ event: SearchEvent) { source.continuation.yield(event) }
        func finish() { source.continuation.finish() }

        fileprivate var events: AsyncStream<SearchEvent> {
            AsyncStream { [stream = source.stream] in
                await Task {
                    for await event in stream { return event }
                    return nil
                }.value
            } onCancel: { [cancellations] in
                cancellations.append(())
            }
        }
    }

    let runs = Recorder<Run>()

    func events(for request: SearchRequest) -> AsyncStream<SearchEvent> {
        let run = Run(request)
        runs.append(run)
        return run.events
    }

    /// The search with this number, from 1, once there is one.
    func run(_ number: Int) async throws -> Run {
        try await waitUntil { [runs] in runs.values.count >= number }
        return runs.values[number - 1]
    }
}

private func vfsPath(_ text: String) throws -> VFSPath {
    try VFSPath(components: text.split(separator: "/").map { name(String($0)) })
}

/// Files of 1 byte at these paths, and folders where a path ends in a slash.
func found(_ paths: String...) throws -> SearchEvent {
    .found(
        try paths.map { text in
            let path = try vfsPath(text)
            let isFolder = text.hasSuffix("/")
            return FoundItem(
                path: path,
                entry: Entry(
                    name: try #require(path.components.last), kind: isFolder ? .directory : .file,
                    size: isFolder ? nil : 1, isHidden: false, backendSpecific: [:]))
        })
}

/// A window whose first pane is followed and shows /a, already listed. The tree is /a with x (1 byte), y (2 bytes),
/// Résumé, .hidden and the folder b, /c with v and w, and /home. Every listing runs by itself; every search waits for the test.
@MainActor struct SearchPane {
    let files: ListingFileSystem
    let search = FakeSearch()
    let clock = ManualClock()
    let watched = Recorder<VFSPath>()
    let volumes = AsyncStream.makeStream(of: [VFSPath: MountedVolume].self)
    let services: FolderServices
    let window: WindowModel
    let folder: PaneFolder

    var tab: TabModel { folder.tab }
    var shown: [String] { tab.listing.rows.names }

    init() async throws {
        let base = InMemoryFileSystem(id: .local)
        for folder in ["/a", "/a/b", "/c", "/home"] { try await base.createDirectory(vfsPath(folder)) }
        for (file, size) in [("/a/x", 1), ("/a/y", 2), ("/a/Résumé", 4), ("/a/.hidden", 8), ("/c/v", 16), ("/c/w", 32)]
        {
            try await base.writeFile(vfsPath(file), Data(count: size))
        }
        files = ListingFileSystem(base)
        for list in 1...20 { files.release(3, ofList: list) }
        services = FolderServices(
            fileSystem: { [files] in $0 == .local ? files : nil },
            watch: { [watched] path in
                watched.append(path)
                return FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged }
            },
            volumes: { [volumes] in volumes.stream }, isPrivacyDenial: { _ in false }, homeFolder: try vfsPath("/home"),
            search: { [search] in search.events(for: $0) })
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("a"))), homeFolder: services.homeFolder)
        folder = PaneFolder(window: window, side: .first, services: services, clock: clock)
        try await summary { $0.state == .content }
    }

    @discardableResult
    func summary(where isMet: (PaneSummary) -> Bool) async throws -> PaneSummary {
        try await observed({ [folder] in folder.summary }, where: isMet)
    }

    /// The results of a search for `text`, complete.
    @discardableResult
    func shows(_ event: SearchEvent, for text: String = "e") async throws -> FakeSearch.Run {
        let count = search.runs.values.count
        tab.search(for: text)
        let run = try await search.run(count + 1)
        run.send(event)
        run.finish()
        try await summary { $0.isSearch && $0.state == .content }
        return run
    }

    func showsFolder() async throws {
        try await summary { !$0.isSearch && $0.state == .content && $0.itemCount == 4 }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_TabSearch {
    /// Lets everything run that waits for the main actor now.
    private func mainActorTurns() async {
        for _ in 0..<20 { await Task {}.value }
    }

    // MARK: - Results

    @Test("Results take the place of the rows while the search goes on, and two items of one name both show")
    func results() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        #expect(pane.shown.isEmpty, "The rows of the folder are gone at once")
        let run = try await pane.search.run(1)
        #expect(run.request == SearchRequest(.name("e", below: try path("a")), includesHidden: false))
        run.send(try found("/a/readme", "/a/b/readme"))
        try await pane.summary { $0.state == .loadingMore(count: 2) }
        #expect(pane.shown == ["readme", "readme"])
        run.send(try found("/a/b/other"))
        run.finish()
        let summary = try await pane.summary { $0.state == .content }
        #expect(summary.itemCount == 3)
        #expect(summary.isSearch)
        #expect(
            Set(pane.tab.listing.entries.compactMap(pane.tab.path).map(\.typed)) == [
                "/a/readme", "/a/b/readme", "/a/b/other",
            ])
        #expect(pane.files.listCount == 1)
    }

    @Test("A search that finds nothing gives No results")
    func nothing() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        try await pane.search.run(1).finish()
        #expect(try await pane.summary { $0.state == .noResults }.isSearch)
    }

    @Test("A tag shows its items as a flat list with a Path column")
    func tag() async throws {
        let pane = try await SearchPane()
        #expect(pane.tab.shownColumns == ColumnSpec.defaults)
        pane.tab.showItems(taggedWith: "Red")
        let run = try await pane.search.run(1)
        #expect(run.request == SearchRequest(.tag("Red"), includesHidden: false))
        run.send(try found("/c/one", "/home/two"))
        run.finish()
        try await pane.summary { $0.state == .content && $0.itemCount == 2 }
        #expect(pane.tab.shownColumns.map(\.field) == [.name, .path, .modified, .size, .kind])
        #expect(pane.tab.search?.text == nil)
        pane.tab.setSearchScope(.thisFolder)
        #expect(pane.tab.search?.scope == .subfolders, "A tag has no scope")

        pane.tab.search(for: "e")
        #expect(pane.tab.search?.subject == .name("e"))
    }

    @Test("The width of the Path column lasts as long as the search, and the column is never stored")
    func pathColumn() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        pane.tab.shownColumns = [ColumnSpec(.path, width: 300), ColumnSpec(.name, width: 200), ColumnSpec(.size)]
        #expect(pane.tab.columns == [ColumnSpec(.name, width: 200), ColumnSpec(.size)])
        pane.tab.search(for: "ex")
        let shown = [ColumnSpec(.name, width: 200), ColumnSpec(.path, width: 300), ColumnSpec(.size)]
        #expect(pane.tab.shownColumns == shown)
        #expect(WindowSnapshot(pane.window).first.tabs[0].columns == pane.tab.columns)

        pane.tab.endSearch()
        #expect(pane.tab.shownColumns == pane.tab.columns)
        pane.tab.search(for: "e")
        #expect(pane.tab.shownColumns[1] == ColumnSpec(.path))
    }

    // MARK: - Icons and columns

    @Test(
        "Results are a list whatever the view mode is, and the commands say so",
        arguments: [ViewMode.icons, .columns])
    func viewMode(mode: ViewMode) async throws {
        let pane = try await SearchPane()
        pane.window.perform(.setViewMode(mode))
        try await pane.shows(try found("/a/b/readme"))
        #expect(pane.tab.shownViewMode == .list)
        #expect(pane.window.state(of: .setViewMode(.list)).isChecked)
        #expect(pane.window.state(of: .setViewMode(mode)) == .disabled(.resultsAreAList))
        #expect(WindowSnapshot(pane.window).first.tabs[0].viewMode == mode)

        pane.tab.endSearch()
        #expect(pane.tab.shownViewMode == mode)
        #expect(pane.window.state(of: .setViewMode(mode)) == CommandState(isChecked: true))
    }

    @Test("The columns go while results show, and come back with their selection and their rows")
    func columns() async throws {
        let pane = try await SearchPane()
        pane.tab.viewMode = .columns
        pane.tab.selection.select(name("b"))
        #expect(pane.tab.folderColumns.map(\.location.path.typed) == ["/", "/a", "/a/b"])
        try await pane.shows(try found("/c/deep/folder/"))
        #expect(pane.tab.folderColumns.isEmpty)
        #expect(pane.tab.selection.names.isEmpty)

        pane.tab.cancel()
        try await pane.showsFolder()
        #expect(pane.tab.folderColumns.map(\.location.path.typed) == ["/", "/a", "/a/b"])
        #expect(pane.tab.folderColumns[1].listing === pane.tab.listing)

        try await pane.shows(try found("/c/deep/folder/"))
        pane.window.perform(.selectAll)
        pane.window.perform(.open)
        #expect(pane.tab.search == nil)
        #expect(pane.tab.folderColumns.map(\.location.path.typed) == ["/", "/c", "/c/deep", "/c/deep/folder"])
        #expect(pane.tab.listing.rows.names.isEmpty, "Not the results")
    }

    // MARK: - The real folder of a result

    @Test("Open enters a folder where it is, and Back returns to the folder without the results")
    func openFolder() async throws {
        let pane = try await SearchPane()
        pane.tab.selection.select(name("x"))
        try await pane.shows(try found("/c/deep/folder/"))
        pane.window.perform(.selectAll)
        pane.window.perform(.open)
        #expect(pane.tab.location == (try location("c", "deep", "folder")))
        #expect(pane.tab.search == nil)
        #expect(
            pane.tab.history.back == [
                HistoryEntry(location: try location("a"), selection: .init(names: [name("x")], anchor: name("x")))
            ])

        pane.window.perform(.back)
        #expect(pane.tab.selection.names == [name("x")])
        try await pane.showsFolder()
    }

    @Test("Open gives a file to its app, and Quick Look shows it, from the folder that it is in")
    func openFile() async throws {
        let pane = try await SearchPane()
        let opened = Recorder<String>()
        let windows = MainWindows(arguments: [], services: pane.services) { opened.append($0.path) }
        let window = windows.window(UUID())
        let tab = window.folders.first.tab
        try await observed({ window.folders.first.summary.state }, where: { $0 == .emptyFolder })
        tab.search(for: "e")
        let run = try await pane.search.run(1)
        run.send(try found("/a/b/same", "/c/same"))
        run.finish()
        try await observed({ window.folders.first.summary }, where: { $0.state == .content && $0.itemCount == 2 })

        window.model.perform(.selectAll)
        let preview = PreviewList(of: tab)
        #expect(Set((0..<preview.count).compactMap { preview.url(at: $0)?.path }) == ["/a/b/same", "/c/same"])
        window.model.perform(.open)
        // The paths are those of the moment of the command.
        tab.navigate(to: try location("a"))
        try await waitUntil { opened.values.count == 2 }
        #expect(Set(opened.values) == ["/a/b/same", "/c/same"])
        #expect(preview.url(at: 0) != nil, "The preview does not depend on the tab")
    }

    @Test("A name in a folder is never taken for the path of a result")
    func slashInName() async throws {
        let pane = try await SearchPane()
        let entry = Entry(name: name("/c/w"), kind: .file, isHidden: false, backendSpecific: [:])
        #expect(pane.tab.path(of: entry) == nil)
        #expect(pane.tab.path(of: pane.tab.listing.entries[0])?.parent == (try path("a")))
    }

    @Test("A tab on a server shows no results of this Mac")
    func server() async throws {
        let pane = try await SearchPane()
        pane.tab.navigate(to: Location(fileSystem: .connection(.init()), path: .root))
        pane.tab.search(for: "e")
        #expect(pane.tab.search == nil)
        pane.tab.showItems(taggedWith: "Red")
        #expect(pane.tab.search == nil)
        await mainActorTurns()
        #expect(pane.search.runs.values.isEmpty)
    }

    // MARK: - The end of a search

    @Test("A navigation, Esc and an empty text end a search and what runs for it", arguments: ["go", "esc", " "])
    func end(by way: String) async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        let run = try await pane.search.run(1)
        run.send(try found("/a/b/readme"))
        try await pane.summary { $0.itemCount == 1 && $0.isSearch }
        #expect(!run.isCancelled)
        switch way {
        case "go": pane.tab.navigate(to: try location("a"))
        case "esc": pane.window.perform(.cancel)
        default: pane.tab.search(for: way)
        }
        #expect(pane.tab.search == nil)
        try await waitUntil { run.isCancelled }
        try await pane.showsFolder()
        #expect(pane.files.listCount == 2)
        #expect(pane.tab.history.back.count == (way == "go" ? 1 : 0))
    }

    @Test("Closing the tab stops its search")
    func closedTab() async throws {
        let pane = try await SearchPane()
        pane.window.perform(.newTab)
        try await pane.showsFolder()
        pane.tab.search(for: "e")
        let run = try await pane.search.run(1)
        pane.window.perform(.closeTab)
        try await waitUntil { run.isCancelled }
        try await pane.showsFolder()
    }

    @Test("The selection and the scroll position of the folder return, whatever was searched for meanwhile")
    func selectionReturns() async throws {
        let pane = try await SearchPane()
        let folder = HistoryEntry(
            location: try location("a"), scrollAnchor: name("y"),
            selection: Selection(names: [name("x")], anchor: name("x")))
        pane.tab.selection = folder.selection
        pane.tab.scrollAnchor = folder.scrollAnchor
        for text in ["e", "ex"] {
            try await pane.shows(try found("/a/b/example"), for: text)
            #expect(pane.tab.selection == Selection())
            #expect(pane.tab.scrollAnchor == nil)
            pane.window.perform(.selectAll)
            pane.tab.scrollAnchor = pane.tab.listing.rows.orderedNames.first
            #expect(pane.tab.selection.names.count == 1)
            #expect(pane.tab.current == folder)
            #expect(WindowSnapshot(pane.window).first.tabs[0].current == folder, "No name of a result is stored")
        }
        pane.tab.endSearch()
        #expect(pane.tab.selection == folder.selection)
        #expect(pane.tab.scrollAnchor == folder.scrollAnchor)
        try await pane.showsFolder()

        try await pane.shows(try found("/a/b/example"))
        pane.tab.folderMoved(to: try path("c"))
        #expect(pane.tab.search == nil)
        #expect(pane.tab.selection == folder.selection)
        #expect(pane.tab.scrollAnchor == folder.scrollAnchor)
    }

    @Test(
        "Going to the folder that the tab has ends its search and leaves the history alone",
        arguments: [false, true])
    func sameFolder(inOtherPane: Bool) async throws {
        let pane = try await SearchPane()
        let tab = inOtherPane ? pane.window.panes.second.currentTab : pane.tab
        tab.search(for: "e")
        pane.window.perform(inOtherPane ? .sameFolderInOtherPane : .go(try location("a")))
        #expect(tab.search == nil)
        #expect(tab.history.back.isEmpty)

        let visit = tab.visit
        pane.window.perform(inOtherPane ? .sameFolderInOtherPane : .go(try location("a")))
        #expect(tab.visit == visit, "Without a search nothing happens")
    }

    @Test("Home ends a search in the home folder")
    func homeAgain() async throws {
        let pane = try await SearchPane()
        pane.window.perform(.home)
        pane.tab.search(for: "e")
        pane.window.perform(.home)
        #expect(pane.tab.search == nil)
        #expect(pane.tab.history.back.count == 1)
    }

    // MARK: - What comes too late

    @Test("Nothing of an earlier search shows in the next one", arguments: [true, false])
    func lateEvent(isNote: Bool) async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "one")
        let first = try await pane.search.run(1)
        first.send(try found("/a/one"))
        try await pane.summary { $0.itemCount == 1 && $0.isSearch }

        pane.tab.search(for: "two")
        let second = try await pane.search.run(2)
        #expect(first.isCancelled)
        first.send(isNote ? .note(.incomplete) : try found("/a/late one"))
        second.send(try found("/a/two"))
        try await pane.summary { $0.itemCount == 1 && $0.isSearch }
        try await Task.sleep(for: .milliseconds(50))
        await mainActorTurns()
        #expect(pane.tab.search?.note == nil)
        second.finish()
        try await pane.summary { $0.state == .content }
        #expect(pane.shown == ["two"])
        #expect(pane.tab.search?.note == nil)
    }

    /// The end of the engine interrupts every listing, and its return starts it again.
    @Test("A note of an earlier run of the same search does not show")
    func lateNoteOfRun() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        let first = try await pane.search.run(1)
        first.send(try found("/a/one"))
        try await pane.summary { $0.itemCount == 1 && $0.isSearch }
        pane.tab.listing.connectionStateChanged(.disconnected(.engineRestarted))
        pane.tab.listing.connectionStateChanged(.connected)
        let second = try await pane.search.run(2)
        first.send(.note(.incomplete))
        try await Task.sleep(for: .milliseconds(50))
        await mainActorTurns()
        #expect(pane.tab.search?.note == nil)
        second.send(.note(.tooMany(shown: 3)))
        second.finish()
        try await observed({ [tab = pane.tab] in tab.search?.note }, where: { $0 == .tooMany(shown: 3) })
    }

    @Test("A search that starts before the folder's capabilities have come still gets them")
    func capabilities() async throws {
        let pane = try await SearchPane()
        pane.tab.navigate(to: try location("c"))
        pane.tab.search(for: "e")
        #expect(pane.tab.capabilities == nil)
        _ = try await pane.search.run(1)
        try await observed({ [tab = pane.tab] in tab.capabilities }, where: { $0 == .inMemoryDefault })

        pane.tab.endSearch()
        #expect(pane.tab.capabilities == .inMemoryDefault, "It is the same folder")
        #expect(pane.files.listCount == 1)
    }

    // MARK: - Scopes

    @Test("This Folder filters the folder, without a search or another listing for each text")
    func scopes() async throws {
        let pane = try await SearchPane()
        try await pane.shows(try found("/a/b/x"), for: "x")
        pane.tab.filter = "typed for the results"
        pane.tab.setSearchScope(.thisFolder)
        #expect(pane.tab.filter == "x")
        #expect(pane.tab.search?.showsResults == false)
        #expect(pane.tab.shownColumns == pane.tab.columns)
        try await pane.summary { !$0.isSearch && $0.state == .content && $0.itemCount == 1 }
        #expect(pane.files.listCount == 2)

        pane.tab.selection.select(name("x"))
        try await pane.summary { $0.selectedCount == 1 }
        pane.tab.search(for: "Y")
        #expect(pane.tab.search?.scope == .thisFolder)
        #expect(pane.tab.filter == "Y")
        #expect(pane.tab.selection.names == [name("x")])
        try await observed({ [folder = pane.folder] in folder.summary.selectedCount }, where: { $0 == 0 })
        #expect(pane.shown == ["y"])
        #expect(pane.files.listCount == 2)
        #expect(pane.search.runs.values.count == 1)

        pane.tab.setSearchScope(.subfolders)
        #expect(pane.tab.filter == nil)
        #expect(try await pane.search.run(2).request.subject == .name("Y", below: try path("a")))
        pane.tab.filter = "typed for the results"
        pane.tab.search(for: "Z")
        #expect(pane.tab.filter == nil)
        pane.tab.filter = "typed for the results"
        pane.tab.endSearch()
        #expect(pane.tab.filter == nil)
        #expect(pane.tab.selection.names == [name("x")])
        try await pane.showsFolder()
    }

    @Test("Without a search its end leaves the filter alone, and the same text does not search again")
    func noChange() async throws {
        let pane = try await SearchPane()
        pane.tab.filter = "x"
        pane.tab.search(for: "")
        #expect(pane.tab.filter == "x")
        try await pane.shows(try found("/a/b/readme"))
        let visit = pane.tab.visit
        pane.tab.search(for: "e")
        #expect(pane.tab.visit == visit)
    }

    // MARK: - Runs

    @Test("The note reaches the tab, and Reload searches again without it")
    func notes() async throws {
        let pane = try await SearchPane()
        pane.tab.search(for: "e")
        let run = try await pane.search.run(1)
        run.send(try found("/a/one"))
        run.send(.note(.tooMany(shown: 1)))
        run.finish()
        try await pane.summary { $0.isSearch && $0.state == .content }
        #expect(pane.tab.search?.note == .tooMany(shown: 1))

        pane.window.perform(.reload)
        let second = try await pane.search.run(2)
        #expect(pane.tab.search?.note == nil)
        #expect(pane.shown == ["one"], "The rows stay until the new ones are complete")
        second.send(try found("/a/two"))
        second.finish()
        try await pane.summary { $0.state == .content }
        #expect(pane.shown == ["two"])
    }

    @Test("Show Hidden Files searches again, in every tab that shows results")
    func hiddenFiles() async throws {
        let pane = try await SearchPane()
        try await pane.shows(try found("/a/one"))
        pane.window.perform(.showHiddenFiles)
        let second = try await pane.search.run(2)
        #expect(second.request.includesHidden)
        second.finish()
        try await pane.summary { $0.state == .noResults }
        pane.tab.endSearch()
        try await pane.summary { !$0.isSearch && $0.state == .content && $0.itemCount == 5 }
        pane.window.perform(.showHiddenFiles)
        try await pane.showsFolder()
        #expect(pane.search.runs.values.count == 2)
    }

    @Test("Results have no watcher and no refresh, keep their rows in the background, and are no recent folder")
    func noRefresh() async throws {
        let pane = try await SearchPane()
        try await observed({ [tab = pane.tab] in tab.capabilities != nil }, where: { $0 })
        #expect(pane.folder.watchedFolder == (try path("a")))
        pane.tab.navigate(to: try location("c"))
        pane.tab.search(for: "e")
        let run = try await pane.search.run(1)
        run.send(try found("/a/one"))
        run.finish()
        try await pane.summary { $0.isSearch && $0.state == .content }
        #expect(pane.folder.watchedFolder == nil)
        #expect(pane.watched.values == [try path("a")])
        #expect(pane.window.recentFolders.locations == [try location("a")])
        #expect(pane.tab.bookmark == nil)

        pane.clock.advance(by: .seconds(60))
        pane.folder.windowBecameKey()
        pane.folder.isAppActive = false
        pane.folder.isAppActive = true
        pane.window.perform(.switchPane)
        await mainActorTurns()
        pane.clock.advance(by: .seconds(60))
        pane.window.perform(.switchPane)
        await mainActorTurns()
        pane.window.pane(.first).addTab(TabModel(location: try location("a")))
        try await pane.showsFolder()
        pane.window.pane(.first).selectTab(at: 0)
        try await pane.summary { $0.isSearch && $0.state == .content && $0.itemCount == 1 }
        await mainActorTurns()
        #expect(pane.search.runs.values.count == 1)
        #expect(pane.shown == ["one"])
    }

    @Test("A volume that vanishes takes the pane home also from results")
    func vanishedVolume() async throws {
        let pane = try await SearchPane()
        let volume = MountedVolume(name: "Disk")
        pane.volumes.continuation.yield([.root: MountedVolume(name: "Mac"), try path("a"): volume])
        try await observed({ [folder = pane.folder] in folder.volumeNames.count }, where: { $0 == 2 })
        try await pane.shows(try found("/a/one"))
        pane.volumes.continuation.yield([.root: MountedVolume(name: "Mac")])
        try await observed({ [folder = pane.folder] in folder.tab.location.path.typed }, where: { $0 == "/home" })
        #expect(pane.tab.search == nil)
        #expect(try await pane.summary { $0.note != nil }.note == .volumeGone(name: "Disk"))
    }
}
