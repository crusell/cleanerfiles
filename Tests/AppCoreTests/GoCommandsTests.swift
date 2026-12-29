import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_GoCommands {
    private let window: WindowModel
    private var shown: Location { window.pane(.first).currentTab.location }

    init() throws {
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a", "b"))),
            second: PaneModel(tab: TabModel(location: try location("other"))),
            homeFolder: try location("Users", "me").path)
    }

    @Test(
        "A standard folder opens in the active pane, and Back returns",
        arguments: [
            (Command.home, []), (.desktop, ["Desktop"]), (.documents, ["Documents"]), (.downloads, ["Downloads"]),
        ])
    func standardFolders(command: Command, folder: [String]) throws {
        let expected = try VFSPath(components: (["Users", "me"] + folder).map(name))
        #expect(window.state(of: command) == .enabled)
        window.perform(command)
        #expect(shown == Location(fileSystem: .local, path: expected))
        #expect(window.pane(.second).currentTab.location == (try location("other")))
        window.perform(.back)
        #expect(shown == (try location("a", "b")))

        window.activePane = .second
        window.perform(command)
        #expect(window.pane(.second).currentTab.location.path == expected)
        #expect(shown == (try location("a", "b")))
    }

    @Test("Home is a local folder, also from a pane on a server")
    func homeFromServer() throws {
        window.perform(.go(try location("srv", in: .connection(UUID()))))
        window.perform(.home)
        #expect(shown == (try location("Users", "me")))
    }

    @Test("Same Folder in Other Pane takes the folder of the active pane, on its file system")
    func sameFolder() throws {
        let remote = try location("srv", in: .connection(UUID()))
        window.perform(.go(remote))
        window.perform(.sameFolderInOtherPane)
        #expect(window.pane(.second).currentTab.location == remote)
        #expect(window.activePane == .first)

        window.activePane = .second
        window.perform(.go(try location("c")))
        window.perform(.sameFolderInOtherPane)
        #expect(shown == (try location("c")))
    }

    @Test("Going to the folder that a pane shows changes nothing in it")
    func currentFolder() throws {
        let home = try location("Users", "me")
        window.perform(.home)
        window.perform(.go(try location("c")))
        window.perform(.back)
        let tab = window.pane(.first).currentTab
        tab.selection.select(name("file"))
        tab.filter = "fi"
        let visit = tab.visit

        window.perform(.home)
        window.perform(.go(home))
        window.activePane = .second
        window.perform(.home)
        window.perform(.sameFolderInOtherPane)

        #expect(tab.location == home)
        #expect(tab.visit == visit)
        #expect(tab.history.forward.map(\.location) == [try location("c")])
        #expect(tab.selection.names == [name("file")])
        #expect(tab.filter == "fi")
    }

    @Test("Go to Folder asks whoever shows the window")
    func goToFolder() {
        var count = 0
        window.onGoToFolder = { count += 1 }
        window.perform(.goToFolder)
        #expect(count == 1)
    }

    // MARK: - Recent folders

    @Test("The recent folders are the newest ones, each once")
    func recentFolders() throws {
        let recent = RecentFolders()
        for number in 1...12 { recent.add(try location("\(number)")) }
        #expect(recent.locations == (try (3...12).reversed().map { try location("\($0)") }))
        recent.add(try location("5"))
        #expect(recent.locations.first == (try location("5")))
        #expect(recent.locations.count == RecentFolders.limit)
        #expect(Set(recent.locations).count == RecentFolders.limit)
    }

    @Test("A folder becomes recent when a pane has listed it, and the menu then opens it")
    func recentFolderOfPane() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in ["one", "two"] { try await files.createDirectory(VFSPath(components: [name(folder)])) }
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("one"))),
            second: PaneModel(tab: TabModel(location: try location("gone"))))
        let services = testServices(files)
        let folders = [PaneSide.first, .second].map { PaneFolder(window: window, side: $0, services: services) }
        let recent = window.recentFolders
        try await observed({ recent.locations.count }, where: { $0 == 1 })
        window.perform(.go(try location("two")))
        try await observed({ recent.locations.count }, where: { $0 == 2 })
        // Reading a folder again is no visit.
        window.pane(.first).currentTab.listing.reload()
        try await observed({ folders[1].summary }, where: { if case .error = $0.state { true } else { false } })
        let expected = [try location("two"), try location("one")]
        #expect(recent.locations == expected, "Not the folder that does not exist")

        #expect(window.commands(inSubmenu: "go.location") == expected.map(Command.go))
        #expect(window.commands(inSubmenu: "server.connect").isEmpty)
    }

    // MARK: - Regions

    /// Moves the focus as the views do, and returns the region that has it: nil for the sidebar.
    private func move(_ command: Command) -> PaneSide? {
        #expect(window.state(of: command) == .enabled)
        window.onFocusFileView = { [window] in window.sidebarHasFocus = false }
        window.perform(command)
        return window.sidebarHasFocus ? nil : window.activePane
    }

    @Test("Focus Next Region goes round the sidebar and the panes, Previous the other way")
    func regions() {
        #expect([1, 2, 3, 4].map { _ in move(.focusNextRegion) } == [.second, nil, .first, .second])
        #expect([1, 2, 3, 4].map { _ in move(.focusPreviousRegion) } == [.first, nil, .second, .first])
    }

    @Test("Hidden regions are skipped")
    func hiddenRegions() {
        window.sidebarVisible = false
        #expect([1, 2].map { _ in move(.focusNextRegion) } == [.second, .first])
        window.sidebarVisible = true
        window.hasRoomForSidebar = false
        #expect([1, 2].map { _ in move(.focusNextRegion) } == [.second, .first])
        window.layout = .single
        #expect(move(.focusNextRegion) == .first)
        window.hasRoomForSidebar = true
        #expect([1, 2].map { _ in move(.focusNextRegion) } == [nil, .first])
    }

    @Test("A sidebar that is hidden while it has the focus gives it to the active pane")
    func hidingSidebar() {
        var count = 0
        window.onFocusFileView = { count += 1 }
        window.sidebarHasFocus = true
        window.perform(.showSidebar)
        #expect(!window.sidebarHasFocus)
        #expect(count == 1)
        window.perform(.showSidebar)
        window.sidebarHasFocus = true
        window.hasRoomForSidebar = false
        #expect(!window.sidebarHasFocus)
        #expect(count == 2)
        window.perform(.showSidebar)
        #expect(count == 2, "The focus was elsewhere")
    }

    @Test("The key works in the sidebar too, and not in a text field")
    func regionKeys() {
        for command in [Command.focusNextRegion, .focusPreviousRegion] {
            window.keyFocus = .elsewhere
            #expect(window.menuState(of: command) == .enabled)
            window.keyFocus = .text
            #expect(window.menuState(of: command) == .disabled(.keyIsInUse))
        }
    }
}
