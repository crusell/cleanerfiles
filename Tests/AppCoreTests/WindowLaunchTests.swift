import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

extension ListingFileSystem {
    /// It lets its listings run by themselves.
    fileprivate static func released(_ files: InMemoryFileSystem) -> ListingFileSystem {
        let listing = ListingFileSystem(files)
        for list in 1...8 { listing.release(3, ofList: list) }
        return listing
    }
}

/// /left with one and two, /right with three, and /home with a file, a folder, a package and links to a file, to a
/// folder, to a package and to nothing.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_WindowLaunch {
    private let files = InMemoryFileSystem(id: .local)
    private let opened = Recorder<String>()

    init() async throws {
        for folder in [["left"], ["right"], ["home"], ["home", "folder"], ["home", "Some.app"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["left", "one"], ["left", "two"], ["right", "three"], ["home", "file"]] {
            try await files.writeFile(VFSPath(components: file.map(name)), Data())
        }
        for (link, target) in [
            ("to file", "/home/file"), ("to folder", "/home/folder"), ("link.app", "/home/Some.app"),
            ("to nothing", "/gone"),
        ] {
            try await files.createSymlink(at: path("home", link), target: target)
        }
    }

    private func windows(_ arguments: [String] = []) throws -> MainWindows {
        // It says which folders are packages, as LocalFS does.
        let files = ListingFileSystem.released(self.files)
        let services = testServices(files, home: try path("home"))
        return MainWindows(arguments: arguments, services: services) { [opened] in opened.append($0.path) }
    }

    private func loaded(_ folder: PaneFolder) async throws -> [String] {
        try await observed({ folder.summary }, where: { $0.state == .content })
        #expect(folder.tab.listing.state == .loaded)
        return folder.tab.listing.rows.names
    }

    // MARK: - Journey 1

    @Test("The launch arguments name the folders of the two panes")
    func launchArguments() async throws {
        let windows = try windows(["CleanerFiles", "-leftFolder", "/left", "-rightFolder", "/right/"])
        let window = windows.window(UUID())
        #expect(window.model.panes.first.currentTab.location == (try location("left")))
        #expect(window.model.panes.second.currentTab.location == (try location("right")))
        #expect(try await loaded(window.folders.first) == ["one", "two"])
        #expect(try await loaded(window.folders.second) == ["three"])

        let other = windows.window(UUID())
        #expect(other.folders.first.tab.location == (try location("home")), "Only the first window")
        #expect(other.folders.second.tab.location == (try location("home")))
    }

    @Test(
        "Without a usable path a pane shows the home folder",
        arguments: [
            [], ["-leftFolder"], ["-leftFolder", ""], ["-leftFolder", "left"], ["-leftFolder", "~/../left"],
        ])
    func homeFolder(arguments: [String]) async throws {
        let window = try windows(arguments).window(UUID())
        #expect(window.folders.first.tab.location == (try location("home")))
        #expect(window.folders.second.tab.location == (try location("home")))
        #expect(try await loaded(window.folders.first).contains("file"))
    }

    @Test("A path can start at the home folder")
    func tilde() throws {
        let window = try windows(["-rightFolder", "~/folder"]).window(UUID())
        #expect(window.folders.second.tab.location == (try location("home", "folder")))
    }

    @Test("A window is the same for as long as it is held, and is not kept alive")
    func identity() throws {
        let windows = try windows()
        let id = UUID()
        var window: MainWindow? = windows.window(id)
        #expect(windows.window(id) === window)
        #expect(window?.model.id == id)
        weak let gone = window
        window = nil
        #expect(gone == nil)
    }

    // MARK: - Open

    /// Opens the selected items of the home folder. Returns the window when its task has ended.
    private func open(_ names: String...) async throws -> MainWindow {
        let window = try windows().window(UUID())
        _ = try await loaded(window.folders.first)
        window.model.panes.first.currentTab.selection = Selection(names: Set(names.map(name)))
        window.model.perform(.open)
        return window
    }

    @Test(
        "Open gives a file, a package, and a link to one or to nothing to its app",
        arguments: ["file", "Some.app", "to file", "link.app", "to nothing"])
    func openFile(item: String) async throws {
        let window = try await open(item)
        try await waitUntil { [opened] in !opened.values.isEmpty }
        #expect(opened.values == ["/home/" + item])
        #expect(window.folders.first.tab.location == (try location("home")))
    }

    @Test("A window tells the prompt queue that it has opened, come to the front and closed")
    func promptQueue() throws {
        let prompts = PromptQueue()
        let services = testServices(files, home: try path("home"))
        let windows = MainWindows(arguments: [], services: services, prompts: prompts) { _ in }
        let (first, second) = (windows.window(UUID()), windows.window(UUID()))
        #expect(prompts.openWindows.isEmpty)
        first.didOpen()
        second.didOpen()
        second.didBecomeKey()
        #expect(prompts.openWindows == [second.model.id, first.model.id])
        second.willClose()
        #expect(prompts.openWindows == [first.model.id])
    }

    @Test("Open enters a link to a folder and keeps the path of the link")
    func openLink() async throws {
        let window = try await open("to folder")
        try await observed(
            { window.folders.first.tab.location }, where: { $0 == (try? location("home", "to folder")) })
        #expect(opened.values.isEmpty)
    }

    @Test("Open with several items opens each file in the order of the list, and no folder")
    func openSeveral() async throws {
        let window = try await open("to file", "folder", "to folder", "file")
        try await waitUntil { [opened] in opened.values.count == 2 }
        #expect(opened.values == ["/home/file", "/home/to file"])
        #expect(window.folders.first.tab.location == (try location("home")))
    }

    // MARK: - Tags

    /// A window with the tag Red whose searches wait for the test.
    private func taggedWindow(_ search: FakeSearch) async throws -> MainWindow {
        var services = testServices(ListingFileSystem.released(files), home: try path("home"))
        services.search = { search.events(for: $0) }
        let window = MainWindows(arguments: [], services: services, tags: ["Red"]) { _ in }.window(UUID())
        _ = try await loaded(window.folders.first)
        _ = try await loaded(window.folders.second)
        return window
    }

    /// Delivers one item to the search and waits for it in the pane.
    private func showsTagged(_ folder: PaneFolder, _ search: FakeSearch) async throws {
        let run = try await search.run(1)
        #expect(run.request == SearchRequest(.tag("Red"), includesHidden: false))
        run.send(try found("/left/one"))
        run.finish()
        try await observed({ folder.summary }, where: { $0.isSearch && $0.state == .content })
        #expect(folder.tab.listing.entries.compactMap(folder.tab.path).map(\.typed) == ["/left/one"])
        #expect(folder.tab.shownColumns.map(\.field) == [.name, .path, .modified, .size, .kind])
    }

    @Test(
        "A tag shows its items in the pane, and the focus goes to the file view",
        arguments: [MainWindow.Target.activePane, .otherPane, .newTab], [false, true])
    func tag(target: MainWindow.Target, fromServer: Bool) async throws {
        let search = FakeSearch()
        let window = try await taggedWindow(search)
        let side: PaneSide = target == .otherPane ? .second : .first
        let pane = window.model.pane(side)
        pane.currentTab.navigate(
            to: fromServer
                ? Location(fileSystem: .connection(UUID()), path: try path("home", "folder"))
                : try location("left"))
        var focusCount = 0
        window.model.onFocusFileView = { focusCount += 1 }

        await window.open(.tag(0), in: target)
        #expect(focusCount == 1)
        #expect(window.model.activePane == .first)
        #expect(pane.tabs.count == (target == .newTab ? 2 : 1))
        // The folder under the results, to which their end returns.
        #expect(pane.currentTab.location == (try fromServer ? location("home") : location("left")))
        if target == .newTab { #expect(pane.tabs[0].search == nil) }
        try await showsTagged(window.folder(side), search)
    }

    @Test("A tag that the sidebar does not have does nothing")
    func unknownTag() async throws {
        let window = try await taggedWindow(FakeSearch())
        await window.open(.tag(1), in: .newTab)
        #expect(window.model.panes.first.tabs.count == 1)
        #expect(window.model.panes.first.currentTab.search == nil)
    }

    @Test("A window hands a command that is for the app to the app, also one that is set after the window was made")
    func appCommands() throws {
        let windows = MainWindows(arguments: [], services: testServices(files, home: try path("home"))) { _ in }
        let window = windows.window(UUID())
        let performed = Recorder<Command>()
        windows.onAppCommand = { performed.append($0) }
        let commands: [Command] = [.newWindow, .connections, .settings, .help, .keyboardShortcuts]
        commands.forEach(window.model.perform)
        #expect(performed.values == commands)
    }
}
