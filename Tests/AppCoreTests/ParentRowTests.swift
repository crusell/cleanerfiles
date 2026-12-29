import Foundation
import Observation
import TestSupport
import Testing
import VFS

@testable import AppCore

/// The row ".." of a pane (roadmap M4-T16), without its view. The panes show /a/b.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
final class Unit_App_ParentRow {
    private let suite = "cfm-tests-\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let settings = SettingsModel()
    private let window: WindowModel
    private var tab: TabModel { window.pane(.first).currentTab }

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
        settings.showsParentFolderRow = true
        window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a", "b"))),
            second: PaneModel(tab: TabModel(location: try location("other"))), settings: settings)
    }

    deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }

    /// Lists files with these names, which are in this order, in the folder of the tab.
    private func list(_ names: String, in tab: TabModel? = nil) async throws {
        let tab = tab ?? self.tab
        let files = InMemoryFileSystem()
        try await files.createDirectory(location("a").path)
        try await files.createDirectory(tab.location.path)
        for file in names {
            try await files.writeFile(tab.location.path.appending(name(String(file))), Data())
        }
        let changes = tab.listing.changes
        tab.listing.list(tab.location.path, on: files)
        let shown = try await shownNames(changes) { $0.state == .loaded }
        try #require(shown == names.map(String.init))
    }

    /// The icon view with this many items in a line.
    private func grid(_ inLine: Int) {
        tab.viewMode = .icons
        tab.iconsInLine = inLine
    }

    private func select(_ names: String, anchor: Character? = nil) {
        tab.selection = Selection(
            names: Set(names.map { name(String($0)) }), anchor: (anchor ?? names.first).map { name(String($0)) })
    }

    private var selected: String { tab.selection.names.map(\.display).sorted().joined() }

    @discardableResult
    private func up(inLine: Bool = false, extends: Bool = false) -> String? {
        window.moveSelection(.up, inLine: inLine, extends: extends)?.display
    }

    @discardableResult
    private func down(inLine: Bool = false, extends: Bool = false) -> String? {
        window.moveSelection(.down, inLine: inLine, extends: extends)?.display
    }

    private var isAtRow: Bool { window.isAtParentRow(tab) }

    private func expectAtRow(_ comment: Comment? = nil, sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(isAtRow, comment, sourceLocation: sourceLocation)
        #expect(tab.selection == Selection(), comment, sourceLocation: sourceLocation)
    }

    // MARK: - Where the row is

    @Test("The row is in every folder but the root, also in an empty one and on a server")
    func folders() async throws {
        #expect(window.hasParentRow(tab))
        try await list("")
        #expect(window.hasParentRow(tab), "empty")
        tab.navigate(to: try location("srv", in: .connection(UUID())))
        #expect(window.hasParentRow(tab), "server")
        tab.navigate(to: try location())
        #expect(!window.hasParentRow(tab), "root")
        tab.navigate(to: try location(in: .connection(UUID())))
        #expect(!window.hasParentRow(tab), "root of a server")
    }

    @Test("A filter and a search in This Folder keep the row, results have none")
    func searches() {
        tab.filter = "x"
        #expect(window.hasParentRow(tab))
        tab.search(for: "x")
        #expect(!window.hasParentRow(tab), "Subfolders")
        tab.setSearchScope(.thisFolder)
        #expect(window.hasParentRow(tab), "This Folder")
        tab.endSearch()
        tab.showItems(taggedWith: "Red")
        #expect(!window.hasParentRow(tab), "tag")
    }

    @Test("The list and the icon view have the row, the column view has none")
    func viewModes() {
        for mode in [ViewMode.list, .icons] {
            tab.viewMode = mode
            #expect(window.hasParentRow(tab), "\(mode)")
        }
        tab.viewMode = .columns
        #expect(!window.hasParentRow(tab))
    }

    @Test("With the setting off there is no row anywhere")
    func off() throws {
        tab.goToParentRow()
        settings.showsParentFolderRow = false
        #expect(!isAtRow)
        #expect(window.state(of: .open) == .disabled(.nothingSelected))
        for mode in [ViewMode.list, .icons, .columns] {
            tab.viewMode = mode
            #expect(!window.hasParentRow(tab), "\(mode)")
        }
        tab.viewMode = .list
        tab.navigate(to: try location("srv", in: .connection(UUID())))
        #expect(!window.hasParentRow(tab))
    }

    // MARK: - The setting

    private func windows(_ arguments: [String] = []) -> MainWindows {
        MainWindows(
            arguments: arguments, services: testServices(InMemoryFileSystem(id: .local)), defaults: defaults
        ) { _ in }
    }

    private func isOn(_ windows: MainWindows, _ id: WindowID = WindowID()) -> Bool {
        windows.window(id).model.settings.showsParentFolderRow
    }

    @Test("The setting is off at first, is stored at once and is there after a relaunch")
    func stored() throws {
        let first = windows()
        let id = WindowID()
        let window = first.window(id)
        #expect(!window.model.settings.showsParentFolderRow)
        #expect(defaults.object(forKey: "showsParentFolderRow") == nil)

        window.model.perform(.showParentFolderRow)
        let again = try #require(UserDefaults(suiteName: suite))
        #expect(again.object(forKey: "showsParentFolderRow") as? Bool == true)
        #expect(isOn(windows()), "A new window")
        #expect(isOn(windows(["CleanerFiles", "-leftFolder", "/a"])), "Also when windows are not stored")
        window.didOpen()
        first.appWillQuit()
        #expect(isOn(windows(), id), "A restored window")

        window.model.perform(.showParentFolderRow)
        #expect(!isOn(windows()))
    }

    @Test("Without defaults nothing is stored")
    func notStored() {
        let settings = SettingsModel()
        #expect(!settings.showsParentFolderRow)
        settings.showsParentFolderRow = true
        #expect(!SettingsModel().showsParentFolderRow)
    }

    @Test("The windows share the setting, and who reads the row or the command is told of a change")
    func shared() {
        let windows = windows()
        let (first, second) = (windows.window(WindowID()).model, windows.window(WindowID()).model)
        #expect(first.settings === second.settings)
        let changes = Recorder<String>()
        let folder = TabModel(location: Location(fileSystem: .local, path: .root))
        folder.navigate(to: tab.location)
        withObservationTracking {
            _ = second.hasParentRow(folder)
        } onChange: {
            changes.append("row")
        }
        withObservationTracking {
            _ = second.state(of: .showParentFolderRow)
        } onChange: {
            changes.append("command")
        }
        first.perform(.showParentFolderRow)
        #expect(changes.values.sorted() == ["command", "row"])
        #expect(second.hasParentRow(folder))
    }

    @Test("A change of the setting keeps the folder, the selection and the scroll position")
    func changeKeeps() async throws {
        try await list("abc")
        select("b")
        tab.scrollAnchor = name("b")
        let (selection, visit) = (tab.selection, tab.visit)
        window.perform(.showParentFolderRow)
        window.perform(.showParentFolderRow)
        #expect(tab.selection == selection)
        #expect(tab.scrollAnchor == name("b"))
        #expect(tab.visit == visit)
        #expect(tab.listing.state == .loaded)
    }

    // MARK: - The command

    @Test("Show Parent Folder Row has a tick, no shortcut and its place after Show Hidden Files")
    func command() throws {
        #expect(Command.showParentFolderRow.id == "view.showParentFolderRow")
        #expect(KeyBindingTable.cleaner.chords(for: .showParentFolderRow).isEmpty)
        #expect(window.state(of: .showParentFolderRow) == CommandState(isChecked: true))
        window.perform(.showParentFolderRow)
        #expect(!settings.showsParentFolderRow)
        #expect(window.state(of: .showParentFolderRow) == CommandState(isChecked: false))

        let items = MenuBar.groups(in: .view).flatMap { $0 }
        let hidden = try #require(items.firstIndex(of: .command(.showHiddenFiles)))
        #expect(items[hidden + 1] == .command(.showParentFolderRow))
    }

    @Test("Open at the row does what Enclosing Folder does")
    func open() async throws {
        let other = WindowModel(
            first: PaneModel(tab: TabModel(location: tab.location)),
            second: PaneModel(tab: TabModel(location: tab.location)), settings: settings)
        let enclosing = other.pane(.first).currentTab
        try await list("ab")
        #expect(window.state(of: .open) == .disabled(.nothingSelected))

        tab.goToParentRow()
        #expect(window.state(of: .open) == .enabled)
        window.perform(.open)
        other.perform(.enclosingFolder)
        #expect(tab.location == (try location("a")))
        #expect(tab.location == enclosing.location)
        #expect(tab.selection == enclosing.selection)
        #expect(selected == "b", "The folder that was left")
        #expect(tab.history == enclosing.history)
        #expect(!tab.isAtParentRow)
    }

    // MARK: - The keys in a list

    @Test("Up from the first item reaches the row, and down leaves it for the first item")
    func firstItem() async throws {
        try await list("abc")
        select("a")
        #expect(up() == nil)
        expectAtRow()

        #expect(up() == nil)
        #expect(up(extends: true) == nil)
        expectAtRow("Nothing above the row")

        #expect(down() == "a")
        #expect(selected == "a")
        #expect(!isAtRow)
        up()
        #expect(down(extends: true) == "a")
        #expect(selected == "a", "The row is no part of a range")
        #expect(!isAtRow)
    }

    @Test("Shift with up from the first item stays, and other items are reached as before")
    func otherItems() async throws {
        try await list("abc")
        select("a")
        #expect(up(extends: true) == "a")
        #expect(selected == "a")
        #expect(!isAtRow)
        select("b")
        #expect(up() == "a")
        #expect(!isAtRow)
    }

    @Test("With nothing selected the arrows select the first and the last item")
    func nothingSelected() async throws {
        try await list("abc")
        #expect(down() == "a")
        select("")
        #expect(up() == "c")
        #expect(!isAtRow)
    }

    @Test("Up from several items first collapses to one")
    func severalItems() async throws {
        try await list("abc")
        select("abc", anchor: "c")
        #expect(up() == "a")
        #expect(!isAtRow)
        #expect(up() == nil)
        expectAtRow()

        select("abc", anchor: "a")
        #expect(up() == "b")
        #expect(up() == "a")
        #expect(!isAtRow)
        up()
        expectAtRow()
    }

    @Test("Without the row up from the first item stays")
    func withoutRow() async throws {
        try await list("abc")
        settings.showsParentFolderRow = false
        select("a")
        #expect(up() == "a")
        #expect(selected == "a")
        #expect(!tab.isAtParentRow)
    }

    @Test("In an empty folder both arrows reach the row")
    func emptyFolder() async throws {
        try await list("")
        #expect(up(extends: true) == nil)
        #expect(down(extends: true) == nil)
        window.moveFocusRow(.up)
        window.moveFocusRow(.down)
        #expect(!isAtRow)

        for direction in [Selection.Direction.up, .down] {
            tab.selection = Selection(names: [name("gone")])
            #expect(window.moveSelection(direction, extends: false) == nil)
            expectAtRow("\(direction)")
            #expect(window.moveSelection(direction, extends: false) == nil)
            #expect(window.moveSelection(direction, extends: true) == nil)
            window.moveFocusRow(direction)
            expectAtRow("\(direction)")
        }
    }

    @Test("Option with an arrow: up never reaches the row, and down leaves it for the first item")
    func focusRow() async throws {
        try await list("abc")
        select("a")
        window.moveFocusRow(.up)
        #expect(tab.selection.focusRow == name("a"))
        #expect(!isAtRow)

        tab.goToParentRow()
        window.moveFocusRow(.up)
        expectAtRow()
        window.moveFocusRow(.down)
        #expect(tab.selection.focusRow == name("a"))
        #expect(tab.selection.names.isEmpty)
        #expect(!isAtRow)
    }

    // MARK: - The keys in a grid

    /// .. a b c / d e f g / h i j
    @Test("In a grid the row has the first place of the first line")
    func gridPlaces() async throws {
        try await list("abcdefghij")
        grid(4)
        for item in ["a", "d"] {
            select(item)
            #expect(up() == nil)
            expectAtRow("up from \(item)")
        }
        for item in ["b", "c"] {
            select(item)
            #expect(up() == item)
            #expect(!isAtRow)
        }
        select("e")
        #expect(up() == "a")
        select("d")
        #expect(up(extends: true) == "d", "The row is no part of a range")
        #expect(selected == "d")
        #expect(!isAtRow)

        tab.goToParentRow()
        #expect(down() == "d", "The item right below")
        tab.goToParentRow()
        #expect(down(inLine: true) == "a", "The item to the right")
        #expect(up(inLine: true) == nil)
        expectAtRow("left of the first item")
        #expect(up(inLine: true) == nil)
        expectAtRow()

        select("d")
        #expect(up(inLine: true) == "c")
        select("b")
        #expect(down() == "f")
        select("h")
        #expect(down() == "h")
    }

    @Test("In a grid down goes to the last item when a line is below and nothing right below")
    func gridLastLine() async throws {
        try await list("abcd")
        grid(4)
        select("c")
        #expect(down() == "d")
        select("c")
        #expect(down(extends: true) == "d")
        #expect(selected == "cd")
        select("c")
        window.moveFocusRow(.down)
        #expect(tab.selection.focusRow == name("d"))

        settings.showsParentFolderRow = false
        select("c")
        #expect(down() == "c", "One line without the row")
        window.moveFocusRow(.down)
        #expect(tab.selection.focusRow == name("c"))
    }

    @Test("From the row of a grid down does nothing without an item right below")
    func gridNothingBelow() async throws {
        try await list("ab")
        grid(4)
        tab.goToParentRow()
        #expect(down() == nil)
        #expect(down(extends: true) == nil)
        expectAtRow()
    }

    // MARK: - Leaving the row

    @Test("A navigation, a search, a selection and a focus row end the row's turn")
    func leaving() async throws {
        let ends: [(String, () throws -> Void)] = [
            ("navigation", { self.tab.navigate(to: try location("a")) }),
            ("search", { self.tab.search(for: "x") }),
            ("end of a search", { self.tab.endSearch() }),
            ("new visit", { self.tab.beginVisit() }),
            ("selection", { self.tab.selection.select(name("a")) }),
            ("focus row", { self.tab.selection.focusRow = name("a") }),
        ]
        for (what, end) in ends {
            tab.goToParentRow()
            #expect(tab.isAtParentRow)
            try end()
            #expect(!tab.isAtParentRow, "\(what)")
        }
        tab.goToParentRow()
        tab.selection = Selection()
        #expect(tab.isAtParentRow, "Nothing is selected still")
    }
}
