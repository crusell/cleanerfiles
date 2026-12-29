import Foundation
import InMemoryFS
import LocalFS
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Sends no change by itself.
private final class Watches: Sendable {
    let started = Recorder<(folder: VFSPath, changes: AsyncStream<DirectoryChange>.Continuation)>()

    func change(_ folder: VFSPath, _ change: DirectoryChange = .changed) {
        let watch = started.values.last { $0.folder == folder }
        watch?.changes.yield(change)
        if change == .rootChanged { watch?.changes.finish() }
    }
}

/// A window whose first pane shows /a/b in columns. /a has the folders b and c and the file x, and /a/b has the folder d
/// and the file y.
@MainActor private final class Columns {
    let files = InMemoryFileSystem(id: .local)
    let watches = Watches()
    let tab: TabModel
    let window: WindowModel
    let folder: PaneFolder

    init() async throws {
        for folder in [["a"], ["a", "b"], ["a", "c"], ["a", "b", "d"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["a", "x"], ["a", "b", "y"], ["a", "c", "z"]] {
            try await files.writeFile(VFSPath(components: file.map(name)), Data())
        }
        tab = TabModel(location: try location("a", "b"))
        tab.viewMode = .columns
        window = WindowModel(first: PaneModel(tab: tab), second: PaneModel(tab: TabModel(location: try location())))
        let services = testServices(
            files,
            watch: { [watches] folder in
                let (stream, continuation) = AsyncStream.makeStream(of: DirectoryChange.self)
                watches.started.append((folder, continuation))
                return FolderWatch(changes: stream, polls: false) { .unchanged }
            })
        folder = PaneFolder(window: window, side: .first, services: services)
    }

    var paths: [String] { tab.folderColumns.map(\.location.path.typed) }

    func rows(_ column: Int) -> [String] { tab.folderColumns[column].listing.rows.names }

    func select(_ text: String) { tab.selection.select(name(text)) }

    /// The time limit of the suite ends it.
    func wait(until condition: () -> Bool) async {
        while !condition(), !Task.isCancelled { try? await Task.sleep(for: .milliseconds(1)) }
    }

    func waitUntilLoaded() async {
        await wait { tab.folderColumns.allSatisfy { $0.listing.state == .loaded && !$0.listing.isRefreshing } }
    }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_FolderColumns {
    @Test("There is a column for every folder from the root to that of the tab, each with its own listing")
    func ancestors() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        #expect(columns.paths == ["/", "/a", "/a/b"])
        #expect((0..<3).map(columns.rows) == [["a"], ["b", "c", "x"], ["d", "y"]])
        #expect(columns.tab.folderColumns.map(\.isActive) == [false, false, true])
        #expect(columns.tab.folderColumns.map(\.selection.names) == [[name("a")], [name("b")], []])
        #expect(columns.tab.folderColumns[2].listing === columns.tab.listing)
    }

    @Test("The selected folder has a column, and a file or several items have none")
    func selection() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        columns.select("d")
        #expect(columns.paths == ["/", "/a", "/a/b", "/a/b/d"])
        await columns.waitUntilLoaded()
        #expect(columns.tab.selectedFile == nil)
        let last = columns.tab.folderColumns[3].listing
        columns.select("y")
        #expect(columns.paths == ["/", "/a", "/a/b"])
        #expect(columns.tab.selectedFile?.name == name("y"))
        #expect(last.state == .idle)
        columns.tab.selection = Selection(names: [name("d"), name("y")])
        #expect(columns.paths == ["/", "/a", "/a/b"])
        #expect(columns.tab.selectedFile == nil)
    }

    @Test("A folder that is selected before it has been read gets its column when it has")
    func selectionBeforeRows() async throws {
        let columns = try await Columns()
        columns.select("d")
        #expect(columns.paths == ["/", "/a", "/a/b"])
        await columns.wait { columns.paths.count == 4 }
    }

    @Test("Moving between columns keeps the listings, and Back returns")
    func moving() async throws {
        let columns = try await Columns()
        let tab = columns.tab
        await columns.waitUntilLoaded()
        let listings = tab.folderColumns.map { ObjectIdentifier($0.listing) }

        tab.goToEnclosingFolder()
        #expect(try tab.location == location("a"))
        #expect(columns.paths == ["/", "/a", "/a/b"])
        #expect(tab.folderColumns.map { ObjectIdentifier($0.listing) } == listings)
        #expect(tab.listing === tab.folderColumns[1].listing)
        #expect(columns.rows(1) == ["b", "c", "x"], "Without another reading")

        #expect(tab.enterNextColumn())
        #expect(try tab.location == location("a", "b"))
        #expect(tab.selection.names == [name("d")])
        #expect(columns.paths == ["/", "/a", "/a/b", "/a/b/d"])
        #expect(tab.folderColumns.prefix(3).map { ObjectIdentifier($0.listing) } == listings)

        columns.select("y")
        #expect(!tab.enterNextColumn())
        tab.enter(tab.folderColumns[0])
        #expect(try tab.location == location())
        #expect(columns.paths == ["/", "/a"])
        tab.goBack()
        #expect(try tab.location == location("a", "b"))
        #expect(tab.selection.names == [name("y")])
    }

    @Test("Another view mode keeps the listing of the tab and ends the others")
    func otherViewMode() async throws {
        let columns = try await Columns()
        let tab = columns.tab
        await columns.waitUntilLoaded()
        let listings = tab.folderColumns.map(\.listing)
        tab.viewMode = .list
        #expect(tab.folderColumns.isEmpty)
        #expect(tab.listing === listings[2])
        #expect(listings.map(\.state) == [.idle, .idle, .loaded])
        tab.viewMode = .columns
        #expect(tab.listing === listings[2])
        await columns.waitUntilLoaded()
        #expect((0..<3).map(columns.rows) == [["a"], ["b", "c", "x"], ["d", "y"]])
    }

    @Test("A folder that the selection only passes is not read")
    func passing() async throws {
        let columns = try await Columns()
        columns.tab.goToEnclosingFolder()
        await columns.waitUntilLoaded()
        columns.select("c")
        let passed = columns.tab.folderColumns[2]
        try await Task.sleep(for: .milliseconds(5))
        columns.select("b")
        await columns.waitUntilLoaded()
        #expect(passed.listing.state == .idle)
        #expect(try !columns.watches.started.values.contains { try $0.folder == location("a", "c").path })
    }

    @Test("A folder that cannot be read leaves the others as they are")
    func oneFails() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        let path = try location("a", "b", "d").path
        try await columns.files.remove(path)
        columns.select("d")
        await columns.wait { columns.tab.folderColumns.last?.listing.state == .error(.notFound(path)) }
        #expect(columns.tab.folderColumns.prefix(3).allSatisfy { $0.listing.state == .loaded })
        #expect(columns.tab.listing.state == .loaded)
    }

    @Test("The order, hidden files and Reload are for every column, and the filter for that of the tab")
    func arrangement() async throws {
        let columns = try await Columns()
        try await columns.files.writeFile(location("a", ".hidden").path, Data())
        await columns.waitUntilLoaded()
        columns.tab.sort.ascending = false
        columns.window.showsHiddenFiles = true
        columns.tab.filter = "y"
        columns.window.perform(.reload)
        await columns.wait { columns.rows(1).contains(".hidden") && columns.rows(2) == ["y"] }
        #expect(columns.rows(1) == ["c", "b", "x", ".hidden"])
        columns.tab.filter = nil
        await columns.wait { columns.rows(2) == ["d", "y"] }
        columns.select("d")
        #expect(columns.tab.folderColumns[3].listing.arrangement == columns.tab.listing.arrangement)
    }

    @Test("A change in any of the folders is read, also in one that is not the folder of the tab")
    func changes() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        try await columns.files.writeFile(location("a", "new").path, Data())
        columns.watches.change(try location("a").path)
        await columns.wait { columns.rows(1) == ["b", "c", "new", "x"] }
    }

    @Test("A folder that is replaced by another at the same path is read and watched again")
    func replaced() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        columns.select("d")
        await columns.waitUntilLoaded()
        let path = try location("a", "b", "d").path
        for file in ["one", "two"] {
            try await columns.files.writeFile(path.appending(file), Data())
            columns.watches.change(path, file == "one" ? .rootChanged : .changed)
            await columns.wait { columns.rows(3).last == file }
        }
        #expect(columns.watches.started.values.filter { $0.folder == path }.count == 2)
    }

    @Test(
        "→ into a folder that is still to be read selects the first item when it has been, unless another is selected")
    func enterBeforeRows() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        columns.tab.goToEnclosingFolder()
        columns.select("c")
        #expect(columns.tab.enterNextColumn())
        #expect(columns.tab.selection == Selection())
        await columns.wait { columns.tab.selection.names == [name("z")] }

        columns.tab.goToEnclosingFolder()
        columns.select("b")
        #expect(columns.tab.enterNextColumn())
        columns.select("y")
        await columns.waitUntilLoaded()
        #expect(columns.tab.selection.names == [name("y")])
    }

    @Test("→ into an empty folder selects nothing, also when a file appears there later")
    func enterEmptyFolder() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        columns.select("d")
        await columns.waitUntilLoaded()
        #expect(columns.tab.enterNextColumn())
        await columns.waitUntilLoaded()
        let path = try location("a", "b", "d").path
        try await columns.files.writeFile(path.appending("new"), Data())
        columns.watches.change(path)
        await columns.wait { columns.rows(3) == ["new"] }
        #expect(columns.tab.selection == Selection())
    }

    @Test("→ into a folder of which only a part has been read waits for the rest, and then selects the first item")
    func enterPartOfFolder() async throws {
        func entry(_ text: String) -> Entry {
            Entry(name: name(text), kind: .directory, isHidden: false, backendSpecific: [:])
        }
        let files = ListingFileSystem(InMemoryFileSystem(id: .local), batches: [[entry("m")], [entry("a")]])
        let tab = TabModel(location: try location())
        tab.viewMode = .columns
        tab.listing.list(.root, on: files)
        files.release(3)
        while tab.listing.state != .loaded, !Task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        tab.selection.select(name("m"))
        let next = try #require(tab.folderColumns.last?.listing)
        next.list(try location("m").path, on: files)
        files.release(ofList: 2)
        while next.rows.names.isEmpty, !Task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        #expect(tab.enterNextColumn())
        #expect(tab.selection == Selection())
        files.release(2, ofList: 2)
        while next.state != .loaded, !Task.isCancelled { try await Task.sleep(for: .milliseconds(1)) }
        tab.listingChanged()
        #expect(tab.selection.names == [name("a")])
    }

    @Test("A pane that does not show lists no columns")
    func hiddenPane() async throws {
        let columns = try await Columns()
        await columns.waitUntilLoaded()
        columns.window.activePane = .second
        columns.window.layout = .single
        try await Task.sleep(for: .milliseconds(150))
        columns.select("d")
        try await Task.sleep(for: .milliseconds(150))
        #expect(columns.tab.folderColumns[3].listing.state == .idle)
        columns.window.layout = .sideBySide
        await columns.waitUntilLoaded()
    }
}
