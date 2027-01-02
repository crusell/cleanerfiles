import AppCore
import AppKit
import Foundation
import TestSupport
import Testing
import VFS

@testable import PaneUI

private func file(_ text: String) -> Entry {
    Entry(name: name(text), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
}

private func files(_ letters: String) -> [Entry] {
    letters.map { file(String($0)) }
}

private func location(_ components: String...) -> Location {
    Location(fileSystem: .local, path: try! VFSPath(components: components.map(name)))
}

/// Both panes of a window, side by side: /a with the folder b and the files x and y, and /c with the file w.
@MainActor private final class Panes {
    let model = WindowModel(
        first: PaneModel(tab: TabModel(location: location("a"))),
        second: PaneModel(tab: TabModel(location: location("c"))))
    let first: PaneViewController
    let second: PaneViewController
    let window: OffscreenWindow
    private let folders: [PaneFolder]

    init() async throws {
        let files = InMemoryFileSystem(id: .local)
        for folder in [["a"], ["a", "b"], ["c"]] {
            try await files.createDirectory(VFSPath(components: folder.map(name)))
        }
        for file in [["a", "x"], ["a", "y"], ["a", "b", "inner"], ["c", "w"]] {
            try await files.writeFile(VFSPath(components: file.map(name)), Data())
        }
        let services = quietServices(files)
        let model = model
        folders = [PaneSide.first, .second].map { PaneFolder(window: model, side: $0, services: services) }
        first = PaneViewController(folder: folders[0], chrome: NoChrome())
        second = PaneViewController(folder: folders[1], chrome: NoChrome())
        let both = NSSplitViewController()
        both.addSplitViewItem(NSSplitViewItem(viewController: first))
        both.addSplitViewItem(NSSplitViewItem(viewController: second))
        window = OffscreenWindow(showing: both)
        await wait { self.shown(self.first) == ["b", "x", "y"] && self.shown(self.second) == ["w"] }
        window.makeFirstResponder(first.fileViewController?.table)
    }

    func shown(_ pane: PaneViewController) -> [String] {
        (pane.fileViewController as? ListViewController)?.dataSource.rows.names.map(\.display) ?? []
    }

    func selected(_ pane: PaneViewController) -> [String] {
        let list = pane.fileViewController as! ListViewController
        return list.table.selectedRowIndexes.map { list.dataSource.entry(at: $0).name.display }
    }

    func wait(until condition: @MainActor () -> Bool, at place: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("The condition was not met in time", sourceLocation: place)
                return
            }
            try? await Task.sleep(for: .milliseconds(1))
        }
        window.update()
    }

    func press(_ key: TestKey, _ flags: NSEvent.ModifierFlags = []) {
        for pane in [first, second] { (pane.fileViewController as? ListViewController)?.modifierFlags = { flags } }
        window.sendEvent(key.event(flags, in: window))
    }

    func hasFocus(_ pane: PaneViewController) -> Bool {
        window.firstResponder === pane.fileViewController?.table
    }
}

@MainActor
@Suite(.serialized, .tags(.unit, .app), .timeLimit(.minutes(2)))
struct Unit_App_PaneKeyboard {
    private func pane(_ mode: ViewMode, _ letters: String = "abcdefghij") async -> TestPane {
        let pane = TestPane(mode: mode)
        await pane.load(files(letters))
        pane.window.makeFirstResponder(pane.table)
        return pane
    }

    /// The table and the model have to agree.
    private func expect(
        _ pane: TestPane, _ selected: String, anchor: String?, focusRow: String? = nil,
        at place: SourceLocation = #_sourceLocation
    ) {
        #expect(pane.selected.joined() == selected, sourceLocation: place)
        #expect(
            pane.tab.selection
                == Selection(
                    names: Set(selected.map { name(String($0)) }), anchor: anchor.map(name),
                    focusRow: focusRow.map(name)), sourceLocation: place)
        #expect(pane.focusRings == [focusRow].compactMap { $0 }, sourceLocation: place)
    }

    // MARK: - Selecting

    @Test(
        "Arrows move the selection, and ⇧-arrows extend it from the anchor and take it back", arguments: fileViewModes)
    func arrows(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.press(.down)
        expect(pane, "a", anchor: "a")
        pane.press(.down)
        pane.press(.down)
        expect(pane, "c", anchor: "c")
        pane.press(.down, .shift)
        pane.press(.down, .shift)
        expect(pane, "cde", anchor: "c")
        for _ in 0..<3 { pane.press(.up, .shift) }
        expect(pane, "bc", anchor: "c")
        pane.press(.up)
        expect(pane, "a", anchor: "a")
    }

    @Test(
        "⇧-arrows extend from the anchor after a batch was inserted above and after the selection was set elsewhere",
        arguments: fileViewModes)
    func extendAfterBatch(mode: ViewMode) async {
        let pane = TestPane(mode: mode)
        defer { pane.close() }
        let source = ListingFileSystem(InMemoryFileSystem(), batches: [files("klmnopqrst"), files("abcde")])
        pane.tab.listing.list(pane.tab.location.path, on: source)
        await pane.apply { source.release() }
        pane.window.makeFirstResponder(pane.table)
        pane.press(.down)
        pane.press(.down)
        pane.press(.down, .shift)
        expect(pane, "lm", anchor: "l")
        await pane.apply { source.release() }
        pane.press(.down, .shift)
        expect(pane, "lmn", anchor: "l")
        for _ in 0..<4 { pane.press(.up, .shift) }
        expect(pane, "ekl", anchor: "l")

        pane.tab.selection = Selection(names: [name("q"), name("r")], anchor: name("r"))
        await updated()
        pane.press(.up, .shift)
        expect(pane, "pqr", anchor: "r")
    }

    @Test("⇧-arrows scroll to the end that they move", arguments: fileViewModes)
    func extendScrolls(mode: ViewMode) async {
        let pane = TestPane(mode: mode)
        defer { pane.close() }
        await pane.load((100..<400).map { file("n\($0)") })
        pane.window.makeFirstResponder(pane.table)
        pane.press(.down)
        for _ in 0..<100 { pane.press(.down, .shift) }
        #expect(pane.table.selectedRowIndexes == IndexSet(0...100))
        #expect(pane.table.rows(in: pane.table.visibleRect).contains(100))
    }

    @Test(
        "A row chosen by a key stays in view when the row of the old scroll position arrives",
        arguments: ["m", "down"])
    func keyDropsPendingAnchor(key: String) async {
        let pane = TestPane()
        defer { pane.close() }
        pane.tab.scrollAnchor = name("m250")
        let batches = [(100..<200).map { file("m\($0)") }, (200..<400).map { file("m\($0)") }]
        pane.tab.navigate(to: location("elsewhere"))
        await updated()
        pane.tab.goBack()
        let source = ListingFileSystem(InMemoryFileSystem(), batches: batches)
        pane.tab.listing.list(pane.tab.location.path, on: source)
        await pane.apply { source.release() }
        #expect(pane.tab.scrollAnchor == name("m250"))
        pane.window.makeFirstResponder(pane.table)
        pane.press(key == "down" ? .down : .text(key))
        #expect(pane.selected == ["m100"])
        await pane.apply { source.release() }
        #expect(pane.table.numberOfRows == 300)
        #expect(pane.isAtTop)
        #expect(pane.tab.scrollAnchor == nil)
    }

    @Test("⌘A selects every row, also when a menu sends the action", arguments: fileViewModes)
    func selectAll(mode: ViewMode) async {
        let pane = await pane(mode, "abc")
        defer { pane.close() }
        pane.press(.text("a"), .command)
        expect(pane, "abc", anchor: "a")
        pane.press(.down)
        #expect(pane.selected == ["c"])
        #expect(pane.window.firstResponder?.tryToPerform(#selector(NSResponder.selectAll), with: nil) == true)
        expect(pane, "abc", anchor: "a")
    }

    @Test("⌥-arrows move a focus row that keeps the selection, and ⌥↩ toggles it", arguments: fileViewModes)
    func focusRow(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.press(.down)
        pane.press(.return, .option)
        expect(pane, "a", anchor: "a")
        for _ in 0..<3 { pane.press(.down, .option) }
        expect(pane, "a", anchor: "a", focusRow: "d")
        pane.press(.return, .option)
        expect(pane, "ad", anchor: "d", focusRow: "d")
        pane.press(.up, .option)
        expect(pane, "ad", anchor: "d", focusRow: "c")
        pane.press(.enter, .option)
        expect(pane, "acd", anchor: "c", focusRow: "c")
        pane.press(.return, .option)
        expect(pane, "ad", anchor: "d", focusRow: "c")
        pane.press(.down)
        expect(pane, "e", anchor: "e")
    }

    @Test("A second shortcut of a command that only the app carries out does what the menu item does")
    func secondShortcutOfTheApp() async {
        let pane = await pane(.list)
        defer { pane.close() }
        let performed = Recorder<Command>()
        pane.model.onAppCommand = { performed.append($0) }
        let shortcuts = ShortcutsModel(settings: pane.model.settings)
        /// ⌘J and F5, which Finder-like leaves free, after those that it has.
        func addShortcuts(to command: Command) {
            shortcuts.restoreDefaults()
            shortcuts.preset = .finder
            for chord in [KeyChord(.command, "j"), KeyChord([], .function(5))] {
                shortcuts.record(command)
                shortcuts.press(chord)
            }
        }
        let commands: [Command] = [.newWindow, .connections, .settings, .help, .keyboardShortcuts]
        for command in commands {
            addShortcuts(to: command)
            pane.press(.f5)
        }
        #expect(performed.values == commands)
        addShortcuts(to: .showTransfers)
        pane.press(.f5)
        #expect(pane.model.bottomPanel.tab == .transfers && pane.model.bottomPanelHasFocus)
    }

    @Test(
        "In the Commander-like preset Space and Insert mark the row and go to the next, and an arrow selects one again",
        arguments: fileViewModes, [TestKey.space, .help])
    func markRows(mode: ViewMode, key: TestKey) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.model.settings.shortcutPreset = .commander
        for _ in 0..<3 { pane.press(key) }
        expect(pane, "abc", anchor: "c", focusRow: "d")
        pane.press(.down, .option)
        pane.press(key)
        expect(pane, "abce", anchor: "e", focusRow: "f")
        pane.press(.up, .option)
        pane.press(key)
        expect(pane, "abc", anchor: "c", focusRow: "f")
        pane.press(.down)
        #expect(pane.tab.selection.names.count == 1 && pane.tab.selection.focusRow == nil)
        // The row that the arrow has chosen is the first of the next marks.
        let chosen = pane.tab.selection.names
        pane.press(key)
        #expect(pane.tab.selection.names == chosen && pane.tab.selection.focusRow != nil)
        pane.press(key)
        #expect(pane.tab.selection.names.count == 2 && pane.tab.selection.names.isSuperset(of: chosen))
    }

    @Test(
        "The focus row scrolls into view, keeps its ring through a batch, and has it only in the active pane",
        arguments: fileViewModes)
    func focusRing(mode: ViewMode) async {
        let pane = TestPane(mode: mode)
        defer { pane.close() }
        let many = (100..<400).map { file("n\($0)") }
        let source = ListingFileSystem(InMemoryFileSystem(), batches: [many, files("abc")])
        pane.tab.listing.list(pane.tab.location.path, on: source)
        await pane.apply { source.release() }
        pane.window.makeFirstResponder(pane.table)
        pane.press(.up, .option)
        #expect(pane.focusRings == ["n399"])
        #expect(pane.table.rows(in: pane.table.visibleRect).contains(299))
        await pane.apply { source.release() }
        #expect(pane.focusRings == ["n399"])

        pane.model.activePane = .second
        await updated()
        #expect(pane.focusRings == [])
        pane.model.activePane = .first
        await updated()
        #expect(pane.focusRings == ["n399"])

        // Views of rows that come into view again are reused ones.
        pane.table.scrollRowToVisible(0)
        #expect(!pane.focusRings.contains { $0 != "n399" })
        pane.table.scrollRowToVisible(302)
        #expect(pane.focusRings == ["n399"])
    }

    @Test("The ring is drawn in the row")
    func ringIsDrawn() throws {
        func picture(isFocusRow: Bool) throws -> NSBitmapImageRep {
            let row = ListRowView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
            row.isFocusRow = isFocusRow
            let picture = try #require(row.bitmapImageRepForCachingDisplay(in: row.bounds))
            row.cacheDisplay(in: row.bounds, to: picture)
            return picture
        }
        let (with, without) = (try picture(isFocusRow: true), try picture(isFocusRow: false))
        let scale = with.pixelsWide / 100
        // The middle of the upper edge, and the middle of the row.
        #expect(with.colorAt(x: 50 * scale, y: scale) != without.colorAt(x: 50 * scale, y: scale))
        #expect(with.colorAt(x: 50 * scale, y: 12 * scale) == without.colorAt(x: 50 * scale, y: 12 * scale))
    }

    // MARK: - Commands

    @Test("Edit actions of a menu are enabled as their commands are", arguments: fileViewModes)
    func editActions(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        func isEnabled(_ action: String) -> Bool {
            pane.table.validateUserInterfaceItem(
                NSMenuItem(title: "", action: NSSelectorFromString(action), keyEquivalent: ""))
        }
        #expect(isEnabled("selectAll:"))
        for action in ["cut:", "copy:", "paste:", "delete:", "undo:", "redo:"] {
            #expect(pane.table.responds(to: NSSelectorFromString(action)), "\(action)")
            #expect(!isEnabled(action), "\(action)")
        }
    }

    @Test("Undo and Redo of the Edit menu say what they would do")
    func undoTitles() {
        let actions = FileViewActions()
        var offer: UndoOffer?
        actions.undoOffer = { _ in offer }
        func title(_ action: String) -> String {
            let item = NSMenuItem(title: "old", action: NSSelectorFromString(action), keyEquivalent: "")
            _ = actions.validate(item)
            return item.title
        }
        #expect(title("undo:") == "Undo" && title("redo:") == "Redo" && title("copy:") == "old")
        for (kind, count, end) in [
            (UndoOffer.Kind.move, 1, "Move of 1 Item"), (.move, 3, "Move of 3 Items"), (.rename, 1, "Rename"),
            (.rename, 2, "Rename of 2 Items"), (.trash, 1, "Move of 1 Item to Trash"),
            (.trash, 2, "Move of 2 Items to Trash"),
        ] {
            offer = UndoOffer(kind: kind, count: count)
            #expect(title("undo:") == "Undo " + end && title("redo:") == "Redo " + end)
        }
    }

    /// Otherwise a text field would show the title of the last undo of files.
    @Test("The window gives the two items the titles of its text again")
    func textTitles() {
        let window = OffscreenWindow(showing: NSViewController())
        defer { window.close() }
        let item = NSMenuItem(title: "Undo Move of 3 Items", action: NSSelectorFromString("undo:"), keyEquivalent: "")
        #expect(!window.validateMenuItem(item))
        #expect(item.title == "Undo")
    }

    /// Journey 2 of testing.md section 11.
    @Test("↓, ⌘↓, ⌘↑ and ⇥ select, open, go back up and switch the pane")
    func journey() async throws {
        let panes = try await Panes()
        defer { panes.window.close() }
        panes.press(.down)
        #expect(panes.selected(panes.first) == ["b"])
        panes.press(.down, .command)
        #expect(panes.model.pane(.first).currentTab.location == location("a", "b"))
        await panes.wait { panes.shown(panes.first) == ["inner"] }
        panes.press(.up, .command)
        await panes.wait { panes.shown(panes.first) == ["b", "x", "y"] }
        #expect(panes.selected(panes.first) == ["b"])

        panes.press(.tab)
        #expect(panes.model.activePane == .second)
        // At once, before the focus has moved.
        panes.press(.down)
        await panes.wait { panes.hasFocus(panes.second) && panes.selected(panes.second) == ["w"] }
        panes.press(.down)
        panes.press(.text("w"))
        #expect(panes.selected(panes.second) == ["w"])
        #expect(panes.selected(panes.first) == ["b"])
        panes.press(.tab)
        await panes.wait { panes.hasFocus(panes.first) }
        #expect(panes.model.activePane == .first)
    }

    @Test("While a text field has the focus the keys are its own, and the focus stays there when the pane changes")
    func textField() async throws {
        let panes = try await Panes()
        defer { panes.window.close() }
        panes.first.goToFolder()
        let editor = try #require(panes.first.pathBar.field.currentEditor())
        #expect(panes.window.firstResponder === editor)
        editor.string = ""
        for (key, flags) in [
            (TestKey.text("x"), NSEvent.ModifierFlags()), (.space, []), (.down, []), (.down, .shift), (.down, .option),
            (.up, .option), (.return, .option),
        ] {
            panes.press(key, flags)
        }
        #expect(editor.string.contains("x "))
        #expect(panes.model.pane(.first).currentTab.selection == Selection())
        #expect(panes.model.activePane == .first)

        panes.model.activePane = .second
        await updated()
        #expect(panes.window.firstResponder === editor)
        panes.model.activePane = .first
        await updated()
        panes.press(.tab)
        #expect(panes.model.activePane == .first)
    }

    @Test("Esc and ⌘. leave a folder that is being read", arguments: ["escape", "period", "action"], fileViewModes)
    func cancel(key: String, mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.tab.navigate(to: location("slow"))
        await updated()
        pane.tab.listing.list(path("slow"), on: ListingFileSystem(InMemoryFileSystem(), batches: [[]]))
        #expect(pane.tab.listing.state == .loading)
        switch key {
        case "escape": pane.press(.escape)
        case "period": pane.press(.text("."), .command)
        default: pane.table.cancelOperation(nil)
        }
        #expect(pane.tab.location.path == .root)
    }

    @Test(
        "Esc with nothing to cancel goes on to the next responder", arguments: [TestKey.escape, .text(".")],
        fileViewModes)
    func cancelNothing(key: TestKey, mode: ViewMode) async {
        final class Catcher: NSResponder {
            var count = 0
            override func cancelOperation(_ sender: Any?) { count += 1 }
        }
        let pane = await pane(mode)
        defer { pane.close() }
        let catcher = Catcher()
        pane.controller.scrollView.nextResponder = catcher
        pane.press(key, key.isText ? .command : [])
        #expect(catcher.count == 1)
    }

    @Test("A navigation that the table has not shown yet makes ⇧-arrows do nothing", arguments: fileViewModes)
    func staleRows(mode: ViewMode) async {
        let pane = await pane(mode)
        defer { pane.close() }
        pane.tab.navigate(to: location("x"))
        pane.press(.down, .shift)
        #expect(pane.tab.selection == Selection())
    }

    // MARK: - Chords

    @Test("Key events become chords")
    func chords() {
        let window = OffscreenWindow(
            showing: ListViewController(tab: TabModel(location: location()), window: Self.model))
        defer { window.close() }
        for (key, flags, chord) in [
            (TestKey.tab, NSEvent.ModifierFlags(), "tab"), (.tab, .shift, "shift+tab"),
            (.tab, [.option, .shift], "opt+shift+tab"), (.space, [], "space"), (.return, [], "return"),
            (.enter, [], "return"), (.help, [], "insert"), (.escape, [], "escape"), (.f5, .shift, "shift+f5"),
            (.up, .option, "opt+up"), (.up, [.command, .capsLock], "cmd+up"),
            (.text("A"), [.shift, .command], "shift+cmd+a"),
            (.text("."), .command, "cmd+."), (.text("s"), [.control, .command], "ctrl+cmd+s"),
        ] {
            #expect(KeyChord(key.event(flags, in: window))?.description == chord)
        }
        #expect(KeyChord(TestKey.text("").event(in: window)) == nil)
    }

    private static var model: WindowModel {
        WindowModel(
            first: PaneModel(tab: TabModel(location: location())),
            second: PaneModel(tab: TabModel(location: location())))
    }
}
