import AppCore
import Foundation
import Observation
import TestSupport
import Testing
import VFS

/// Changes files in the active pane, the other one, or both.
private let changesActivePane: [Command] = [
    .newFolder, .newFile, .rename, .batchRename, .duplicate, .trashOrDelete, .extractHere, .cut, .paste, .moveItemHere,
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

    @Test("View mode, sort key and layout are set, and the current one has a check mark")
    func checkMarks() {
        for (command, old) in [
            (Command.setViewMode(.icons), Command.setViewMode(.list)), (.sortBy(.size), .sortBy(.name)),
            (.setDensity(.compact), .setDensity(.regular)),
            (.setLayout(.single), .setLayout(.sideBySide)),
        ] {
            #expect(window.state(of: command) == .enabled)
            #expect(window.state(of: old) == CommandState(isChecked: true))
            window.perform(command)
            #expect(window.state(of: command) == CommandState(isChecked: true))
            #expect(window.state(of: old) == .enabled)
        }
        #expect(tab.viewMode == .icons)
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
            "Open", "Back", "Forward", "Enclosing Folder", "Switch Pane", "Reload", "New Tab", "Close Tab", "as Icons",
            "as List", "as Columns", "Sort By items", "Show Hidden Files", "Recent Folders", "Single Pane",
            "Pane Layout: Side by Side, Stacked", "Density items", "Tab Bar",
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
}
