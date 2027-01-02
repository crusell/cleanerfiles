import ConnectionStore
import Foundation
import TestSupport
import Testing
import VFS

@testable import AppCore

@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_Palette {
    private let clock = ManualClock()
    private let base = InMemoryFileSystem(id: .local)
    private let files: ListingFileSystem
    private let window: MainWindow
    /// Those that are for the app.
    private let performed = Recorder<Command>()
    private let closed = Recorder<Void>()
    private let windows: MainWindows

    /// On /home/me, which has folders and one file.
    init() async throws {
        for folder in [
            ["home"], ["home", "me"], ["home", "me", "Documents"], ["home", "me", "Downloads"],
            ["home", "me", ".hidden"],
            ["home", "Dock"],
        ] {
            try await base.createDirectory(VFSPath(components: folder.map(name)))
        }
        try await base.writeFile(path("home", "me", "Dog.txt"), Data())
        files = ListingFileSystem(base)
        windows = MainWindows(arguments: [], services: testServices(files, home: try path("home", "me"))) { _ in }
        window = windows.window(windows.nextWindow())
        windows.onAppCommand = { [performed] in performed.append($0) }
        // The listings of the two panes, so that the first of the palette is the third.
        for list in 1...2 { await files.waitUntilAsked(forBatch: 1, ofList: list) }
    }

    private var model: WindowModel { window.model }

    /// Titles are of the app, so these are the identifiers.
    private func palette(_ text: String = "", titles: [Command: String] = [:]) -> PaletteModel {
        let palette = PaletteModel(window: window, clock: clock) {
            titles[$0] ?? [$1, $0.id].compactMap(\.self).joined(separator: ": ")
        }
        palette.onClose = { [closed] in closed.append(()) }
        palette.text = text
        return palette
    }

    private func items(_ palette: PaletteModel, _ kind: PaletteModel.Group.Kind) -> [PaletteModel.Item] {
        palette.groups.first { $0.id == kind }?.items ?? []
    }

    private func pausePasses() async {
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(150))
    }

    // MARK: - Commands

    @Test("With the keyboard in a text field the Edit commands of macOS are for that field")
    func textField() {
        model.keyFocus = .text
        for command in [Command.copy, .paste, .selectAll, .undo] {
            let palette = palette("only", titles: [command: "Only"])
            #expect(palette.selected?.state == .enabled, "\(command)")
            palette.run()
        }
        #expect(performed.values == [.copy, .paste, .selectAll, .undo])
        #expect(model.pane(.first).currentTab.selection.names.isEmpty)
        model.keyFocus = .fileView
        palette("only", titles: [.selectAll: "Only"]).run()
        #expect(performed.values.count == 4)
    }

    @Test("Every command is found by its name, with its shortcut, its state and the reason when it is disabled")
    func everyCommand() throws {
        // Those with a folder, server, preset or app of their own are in the other groups, or come with their feature.
        let all = CommandRow.commands.values.joined().filter {
            switch $0 {
            case .go, .connect, .runSyncPreset, .openWith: false
            default: true
            }
        }
        #expect(all.count > 90)
        model.settings.shortcutPreset = .commander
        var disabled = 0
        for command in all {
            let palette = palette("only this", titles: [command: "Only This"])
            let item = try #require(items(palette, .commands).first, "\(command)")
            #expect(item.id == .command(command) && palette.selected == item)
            #expect(item.chord == ShortcutPreset.commander.table.chords(for: command).first, "\(command)")
            #expect(item.state == model.state(of: command), "\(command)")
            if item.state.disabledReason != nil { disabled += 1 }
        }
        #expect(disabled > 0 && disabled < all.count)
    }

    @Test("The apps of Open With are named with it, and come after the other commands that match as well")
    func openWith() async throws {
        let apps = (1...12).map { Application(url: URL(filePath: "/Applications/\($0).app"), name: "\($0)") }
        model.applications = Applications { _ in apps }
        for list in 1...2 { files.release(9, ofList: list) }
        try await until { model.pane(.first).currentTab.listing.state == .loaded }
        model.pane(.first).currentTab.selection.select(name("Dog.txt"))
        let palette = palette("open")
        #expect(palette.selected?.id == .command(.open))
        let shown = items(palette, .commands)
        #expect(shown.contains { $0.title == "file.openWith: file.openWith" })
        let firstApp = try #require(shown.firstIndex { if case .command(.openWith) = $0.id { true } else { false } })
        #expect(shown[..<firstApp].allSatisfy { $0.state.isEnabled })
    }

    @Test("A command of a submenu is named with it")
    func submenu() {
        #expect(items(palette("density compact"), .commands).first?.title == "view.density: view.density.compact")
    }

    @Test("The same title wins over the start of a word, that over the inside, and scattered letters come last")
    func ranking() {
        let titles: [Command: String] = [
            .newTab: "Quxes in Quz", .find: "Aqux", .newWindow: "Full Qux", .reload: "Qux", .home: "Quota Xs",
        ]
        #expect(
            items(palette("qux", titles: titles), .commands).map(\.title) == [
                "Qux", "Full Qux", "Quxes in Quz", "Aqux", "Quota Xs",
            ])
        #expect(PaletteMatch("cafe", in: "Café or Python") == .wordStart)
        #expect(PaletteMatch("PY caf", in: "Café or Python") == .wordStart)
        #expect(PaletteMatch("copy", in: "Café or Python") == .scattered)
        #expect(PaletteMatch("copyx", in: "Café or Python") == nil)
    }

    @Test("What can run comes first, and a command of macOS after ours")
    func rankingOfState() {
        let titles: [Command: String] = [
            .hide: "Quxe", .showHiddenFiles: "Show Quxen", .batchRename: "Quxen",
        ]
        #expect(
            items(palette("qux", titles: titles), .commands).map(\.title) == ["Show Quxen", "Quxe", "Quxen"])
    }

    @Test("There are five of a group at most, and nothing for a text that fits nothing")
    func limits() {
        #expect(items(palette("e"), .commands).count == 5)
        #expect(palette("xyzzy").groups.isEmpty && palette("xyzzy").selected == nil)
    }

    @Test("A result runs as the menu item does, after the palette has closed")
    func run() {
        let palette = palette("hidden", titles: [.showHiddenFiles: "Show Hidden Files"])
        palette.onClose = { [closed, model] in
            #expect(!model.showsHiddenFiles)
            closed.append(())
        }
        palette.run()
        #expect(closed.values.count == 1 && model.showsHiddenFiles)
    }

    @Test("A disabled command does nothing, and the palette stays")
    func runDisabled() {
        let palette = palette("only", titles: [.back: "Only"])
        #expect(palette.selected?.state == .disabled(.noEarlierFolder))
        palette.run()
        palette.run(inOtherPane: true)
        #expect(closed.values.isEmpty && model.activePane == .first)
    }

    @Test("⌘↩ runs a command in the other pane")
    func otherPane() throws {
        model.pane(.second).currentTab.navigate(to: try location("home"))
        let palette = palette("only", titles: [.back: "Only"])
        palette.run(inOtherPane: true)
        #expect(closed.values.count == 1)
        #expect(model.activePane == .second)
        #expect(model.pane(.second).currentTab.location == (try location("home", "me")))
    }

    @Test("The arrow keys move through all groups and stop at the ends, and ⌘1 to ⌘9 choose by place")
    func moving() throws {
        model.pane(.first).addTab(TabModel(location: try location("home", "reload")))
        let palette = palette("reload", titles: [.newWindow: "Reload", .back: "Reload Back"])
        #expect(palette.groups.map(\.id) == [.commands, .folders])
        #expect(palette.selected?.title == "Reload")
        palette.moveSelection(by: -1)
        #expect(palette.selected?.title == "Reload")
        palette.moveSelection(by: 2)
        palette.moveSelection(by: 1)
        #expect(palette.selected?.title == "reload")
        palette.text = "reloa"
        #expect(palette.selected?.title == "Reload", "A new text starts again")
        palette.run(at: 9)
        #expect(closed.values.isEmpty)
        palette.run(at: 0)
        #expect(performed.values == [.newWindow])
    }

    @Test("Without a text there are the commands that were run last, and the recent folders but the one that shows")
    func empty() throws {
        for (text, command) in [("one", Command.reload), ("two", .showTabBar), ("one", .reload)] {
            palette(text, titles: [command: text]).run()
        }
        for folder in ["a", "b"] { model.recentFolders.add(try location(folder)) }
        model.recentFolders.add(model.pane(.first).currentTab.location)
        let palette = palette()
        #expect(palette.groups.map(\.id) == [.recentCommands, .recentFolders])
        #expect(items(palette, .recentCommands).map(\.id) == [.command(.reload), .command(.showTabBar)])
        #expect(items(palette, .recentFolders).map(\.detail) == ["/b", "/a"])
    }

    @Test("The rest of the best title completes what is typed")
    func completion() {
        #expect(palette("rel", titles: [.reload: "Reload"]).completion == "oad")
        #expect(palette("load", titles: [.reload: "Reload"]).completion == nil)
    }

    // MARK: - Folders

    @Test("Recent folders and open tabs are found once, and open in the active or the other pane")
    func folders() throws {
        let (notes, other) = (try location("x", "Notes"), try location("y", "Notes"))
        model.recentFolders.add(notes)
        model.pane(.second).addTab(TabModel(location: notes))
        model.pane(.second).addTab(TabModel(location: other))
        #expect(items(palette("notes"), .folders).map(\.detail) == ["/x/Notes", "/y/Notes"])
        palette("notes").run()
        #expect(model.pane(.first).currentTab.location == notes)

        let palette = palette("notes")
        palette.moveSelection(by: 1)
        model.activePane = .second
        palette.run(inOtherPane: true)
        #expect(model.pane(.first).currentTab.location == other && model.activePane == .second)
    }

    // MARK: - Paths

    @Test("A path lists its folder 150 ms after the last key, and cancels the list before")
    func debounce() async throws {
        let palette = palette("~/D")
        #expect(palette.isPath && palette.pathState == .loading && palette.groups.isEmpty)
        await clock.waitForSleeper()
        clock.advance(by: .milliseconds(149))
        await mainActorTurns()
        #expect(files.listCount == 2)
        clock.advance(by: .milliseconds(1))
        await files.waitUntilAsked(forBatch: 1, ofList: 3)

        palette.text = "~/Do"
        await files.waitUntilCancelled(list: 3)
        #expect(files.listCount == 3)
        await pausePasses()
        files.release(2, ofList: 4)
        try await until { palette.pathState == .ready }
        #expect(files.listCount == 4)
        #expect(items(palette, .paths).map(\.title) == ["Documents", "Downloads"], "No file")
        #expect(palette.completion == "cuments")
        palette.run()
        #expect(model.pane(.first).currentTab.location == (try location("home", "me", "Documents")))
    }

    @Test("Return before the folder was read goes to the best folder as soon as it is there")
    func earlyReturn() async throws {
        let palette = palette("~/doc")
        palette.run(inOtherPane: true)
        #expect(closed.values.isEmpty)
        await pausePasses()
        files.release(2, ofList: 3)
        try await until { closed.values.count == 1 }
        #expect(model.pane(.second).currentTab.location == (try location("home", "me", "Documents")))
    }

    @Test("The folder itself comes first until a name is typed, and ⇥ goes on in the selected one")
    func accept() async throws {
        let palette = palette("~")
        await pausePasses()
        files.release(2, ofList: 3)
        try await until { palette.pathState == .ready }
        #expect(items(palette, .paths).map(\.title) == ["~", "Documents", "Downloads"])
        palette.acceptCompletion()
        #expect(palette.text == "~/")
        await pausePasses()
        files.release(2, ofList: 4)
        try await until { palette.pathState == .ready }
        palette.moveSelection(by: 1)
        palette.acceptCompletion()
        #expect(palette.text == "~/Documents/")
    }

    @Test("Hidden folders show when they are asked for")
    func hidden() async throws {
        let palette = palette("/home/me/.")
        await pausePasses()
        files.release(2, ofList: 3)
        try await until { palette.pathState == .ready }
        #expect(items(palette, .paths).map(\.title) == [".hidden"])
    }

    @Test("A folder that is typed in another way is gone to, and one that is not there is not")
    func typed() async throws {
        let missing = palette("/home/nothing")
        await pausePasses()
        files.release(2, ofList: 3)
        try await until { missing.pathState == .ready }
        missing.run()
        await mainActorTurns()
        #expect(closed.values.isEmpty)

        let palette = palette("/home/me/..")
        await pausePasses()
        files.release(2, ofList: 4)
        try await until { palette.pathState == .ready }
        palette.run()
        try await until { closed.values.count == 1 }
        #expect(model.pane(.first).currentTab.location == (try location("home")))
    }

    @Test("A folder that cannot be read says so")
    func failure() async throws {
        let palette = palette("/home/")
        await pausePasses()
        files.fail(VFSError.permissionDenied(try path("home")), list: 3)
        try await until { palette.pathState == .failed }
        #expect(palette.groups.isEmpty)
        palette.text = "x"
        #expect(palette.pathState == .ready)
    }

    private func read(_ palette: PaletteModel, list: Int) async throws {
        await pausePasses()
        files.release(2, ofList: list)
        try await until { palette.pathState == .ready }
    }

    @Test("The folder that is typed in full comes first, also one that is hidden")
    func exactName() async throws {
        for folder in ["data", "Data", "Data 2", ".hidden 2"] {
            try await base.createDirectory(path("home", "me", folder))
        }
        for (list, name) in [(3, "Data"), (4, "data"), (5, ".hidden")] {
            let palette = palette("~/" + name)
            try await read(palette, list: list)
            #expect(palette.selected?.title == name)
        }
    }

    @Test("Return after a change of the path waits for the new list")
    func returnAfterChange() async throws {
        try await base.createDirectory(path("home", "me", "Doc"))
        let palette = palette("~/Docu")
        try await read(palette, list: 3)
        #expect(palette.selected?.title == "Documents")
        palette.text = "~/Doc"
        palette.run()
        #expect(closed.values.isEmpty)
        await pausePasses()
        files.release(2, ofList: 4)
        try await until { closed.values.count == 1 }
        #expect(model.pane(.first).currentTab.location == (try location("home", "me", "Doc")))
    }

    @Test("A typed link is offered only when it leads to a folder")
    func links() async throws {
        try await base.createSymlink(at: path("home", "me", "toFolder"), target: "Documents")
        try await base.createSymlink(at: path("home", "me", "toFile"), target: "Dog.txt")
        for (list, name, titles) in [(3, "toFolder", ["toFolder"]), (4, "toFile", [])] {
            let palette = palette("~/" + name)
            try await read(palette, list: list)
            #expect(items(palette, .paths).map(\.title) == titles)
        }
    }

    @Test("A second Return does not start a second look, and a new text ends the first")
    func typedTwice() async throws {
        let palette = palette("/home/me/..")
        try await read(palette, list: 3)
        palette.run()
        #expect(palette.pathState == .loading)
        palette.run()
        palette.text = "x"
        await mainActorTurns()
        #expect(closed.values.isEmpty)
        #expect(model.pane(.first).currentTab.location == (try location("home", "me")))
    }

    // MARK: - Servers

    @Test("A server is found by name and address, and connects with the command of the menu")
    func servers() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await until { main.remote?.saved.isEmpty == false }
        for text in [spec.name, spec.host] {
            let palette = PaletteModel(window: main, clock: clock) { command, _ in command.id }
            palette.text = text
            #expect(items(palette, .servers).map(\.id) == [.command(.connect(spec.id))], "\(text)")
        }
        let palette = PaletteModel(window: main, clock: clock) { command, _ in command.id }
        palette.text = spec.host
        palette.run(items(palette, .servers)[0], inOtherPane: true)
        try await app.finish(spec, pin: app.pin)
        try await until { main.model.pane(.second).currentTab.location.fileSystem == .connection(spec.id) }
        #expect(main.model.pane(.first).currentTab.location.fileSystem == .local)
    }

    @Test("On a server that is not connected no path is asked for, not even that of the folder itself")
    func offline() async throws {
        let app = try await RemotePaneFixture()
        let spec = try await app.save()
        let main = try app.launch()
        try await app.show(spec, in: main)
        let palette = PaletteModel(window: main, clock: clock) { command, _ in command.id }
        palette.text = "/srv/w"
        await pausePasses()
        try await until { palette.pathState == .ready }
        #expect(items(palette, .paths).map(\.title) == ["www"])

        app.report(spec, .disconnected(.requested))
        let calls = app.server.calls.count
        for text in ["/srv/", "/srv"] {
            palette.text = text
            await pausePasses()
            try await until { palette.pathState == .offline(spec.name) }
            palette.run()
        }
        await mainActorTurns()
        #expect(app.server.calls.count == calls && palette.groups.isEmpty)
    }

    // MARK: - The window under it

    @Test("While the palette is open no menu item takes its keys but the one that closes it")
    func menus() {
        model.keyFocus = .fileView
        model.hasPalette = true
        #expect(model.menuState(of: .commandPalette) == .enabled && model.menuState(of: .help) == .enabled)
        for command in [Command.reload, .switchPane, .closeTab, .setViewMode(.icons)] {
            #expect(!model.menuState(of: command).isEnabled, "\(command)")
        }
        model.hasSheet = true
        #expect(!model.menuState(of: .commandPalette).isEnabled)
    }
}
