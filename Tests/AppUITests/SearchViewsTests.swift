import AppKit
import EngineProtocol
import PaneUI
import SwiftUI
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// A main window on an in-memory tree with the tags Red and Blue. Its searches find nothing and are recorded.
@MainActor private struct Shell {
    let requests = Recorder<SearchRequest>()
    let window: MainWindow
    var folder: PaneFolder { window.folders.first }
    var tab: TabModel { folder.tab }
    var sidebar: SidebarModel { window.sidebar }

    init() throws {
        let files = InMemoryFileSystem(id: .local)
        let services = FolderServices(
            fileSystem: { _ in files },
            watch: { _ in FolderWatch(changes: AsyncStream { $0.finish() }, polls: false) { .unchanged } },
            volumes: {
                AsyncStream {
                    $0.yield([.root: MountedVolume(name: "Disk")])
                    $0.finish()
                }
            },
            isPrivacyDenial: { _ in false }, homeFolder: .root,
            search: { [requests] request in
                requests.append(request)
                return AsyncStream { $0.finish() }
            })
        window = MainWindows(arguments: [], services: services, tags: ["Red", "Blue"]) { _ in }.window(UUID())
    }

    func goToServer() throws {
        tab.navigate(to: Location(fileSystem: .connection(UUID()), path: try VFSPath.root.appending("remote")))
    }
}

/// Says that it is a sheet, without being shown as one.
private final class Sheet: NSWindow {
    override var isSheet: Bool { true }
}

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SearchViews {
    // MARK: - No results

    private func content(_ shell: Shell) -> PaneStateView.Content? {
        PaneStateView.Content(.noResults, in: shell.folder)
    }

    @Test("No results names the search text, the tag or the filter, and the filter over results")
    func noResults() throws {
        let shell = try Shell()
        shell.tab.filter = "fil"
        #expect(content(shell) == .noResults(.filter("fil")))
        shell.tab.filter = nil
        shell.tab.search(for: "text")
        #expect(content(shell) == .noResults(.search("text")))
        shell.tab.filter = ""
        #expect(content(shell) == .noResults(.search("text")))
        shell.tab.filter = "over"
        #expect(content(shell) == .noResults(.filter("over")))
        shell.tab.setSearchScope(.thisFolder)
        #expect(content(shell) == .noResults(.search("text")))
        shell.tab.showItems(taggedWith: "Red")
        #expect(content(shell) == .noResults(.tag("Red")))
    }

    @Test("Search Subfolders widens a This Folder search and a filter in a local folder")
    func widening() throws {
        let shell = try Shell()
        #expect(PaneStateView.Widening(in: shell.folder) == nil)
        shell.tab.filter = ""
        #expect(PaneStateView.Widening(in: shell.folder) == nil)
        shell.tab.filter = "text"
        let filtered = try #require(PaneStateView.Widening(in: shell.folder))
        filtered.perform(on: shell.tab)
        #expect(shell.tab.search?.subject == .name("text"))
        #expect(shell.tab.search?.scope == .subfolders)
        #expect(PaneStateView.Widening(in: shell.folder) == nil, "The results are the widest there is")
        shell.tab.filter = "over"
        #expect(PaneStateView.Widening(in: shell.folder) == nil)
        shell.tab.setSearchScope(.thisFolder)
        let scoped = try #require(PaneStateView.Widening(in: shell.folder))
        scoped.perform(on: shell.tab)
        #expect(shell.tab.search?.scope == .subfolders)
        shell.tab.showItems(taggedWith: "Red")
        #expect(PaneStateView.Widening(in: shell.folder) == nil)

        try shell.goToServer()
        shell.tab.filter = "text"
        #expect(PaneStateView.Widening(in: shell.folder) == nil)
    }

    // MARK: - The bar

    @Test("A bar exists while a search is active, and the pane sets its width")
    func bar() throws {
        let shell = try Shell()
        #expect(PaneChrome().searchBar(in: shell.folder) == nil)
        shell.tab.search(for: String(repeating: "a very long search text ", count: 20))
        let controller = try #require(PaneChrome().searchBar(in: shell.folder))
        for width: CGFloat in [300, 700] {
            // As in the pane, where the bar is as wide as the stack that it is in.
            let pane = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 400))
            let view = controller.view
            view.translatesAutoresizingMaskIntoConstraints = false
            pane.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                view.widthAnchor.constraint(equalTo: pane.widthAnchor),
                view.topAnchor.constraint(equalTo: pane.topAnchor),
                pane.widthAnchor.constraint(equalToConstant: width),
            ])
            pane.layoutSubtreeIfNeeded()
            #expect(pane.frame.width == width)
            #expect(view.frame.width == width)
            #expect(view.frame.height > 0 && view.frame.height < 100)
            view.removeFromSuperview()
        }
    }

    @Test("The bar says what is searched for and why there is less than all of it")
    func texts() throws {
        #expect(SearchBar.title(for: .name("x"), folder: "Folder") == "Searching “x” in Folder")
        #expect(SearchBar.title(for: .tag("Red"), folder: "Folder") == "Items with the tag “Red”")
        #expect(SearchBar.text(for: .incomplete) == "Search incomplete")
        // The number is grouped as the region of this Mac writes it.
        #expect(
            SearchBar.text(for: .tooMany(shown: 10_000)) == "Only the first \(10_000.formatted()) results are shown")
        #expect(10_000.formatted() != "10000")
        #expect(SearchBar.text(for: .tooMany(shown: 1)) == "Only the first result is shown")
    }

    @Test("Done ends the search, makes its pane active and gives its file view the focus")
    func done() throws {
        let shell = try Shell()
        shell.tab.search(for: "text")
        shell.window.model.activePane = .second
        var focused: [PaneSide] = []
        shell.window.model.onFocusFileView = { [model = shell.window.model] in focused.append(model.activePane) }
        SearchBar.done(shell.folder)
        #expect(shell.tab.search == nil)
        #expect(focused == [.first])
    }

    @Test("The scope makes its pane active")
    func scope() throws {
        let shell = try Shell()
        shell.tab.search(for: "text")
        shell.window.model.activePane = .second
        SearchBar.setScope(.thisFolder, of: shell.folder)
        #expect(shell.tab.search?.scope == .thisFolder)
        #expect(shell.window.model.activePane == .first)
    }

    // MARK: - The toolbar field

    @Test("The field is disabled on a server, says why, and is enabled in a local folder")
    func field() throws {
        let shell = try Shell()
        let representable = { ToolbarSearchField.Field(model: shell.window.searchField, window: shell.window.model) }
        let field = representable().makeField()
        #expect(field.identifier?.rawValue == "toolbar.search")
        #expect(field.placeholderString == "Search")
        representable().update(field)
        #expect(field.isEnabled)
        #expect(field.toolTip == "Find")
        try shell.goToServer()
        representable().update(field)
        #expect(!field.isEnabled)
        #expect(
            field.toolTip
                == "Searching is available for folders on this Mac. Use Filter in Pane for this folder.")
    }

    @Test("⌘F gives the field the focus and selects its text")
    func find() throws {
        let shell = try Shell()
        let field = ToolbarSearchField.Field(model: shell.window.searchField, window: shell.window.model).makeField()
        // Never ordered to the screen.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered,
            defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(field)
        field.show("text")
        shell.window.model.perform(.find)
        #expect(field.currentEditor()?.selectedRange == NSRange(location: 0, length: 4))

        // A second field, as the toolbar's customisation sheet makes one, does not take ⌘F away.
        let second = ToolbarSearchField.Field(model: shell.window.searchField, window: shell.window.model).makeField()
        let sheet = Sheet(contentRect: window.frame, styleMask: [.titled], backing: .buffered, defer: true)
        sheet.isReleasedWhenClosed = false
        for isInSheet in [false, true] {
            if isInSheet { sheet.contentView?.addSubview(second) }
            window.makeFirstResponder(nil)
            shell.window.model.perform(.find)
            #expect(field.currentEditor() != nil)
            #expect(second.currentEditor() == nil)
        }

        // Nor when the toolbar has got a new field after it.
        field.removeFromSuperview()
        let third = ToolbarSearchField.Field(model: shell.window.searchField, window: shell.window.model).makeField()
        window.contentView?.addSubview(third)
        shell.window.model.perform(.find)
        #expect(third.currentEditor() != nil)
    }

    @Test("In a narrow window the field is a button until it has the focus or text")
    func collapse() {
        #expect(ToolbarSearchField.isCollapsed(hasRoom: false, hasFocus: false, text: ""))
        #expect(!ToolbarSearchField.isCollapsed(hasRoom: false, hasFocus: true, text: ""))
        #expect(!ToolbarSearchField.isCollapsed(hasRoom: false, hasFocus: false, text: "x"))
        #expect(!ToolbarSearchField.isCollapsed(hasRoom: true, hasFocus: false, text: ""))
    }

    // MARK: - The sidebar

    @Test("The tag's row is highlighted while its items show, else the row of the folder")
    func highlight() async throws {
        let shell = try Shell()
        let volume = SidebarItem.ID.volume(.root)
        try await waitUntilShown(volume, in: shell.sidebar)
        func highlighted() -> SidebarItem.ID? { SidebarView.highlighted(in: shell.sidebar, showing: shell.tab) }
        #expect(highlighted() == volume)
        shell.tab.showItems(taggedWith: "Red")
        #expect(highlighted() == .tag(0))
        shell.tab.showItems(taggedWith: "Blue")
        #expect(highlighted() == .tag(1))
        shell.tab.showItems(taggedWith: "Unknown")
        #expect(highlighted() == nil)
        shell.tab.endSearch()
        #expect(highlighted() == volume)
        shell.tab.search(for: "text")
        #expect(highlighted() == volume)
    }

    private func waitUntilShown(_ item: SidebarItem.ID, in sidebar: SidebarModel) async throws {
        try await waitUntil {
            await MainActor.run { sidebar.sections.contains { $0.items.contains { $0.id == item } } }
        }
    }

    @Test("The arrow keys reach the tags, unless their section is collapsed")
    func reachable() throws {
        let sections = try Shell().sidebar.sections
        let all = SidebarView.reachable(sections, collapsed: []).map(\.id)
        #expect(all.suffix(2) == [.tag(0), .tag(1)])
        let collapsed = SidebarView.reachable(sections, collapsed: [.tags]).map(\.id)
        #expect(!collapsed.contains(.tag(0)) && !collapsed.contains(.tag(1)))
    }

    @Test(
        "A tag's row opens like a favourite",
        arguments: [
            (false, false, MainWindow.Target.activePane), (true, false, .newTab), (false, true, .otherPane),
        ])
    func openTag(command: Bool, option: Bool, target: MainWindow.Target) async throws {
        let shell = try Shell()
        #expect(SidebarView.target(command, option) == target)
        await SidebarView(window: shell.window).open(.tag(0), SidebarView.target(command, option)).value
        let pane = shell.window.model.pane(target == .otherPane ? .second : .first)
        #expect(pane.currentTab.search?.subject == .tag("Red"))
        #expect(pane.tabs.count == (target == .newTab ? 2 : 1))
        let requests = shell.requests
        try await waitUntil { !requests.values.isEmpty }
        #expect(requests.values == [SearchRequest(.tag("Red"), includesHidden: false)])
    }
}

// MARK: - Servers in the sidebar

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_SidebarServers {
    @Test("Each state of a server has its mark and its words, and no two differ by colour alone")
    func marks() {
        let states: [ConnectionState?] = [
            nil, .connecting, .connected, .reconnecting(attempt: 2), .disconnected(.engineRestarted),
            .disconnected(.failed(.connectionLost)), .disconnected(.failed(.hostKeyRejected)),
            .disconnected(.requested), .disconnected(.idle), .disconnected(.failed(.cancelled)),
        ]
        let statuses = states.map(ServerStatusMark.Status.init)
        #expect(
            statuses == [
                .notConnected, .connecting, .connected, .reconnecting, .reconnecting, .lost, .lost, .disconnected,
                .disconnected, .disconnected,
            ])
        #expect(
            ServerStatusMark.Status.allCases.map(\.text) == [
                "Not connected", "Connecting", "Connected", "Reconnecting", "Offline", "Disconnected",
            ])
        #expect(
            ServerStatusMark.Status.allCases.map(\.colour) == [.secondary, .orange, .green, .orange, .red, .secondary])
        #expect(
            ServerStatusMark.Status.allCases.map { $0.symbol(withoutColour: false) } == [
                "circle", "circle.fill", "circle.fill", "circle.fill", "circle.fill", "circle",
            ])
        #expect(
            ServerStatusMark.Status.allCases.map { $0.symbol(withoutColour: true) } == [
                "circle", "circle.dotted", "circle.fill", "circle.dotted", "exclamationmark.circle.fill", "circle",
            ])
        #expect(ServerStatusMark.Status.allCases.filter(\.isBusy) == [.connecting, .reconnecting])
    }

    @Test("Command opens in a new tab and Option in the other pane")
    func targets() {
        #expect(SidebarView.target(false, false) == .activePane)
        #expect(SidebarView.target(true, false) == .newTab)
        #expect(SidebarView.target(false, true) == .otherPane)
    }
}
