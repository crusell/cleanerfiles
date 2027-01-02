import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

// MARK: - A pane whose searches and state views the test can see

/// Records what the pane asks for. Its state views are empty, and its search bar has a field that can have the focus.
@MainActor final class SearchChrome: PaneChromeProvider {
    private(set) var states: [PaneState] = []
    private(set) var searchBars: [NSViewController] = []

    func isUnencrypted(_ fileSystem: FileSystemID) -> Bool { false }
    func banner(for state: PaneState, in folder: PaneFolder, current: NSViewController?) -> NSViewController? { nil }

    func stateView(for state: PaneState, in folder: PaneFolder) -> NSViewController? {
        states.append(state)
        let controller = NSViewController()
        controller.view = NSView()
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        return controller
    }

    func searchBar(in folder: PaneFolder) -> NSViewController? {
        let controller = NSViewController()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        controller.view = NSView()
        controller.view.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(field)
        controller.view.heightAnchor.constraint(equalToConstant: 30).isActive = true
        searchBars.append(controller)
        return controller
    }

    func count(of state: PaneState) -> Int { states.filter { $0 == state }.count }
}

@MainActor func eventually(
    _ condition: () -> Bool, at location: SourceLocation = #_sourceLocation
) async throws {
    let deadline = ContinuousClock.now + .seconds(10)
    // The whole target shares the main thread, and a turn on it can take over a second. So the time alone is no sign
    // that something does not happen: the condition also gets this many turns.
    var turns = 0
    while !condition() {
        turns += 1
        try #require(turns < 50 || ContinuousClock.now < deadline, "Timed out", sourceLocation: location)
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// Files of 1 byte at these paths.
func found(_ paths: [String]) throws -> SearchEvent {
    .found(
        try paths.map { text in
            let path = try DiskFileSystem.path("/" + text)
            return FoundItem(
                path: path,
                entry: Entry(
                    name: try #require(path.components.last), kind: .file, size: 1, isHidden: false,
                    backendSpecific: [:]))
        })
}

/// The first pane of a window at /a, which has the files x and y and the folder b, in an off-screen window. A search
/// finds what the test sends.
@MainActor final class SearchedPane {
    let chrome = SearchChrome()
    let searches = Recorder<AsyncStream<SearchEvent>.Continuation>()
    let model: WindowModel
    let folder: PaneFolder
    let controller: PaneViewController
    let window: OffscreenWindow

    var tab: TabModel { folder.tab }
    var list: ListViewController { controller.fileViewController as! ListViewController }
    var table: NSTableView { list.table }
    var field: SearchField { controller.filterBar.field }
    var status: String { controller.statusBar.label.stringValue }
    var shown: [String] { list.dataSource.rows.order.indices.map { list.dataSource.entry(at: $0).name.display } }
    var columns: [String] { table.tableColumns.map(\.identifier.rawValue) }

    var isEditingFilter: Bool {
        guard let editor = field.currentEditor() else { return false }
        return window.firstResponder === editor
    }

    init() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in ["a", "c"] { try await files.createDirectory(VFSPath.root.appending(folder)) }
        let a = try VFSPath.root.appending("a")
        try await files.createDirectory(a.appending("b"))
        for file in ["x", "y"] { try await files.writeFile(a.appending(file), Data(count: 1)) }
        let searches = searches
        let services = FolderServices(
            fileSystem: { $0 == .local ? files : nil },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: { AsyncStream { $0.finish() } }, isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { _ in
                let (events, continuation) = AsyncStream.makeStream(of: SearchEvent.self)
                searches.append(continuation)
                return events
            })
        let location = Location(fileSystem: .local, path: a)
        model = WindowModel(
            first: PaneModel(tab: TabModel(location: location)), second: PaneModel(tab: TabModel(location: location)))
        folder = PaneFolder(window: model, side: .first, services: services)
        controller = PaneViewController(folder: folder, chrome: chrome)
        window = OffscreenWindow(showing: controller)
        // As `ContentSplitViewController` does.
        model.onFilterInPane = { [weak controller] in controller?.focusFilter() }
        try await showsFolder()
    }

    func showsFolder() async throws {
        try await eventually { folder.summary.state == .content && !folder.summary.isSearch && shown.count == 3 }
        window.update()
    }

    /// The continuation of the search with this number, from 1.
    func search(_ number: Int) async throws -> AsyncStream<SearchEvent>.Continuation {
        try await eventually { searches.values.count >= number }
        return searches.values[number - 1]
    }

    /// Searches for `text` and finds files of 1 byte at these paths.
    func find(_ paths: [String], for text: String) async throws {
        let count = searches.values.count
        tab.search(for: text)
        let search = try await search(count + 1)
        if !paths.isEmpty { search.yield(try found(paths)) }
        search.finish()
        try await eventually {
            folder.summary.isSearch && folder.summary.state == (paths.isEmpty ? .noResults : .content)
                && shown.count == paths.count
        }
        await updated()
        window.update()
    }

    func type(_ text: String) {
        (field.currentEditor() as? NSTextView)?.insertText(
            text, replacementRange: NSRange(location: NSNotFound, length: 0))
    }

    func press(_ key: TestKey) {
        window.sendEvent(key.event(in: window))
    }

    func settle() async {
        await updated()
        window.update()
    }

    func close() {
        window.close()
    }
}

// MARK: - Tests

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_FilterBar {
    @Test("Filter in Pane opens a focused field between the path bar and the file view")
    func opens() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        let bar = pane.controller.filterBar
        #expect(bar.isHidden)
        #expect(pane.field.accessibilityIdentifier() == "pane.filter")
        #expect(pane.field.placeholderString == "Filter in Pane")

        pane.model.perform(.filterInPane)
        #expect(!bar.isHidden)
        #expect(pane.isEditingFilter)
        #expect(pane.model.keyFocus == .text)
        await pane.settle()
        #expect(pane.isEditingFilter)
        func frame(_ view: NSView) -> NSRect { view.convert(view.bounds, to: pane.controller.view) }
        let (above, own, below) = (frame(pane.controller.pathBar.view), frame(bar), frame(pane.controller.container))
        #expect(own.height > 0)
        #expect(own.maxY == above.minY && own.minY == below.maxY)
        #expect(own.width == 700)
        // It follows the width of the pane, also after it was hidden and shown.
        pane.tab.filter = nil
        await pane.settle()
        #expect(bar.isHidden)
        pane.model.perform(.filterInPane)
        pane.window.setContentSize(NSSize(width: 320, height: 500))
        pane.window.update()
        #expect(frame(bar).width == 320)
    }

    @Test("Typing filters, and the field keeps the focus from content to no results and back")
    func keepsFocus() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        pane.model.perform(.filterInPane)
        let field = pane.field
        let editor = try #require(field.currentEditor())

        pane.type("nothing")
        #expect(pane.tab.filter == "nothing")
        try await eventually { pane.chrome.states.last == .noResults }
        await pane.settle()
        #expect(pane.field === field)
        #expect(pane.window.firstResponder === editor)

        (editor as? NSTextView)?.selectAll(nil)
        pane.type("x")
        try await eventually { pane.chrome.states.last == .content && pane.shown == ["x"] }
        await pane.settle()
        #expect(pane.field === field)
        #expect(pane.window.firstResponder === editor)
        #expect(field.stringValue == "x")

        (editor as? NSTextView)?.selectAll(nil)
        (editor as? NSTextView)?.delete(nil)
        #expect(pane.tab.filter == "")
    }

    @Test("Esc clears the filter, closes the field and returns the focus to the file view")
    func escape() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        pane.model.perform(.filterInPane)
        pane.type("x")
        try await eventually { pane.shown == ["x"] }
        pane.press(.escape)
        #expect(pane.tab.filter == nil)
        #expect(pane.window.firstResponder === pane.table)
        try await eventually { pane.shown.count == 3 }
        await pane.settle()
        #expect(pane.controller.filterBar.isHidden)
    }

    @Test("↓ and Return go to the file view and keep the filter")
    func down() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        for key in [TestKey.down, .return] {
            pane.model.perform(.filterInPane)
            #expect(pane.isEditingFilter)
            if pane.field.stringValue.isEmpty { pane.type("x") }
            pane.press(key)
            #expect(pane.window.firstResponder === pane.table)
            await pane.settle()
            #expect(pane.tab.filter == "x")
            #expect(!pane.controller.filterBar.isHidden)
        }
    }

    @Test("A tab without a filter hides the field and takes the focus, and the first tab shows it again")
    func otherTab() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        pane.model.perform(.filterInPane)
        pane.type("x")
        pane.model.perform(.newTab)
        try await eventually { pane.controller.filterBar.isHidden }
        await pane.settle()
        #expect(pane.window.firstResponder === pane.table)

        pane.model.pane(.first).selectTab(at: 0)
        try await eventually { !pane.controller.filterBar.isHidden }
        #expect(pane.field.stringValue == "x")
    }

    @Test("A navigation hides the field and returns the focus to the file view")
    func navigation() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        pane.model.perform(.filterInPane)
        pane.type("x")
        pane.tab.navigate(to: Location(fileSystem: .local, path: try VFSPath.root.appending("c")))
        try await eventually { pane.controller.filterBar.isHidden }
        await pane.settle()
        #expect(pane.window.firstResponder === pane.table)
        #expect(pane.tab.filter == nil)
    }

    @Test("A search in This Folder shows no filter bar")
    func thisFolder() async throws {
        let pane = try await SearchedPane()
        defer { pane.close() }
        try await pane.find(["a/x"], for: "x")
        pane.tab.setSearchScope(.thisFolder)
        await pane.settle()
        #expect(pane.tab.filter == "x")
        #expect(pane.controller.filterBar.isHidden)
    }

    @Test("The window model opens the field of the active pane")
    func wiring() async throws {
        let window = MainWindows(arguments: [], services: quietServices(InMemoryFileSystem(id: .local))) { _ in }
            .window(UUID())
        let controller = ContentSplitViewController(window: window, chrome: NoChrome())
        let offscreen = OffscreenWindow(showing: controller)
        defer { offscreen.close() }
        window.model.activePane = .second
        window.model.perform(.filterInPane)
        let field = controller.paneArea.panes[1].filterBar.field
        #expect(offscreen.firstResponder === field.currentEditor() && field.currentEditor() != nil)
    }
}
