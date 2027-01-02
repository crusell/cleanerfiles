import EngineProtocol
import Foundation
import Observation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// Changes files in the active pane, the other one, or both.
private let changesActivePane: [Command] = [
    .newFolder, .newFile, .rename, .batchRename, .duplicate, .trashOrDelete, .deleteImmediately, .extractHere, .cut,
    .paste,
    .moveItemHere,
]
private let changesOtherPane: [Command] = [.copyToOtherPane, .prepareCopyToOtherPane, .extractToOtherPane]
private let changesBothPanes: [Command] = [.moveToOtherPane, .prepareMoveToOtherPane]

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_Commands {
    private let window: WindowModel
    private var pane: PaneModel { window.pane(.first) }
    private var tab: TabModel { pane.currentTab }

    init() throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a", "b"))),
            second: PaneModel(tab: TabModel(location: try location("other"))))
    }

    /// Lists `files` in the active tab: a folder, a file and a hidden file.
    private func list(_ files: InMemoryFileSystem = InMemoryFileSystem()) async throws {
        let directory = tab.location.path
        try await files.createDirectory(location("a").path)
        try await files.createDirectory(directory)
        try await files.createDirectory(directory.appending("folder"))
        try await files.writeFile(directory.appending("file"), Data())
        try await files.writeFile(directory.appending(".hidden"), Data())
        try await show(files)
    }

    private func show(_ files: any FileSystem) async throws {
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        try await shownNames(changes) { $0.state == .loaded }
    }

    private func entry(_ text: String) -> Entry {
        Entry(name: name(text), kind: .file, isHidden: false, backendSpecific: [:])
    }

    // MARK: - The table

    @Test("Every item of ui.md section 3.1 has a command")
    func everyRow() throws {
        let items = try CommandRow.documented().flatMap(\.items)
        #expect(Set(items).count == items.count)
        #expect(Set(items) == Set(CommandRow.commands.keys))
    }

    @Test("Every command has an identifier of its own")
    func identifiers() {
        let commands = CommandRow.commands.values.flatMap { $0 }
        #expect(Set(commands.map(\.id)).count == commands.count)
        #expect(Command.copyToOtherPane.id == "file.copyToOtherPane")
        #expect(Command.sortBy(.modified).id == "view.sortBy.modified")
        #expect(Command.connect(UUID()).id == Command.connect(UUID()).id)
    }

    // MARK: - Navigation

    @Test("Open enters the selected folder")
    func open() async throws {
        try await list()
        #expect(window.state(of: .open) == .disabled(.nothingSelected))

        tab.selection.select(name("folder"))
        #expect(window.state(of: .open) == .enabled)
        window.perform(.open)
        #expect(tab.location == (try location("a", "b", "folder")))
        #expect(tab.history.back.map(\.location) == [try location("a", "b")])
    }

    @Test("Open does not enter a file, a package, several items, or an item that is gone or not shown")
    func openOther() async throws {
        let files = InMemoryFileSystem()
        try await list(files)
        try await files.createDirectory(location("a", "b", ".hiddenFolder").path)
        try await files.createDirectory(location("a", "b", "App.app").path)
        let marking = ListingFileSystem(files)
        marking.release(2)  // the only batch, and the end
        try await show(marking)
        for names in [["file"], ["App.app"], ["folder", "file"], ["gone"], [".hiddenFolder"]] {
            tab.selection = Selection(names: Set(names.map(name)))
            window.perform(.open)
            #expect(tab.location == (try location("a", "b")), "\(names)")
        }
    }

    @Test("Back, Forward and Enclosing Folder")
    func history() throws {
        #expect(window.state(of: .back) == .disabled(.noEarlierFolder))
        #expect(window.state(of: .forward) == .disabled(.noLaterFolder))

        window.perform(.enclosingFolder)
        #expect(tab.location == (try location("a")))
        window.perform(.back)
        #expect(tab.location == (try location("a", "b")))
        #expect(window.state(of: .forward) == .enabled)
        window.perform(.forward)
        #expect(tab.location == (try location("a")))

        window.perform(.enclosingFolder)
        #expect(tab.location.path == .root)
        #expect(window.state(of: .enclosingFolder) == .disabled(.topFolder))
    }

    @Test("Go navigates the active pane only")
    func go() throws {
        window.perform(.switchPane)
        #expect(window.activePane == .second)
        window.perform(.go(try location("x")))
        #expect(window.pane(.second).currentTab.location == (try location("x")))
        #expect(tab.location == (try location("a", "b")))
    }

    @Test("Reload reads the folder again")
    func reload() async throws {
        let files = InMemoryFileSystem()
        try await list(files)
        try await files.writeFile(location("a", "b", "new").path, Data())
        let changes = tab.listing.changes
        window.perform(.reload)
        let names = try await shownNames(changes) { $0.state == .loaded && !$0.isRefreshing }
        #expect(names == ["folder", "file", "new"])
    }

    @Test("Cancel leaves a folder that is being read for the one before it, in either direction of the history, once")
    func cancel() async throws {
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [[], []])
        func read() { tab.listing.list(tab.location.path, on: files) }
        let (first, second) = (tab.location, try location("x"))
        read()
        window.perform(.cancel)
        #expect(tab.location == first, "There is no folder before it")

        window.perform(.go(second))
        #expect(window.state(of: .cancel) == .enabled, "Also when the reading has not begun, which can take time")
        window.perform(.cancel)
        #expect(tab.location == first)
        window.perform(.forward)
        read()
        window.perform(.cancel)
        #expect(tab.location == first)
        #expect(tab.history.forward.map(\.location) == [second])
        read()
        window.perform(.cancel)
        #expect(tab.location == first, "Not back to the folder that was cancelled")
        #expect(window.state(of: .cancel) == .disabled(.nothingToCancel))

        window.perform(.forward)
        window.perform(.back)
        read()
        window.perform(.cancel)
        #expect(tab.location == second, "Back was the way here")
        window.perform(.back)
        window.perform(.forward)
        read()
        window.perform(.cancel)
        #expect(tab.location == first, "Forward was the way here")
    }

    @Test("Cancel leaves a folder of which only a part has been read, but not a complete one")
    func cancelPartial() async throws {
        let first = tab.location
        window.perform(.go(try location("x")))
        let files = ListingFileSystem(InMemoryFileSystem(), batches: [[entry("one")], [entry("two")]])
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        files.release()
        try await shownNames(changes) { $0.state == .partial(count: 1) }
        window.perform(.cancel)
        #expect(tab.location == first)

        window.perform(.go(try location("a", "b")))
        try await list()
        window.perform(.cancel)
        #expect(tab.listing.state == .loaded, "It was complete")
    }

    // MARK: - Search and filter

    @Test("Find needs a folder on this Mac and says so elsewhere; Filter in Pane works everywhere")
    func find() throws {
        let finds = Recorder<Void>()
        window.onFind = {
            finds.append(())
            return true
        }
        #expect(window.state(of: .find) == .enabled)
        window.perform(.find)
        #expect(finds.values.count == 1)

        let archive = FileSystemID.archive(container: try location("a", "x.zip"))
        for fileSystem in [.connection(ConnectionID()), archive] {
            tab.navigate(to: try location("a", in: fileSystem))
            #expect(window.state(of: .find) == .disabled(.searchIsLocalOnly))
            #expect(window.menuState(of: .find) == .disabled(.searchIsLocalOnly))
            window.perform(.find)
            #expect(window.state(of: .filterInPane) == .enabled)
        }
        #expect(finds.values.count == 1)

        window.perform(.switchPane)
        #expect(window.state(of: .find) == .enabled, "Of the active pane")
    }

    @Test("Find without a search field in the toolbar opens the filter", arguments: [true, false])
    func findWithoutAField(wasThere: Bool) {
        if wasThere { window.onFind = { false } }
        window.perform(.find)
        #expect(tab.filter == "")
    }

    @Test("Filter in Pane opens an empty filter, and keeps the text of one that is open")
    func filterInPane() {
        let requests = Recorder<String?>()
        window.onFilterInPane = { [tab] in requests.append(tab.filter) }
        window.perform(.filterInPane)
        tab.filter = "x"
        window.perform(.filterInPane)
        #expect(requests.values == ["", "x"])
    }

    @Test("Cancel closes the filter, then ends the search, then leaves the folder that is being read")
    func cancelSteps() throws {
        let first = tab.location
        #expect(window.state(of: .cancel) == .disabled(.nothingToCancel))
        window.perform(.go(try location("x")))
        window.perform(.filterInPane)
        window.perform(.cancel)
        #expect(tab.filter == nil)
        #expect(tab.location == (try location("x")))
        #expect(window.state(of: .cancel) == .enabled, "The folder has not been read")

        tab.search(for: "text")
        tab.setSearchScope(.thisFolder)
        tab.search(for: "other")
        #expect(window.state(of: .cancel) == .enabled)
        window.perform(.cancel)
        #expect(tab.search == nil)
        #expect(tab.location == (try location("x")))
        #expect(window.state(of: .cancel) == .disabled(.nothingToCancel), "Results do not lead back a folder")

        window.perform(.go(first))
        window.perform(.cancel)
        #expect(tab.location == (try location("x")))
    }

    // MARK: - Selection

    @Test("Select All and the focus row work on the rows that are shown")
    func selection() async throws {
        try await list()
        window.perform(.selectAll)
        #expect(tab.selection == Selection(names: [name("folder"), name("file")], anchor: name("folder")))

        tab.selection = Selection()
        window.perform(.toggleFocusRow)
        #expect(tab.selection == Selection())
        window.perform(.moveFocusRowUp)
        #expect(tab.selection == Selection(focusRow: name("file")))
        window.perform(.moveFocusRowUp)
        #expect(tab.selection == Selection(focusRow: name("folder")))
        window.perform(.moveFocusRowDown)
        window.perform(.toggleFocusRow)
        #expect(tab.selection == Selection(names: [name("file")], anchor: name("file"), focusRow: name("file")))
    }

    // MARK: - Tabs and views

    @Test("New Tab opens the same folder in the active pane, and Close Tab closes the selected tab")
    func tabs() throws {
        let first = tab
        window.perform(.newTab)
        #expect(pane.tabs.count == 2)
        #expect(pane.selectedTab == 1)
        #expect(tab.location == first.location)
        #expect(window.pane(.second).tabs.count == 1)

        window.perform(.closeTab)
        #expect(pane.tabs.count == 1)
        #expect(tab === first)

        let requests = Recorder<Void>()
        window.onCloseRequest = { requests.append(()) }
        window.perform(.closeTab)
        #expect(requests.values.count == 1)
    }

    @Test("Sort key, density and layout are set, and the current one has a check mark")
    func checkMarks() {
        for (command, old) in [
            (Command.sortBy(.size), Command.sortBy(.name)),
            (.setDensity(.compact), .setDensity(.regular)),
            (.setLayout(.single), .setLayout(.sideBySide)),
        ] {
            #expect(window.state(of: command) == .enabled)
            #expect(window.state(of: old) == CommandState(isChecked: true))
            window.perform(command)
            #expect(window.state(of: command) == CommandState(isChecked: true))
            #expect(window.state(of: old) == .enabled)
        }
        #expect(tab.sort == SortDescriptor(key: .size))
        #expect(window.layout == .single)
    }

    @Test("Sort By keeps the direction")
    func sortDirection() {
        tab.sort = SortDescriptor(key: .size, ascending: false)
        window.perform(.sortBy(.name))
        #expect(tab.sort == SortDescriptor(key: .name, ascending: false))
    }

    @Test("Show Tab Bar is switched on and off, and has a check mark while it is on")
    func tabBar() {
        #expect(!window.showsTabBar)
        #expect(window.state(of: .showTabBar) == .enabled)
        window.perform(.showTabBar)
        #expect(window.showsTabBar)
        #expect(window.state(of: .showTabBar) == CommandState(isChecked: true))
        window.perform(.showTabBar)
        #expect(!window.showsTabBar)
        #expect(window.state(of: .showTabBar) == .enabled)
    }

    @Test("Each view mode can be chosen, and the one that shows is checked")
    func viewModes() {
        #expect(window.state(of: .setViewMode(.list)) == CommandState(isChecked: true))
        #expect(window.state(of: .setViewMode(.columns)) == .enabled)
        #expect(window.state(of: .setViewMode(.icons)) == .enabled)
        window.perform(.setViewMode(.columns))
        #expect(tab.viewMode == .columns)
        #expect(window.state(of: .setViewMode(.list)) == .enabled)
        #expect(window.state(of: .setViewMode(.columns)) == CommandState(isChecked: true))
    }

    @Test("Bigger and Smaller change the icons in icon view and the text in the other views, up to a limit")
    func sizes() {
        for _ in 0..<9 { window.perform(.bigger) }
        #expect(window.listTextSize == 18)
        window.perform(.smaller)
        #expect(window.listTextSize == 17)
        #expect(window.iconSize == 64)
        window.perform(.setViewMode(.icons))
        for _ in 0..<9 { window.perform(.bigger) }
        #expect(window.iconSize == 128)
        for _ in 0..<9 { window.perform(.smaller) }
        #expect(window.iconSize == 48)
        #expect(window.listTextSize == 17)
    }

    @Test("Show Sidebar is on at first, and Close Window asks the window to close")
    func sidebarAndWindow() {
        #expect(window.state(of: .showSidebar) == CommandState(isChecked: true))
        window.perform(.showSidebar)
        #expect(!window.sidebarVisible)
        #expect(window.state(of: .showSidebar) == .enabled)

        let requests = Recorder<Void>()
        window.onCloseRequest = { requests.append(()) }
        window.perform(.closeWindow)
        #expect(requests.values.count == 1)
    }

    // MARK: - Hidden files

    @Test("Show Hidden Files switches every tab of the window, and new tabs follow")
    func hiddenFiles() async throws {
        try await list()
        window.perform(.newTab)
        pane.selectTab(at: 0)
        #expect(!window.showsHiddenFiles)

        let changes = tab.listing.changes
        window.perform(.showHiddenFiles)
        #expect(try await shownNames(changes) { $0.change == .reset }.contains(".hidden"))
        #expect(window.showsHiddenFiles)
        #expect(window.state(of: .showHiddenFiles) == CommandState(isChecked: true))

        window.perform(.newTab)
        window.perform(.switchPane)
        window.perform(.newTab)
        let tabs = pane.tabs + window.pane(.second).tabs
        #expect(tabs.count == 5)
        #expect(tabs.allSatisfy { $0.listing.arrangement.showsHiddenFiles })

        window.perform(.showHiddenFiles)
        #expect(tabs.allSatisfy { !$0.listing.arrangement.showsHiddenFiles })
    }

    @Test("A change of the hidden files is observed")
    func hiddenFilesAreObserved() {
        let changes = Recorder<Void>()
        withObservationTracking {
            _ = window.state(of: .showHiddenFiles)
        } onChange: {
            changes.append(())
        }
        window.perform(.showHiddenFiles)
        #expect(changes.values.count == 1)
    }

    // MARK: - Commands that change files

    /// Both file systems are of the same kind and differ only in what they can do.
    @Test("On a read-only file system the commands that change files say so")
    func readOnly() async throws {
        let writable = InMemoryFileSystem()
        var capabilities = Capabilities.inMemoryDefault
        capabilities.readOnly = true
        let readOnly = InMemoryFileSystem(capabilities: capabilities)
        let here = window.pane(.first).currentTab
        let there = window.pane(.second).currentTab
        let reason = CommandState.disabled(.readOnly)
        let later = CommandState.disabled(.notAvailableYet)

        here.capabilities = try await readOnly.capabilities(at: here.location.path)
        there.capabilities = try await writable.capabilities(at: there.location.path)
        for command in changesActivePane + changesBothPanes { #expect(window.state(of: command) == reason) }
        for command in changesOtherPane { #expect(window.state(of: command) == later) }

        window.perform(.switchPane)
        for command in changesActivePane { #expect(window.state(of: command) == later) }
        for command in changesOtherPane + changesBothPanes { #expect(window.state(of: command) == reason) }
    }

    @Test("What a folder allows is forgotten when the tab leaves it")
    func capabilitiesAreForgotten() throws {
        tab.capabilities = .inMemoryDefault
        window.perform(.go(try location("x")))
        #expect(tab.capabilities == nil)
    }

    @Test("Commands that nothing carries out yet are disabled with a reason, and do nothing")
    func notYet() throws {
        let works: Set<String> = [
            "Open", "Edit in External Editor", "Quick Look", "Back", "Forward", "Enclosing Folder", "Switch Pane",
            "Reload", "New Tab",
            "Close Tab", "as Icons", "as List", "as Columns", "Bigger", "Smaller",
            "New Window", "Close Window", "Show Sidebar", "Sort By items", "Show Hidden Files", "Recent Folders",
            "Single Pane",
            "Pane Layout: Side by Side, Stacked", "Density items", "Tab Bar",
            "Select All", "Move Focus Row Up", "Down", "Toggle Focus Row",
            "Toggle Focus Row and Move Down", "Cancel loading or a long operation",
            "Home", "Desktop", "Documents", "Downloads", "Go to Folder…", "Same Folder in Other Pane",
            "Focus Next Region", "Focus Previous Region", "CleanerFiles Help", "Keyboard Shortcuts",
            "Find", "Filter in Pane", "Show Parent Folder Row", "Transfers", "Connections…", "Settings…",
            "Open context menu for the selection", "Command Palette…", "Hide", "Hide Others", "Quit", "Minimise",
            "Zoom and tiling items", "Enter Full Screen", "Customise Toolbar…",
            // These have reasons of their own (`Unit_App_MenuCommands`).
            "Open With", "Share…", "Select by Pattern…", "Invert Selection", "Deselect All", "Swap Panes",
            "Equalise Panes", "Show Previous Tab", "Show Next Tab", "Move Tab to Other Pane", "Move Tab to New Window",
        ]
        for (item, commands) in CommandRow.commands where !works.contains(item) {
            for command in commands {
                #expect(window.state(of: command) == .disabled(.notAvailableYet), "\(item)")
                window.perform(command)
            }
        }
        #expect(tab.location == (try location("a", "b")))
        #expect(pane.tabs.count == 1)
    }

    // MARK: - Commands of the transfer queue

    @Test("The commands of the queue are not available without one, and say with one whether there is a job for them")
    func transfers() async throws {
        let queue: [Command] = [.pauseAllTransfers, .resumeAllTransfers, .clearCompletedTransfers]
        for command in queue + [.copyToOtherPane] {
            #expect(window.state(of: command) == .disabled(.notAvailableYet))
        }

        let engine = JobEngineDouble()
        let transfers = TransferQueueModel(engine: engine.engine)
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b"))), transfers: transfers)
        #expect(window.state(of: .copyToOtherPane) == .disabled(.nothingSelected))
        for command in queue { #expect(window.state(of: command) == .disabled(.nothingToCancel)) }

        let id = UUID()
        for (state, enabled, request) in [
            (JobState.running, Command.pauseAllTransfers, Request.pause(id)),
            (.paused, .resumeAllTransfers, .resume(id)),
            (.completed, .clearCompletedTransfers, .removeJobs([id])),
            (.failed, .clearCompletedTransfers, .removeJobs([id])),
        ] {
            try await transfers.load([transferJob(id, state)], from: engine)
            for command in queue {
                #expect(
                    window.state(of: command) == (command == enabled ? .enabled : .disabled(.nothingToCancel)),
                    "\(command.id), \(state)")
            }
            window.perform(enabled)
            try await engine.next(request).fail(.cancelled)
        }
    }
}
