import AppKit
import TestSupport
import Testing
import VFS

@testable import AppCore
@testable import AppUI

/// The panel is never put on the screen.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_PalettePanel {
    private let fixture: ConnectionsFixture
    /// Without a hosting view, which would give it the size of its content later.
    private let parent = NSWindow(
        contentRect: NSRect(x: 100, y: 100, width: 900, height: 700), styleMask: .titled, backing: .buffered,
        defer: true)
    private let presenter: PalettePresenter

    private var window: WindowModel { fixture.window.model }

    init() async throws {
        fixture = try await ConnectionsFixture()
        NSApplication.shared.setActivationPolicy(.prohibited)
        parent.isReleasedWhenClosed = false
        presenter = PalettePresenter(window: fixture.window, parent: { [parent] in parent }, show: { _, _ in })
    }

    /// Opens it with the command, as the menu does.
    private func opened(_ text: String) throws -> (panel: PalettePanel, model: PaletteModel) {
        window.perform(.commandPalette)
        let open = try #require(presenter.open)
        open.model.text = text
        return open
    }

    @Test("The command opens it 110 points below the top of its window and 600 wide, and closes it again")
    func toggle() async throws {
        let panel = try opened("hid").panel
        #expect(window.hasPalette && panel.canBecomeKey && !panel.canBecomeMain)
        try await wait("The height of the results") { panel.frame.height > 120 }
        #expect(panel.frame.width == 600 && abs(panel.frame.midX - parent.frame.midX) < 1)
        #expect(panel.frame.maxY == parent.frame.maxY - 110)
        window.perform(.commandPalette)
        #expect(presenter.open == nil && !window.hasPalette)
    }

    @Test("Type hid and press Return: that shows the hidden files and closes the palette")
    func hiddenFiles() throws {
        let (panel, model) = try opened("hid")
        #expect(model.selected?.title == "Show Hidden Files")
        panel.pressReturn()
        #expect(window.showsHiddenFiles && presenter.open == nil && !window.hasPalette)
    }

    @Test("Esc and a click outside close it")
    func closing() throws {
        try opened("").panel.pressEscape()
        #expect(presenter.open == nil)
        let panel = try opened("").panel
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: panel)
        #expect(presenter.open == nil && !window.hasPalette)
    }

    @Test("A sheet on its window closes it")
    func sheet() throws {
        let (panel, _) = try opened("hid")
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: NSWindow())
        #expect(presenter.open?.panel === panel)
        NotificationCenter.default.post(name: NSWindow.willBeginSheetNotification, object: parent)
        #expect(presenter.open == nil)
        #expect(!window.hasPalette)
    }

    @Test("↓ and ↑ move, ⌘2 runs the second result, and other keys are for the field")
    func keys() throws {
        let (panel, model) = try opened("show")
        let titles = model.groups.flatMap(\.items).map(\.title)
        panel.press("\u{F701}", keyCode: 125, modifiers: [.function, .numericPad])
        #expect(model.selected?.title == titles[1])
        panel.press("\u{F700}", keyCode: 126, modifiers: [.function, .numericPad])
        #expect(model.selected?.title == titles[0])
        panel.press("a", keyCode: 0)
        #expect(presenter.open != nil)
        model.text = "hidden files"
        panel.press("2", keyCode: 19, modifiers: .command)
        #expect(presenter.open != nil, "There is no second one")
        panel.press("1", keyCode: 18, modifiers: .command)
        #expect(presenter.open == nil && window.showsHiddenFiles)
    }

    private func key(
        _ characters: String, _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false,
        type: NSEvent.EventType = .keyDown
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: keyCode)!
    }

    @Test("A held key acts once, also after the palette has closed; only the arrows repeat")
    func heldKeys() throws {
        let (panel, model) = try opened("show")
        #expect(panel.onKey?(key("\r", 36, isRepeat: true)) == true && presenter.open != nil)
        #expect(panel.onKey?(key("p", 35, [.command, .shift], isRepeat: true)) == true && presenter.open != nil)
        #expect(panel.onKey?(key("a", 0, isRepeat: true)) == false, "Typing repeats")
        let first = model.selected
        #expect(panel.onKey?(key("\u{F701}", 125, [.function, .numericPad], isRepeat: true)) == true)
        #expect(model.selected != first)

        let held = HeldKey()
        held.wait()
        #expect(held.passes(key("\r", 36, isRepeat: true)) == false)
        #expect(held.passes(key("\r", 36, type: .keyUp)) == true)
        #expect(held.passes(key("\r", 36, isRepeat: true)) == true, "Of a later press")
    }

    @Test("⌘ with a key of the number row counts on a layout where the digits need ⇧")
    func digitsWithShift() throws {
        let (panel, _) = try opened("hidden files")
        panel.press("&", keyCode: 18, modifiers: .command)
        #expect(presenter.open == nil && window.showsHiddenFiles)
    }

    @Test("Names and paths cannot reorder their row")
    func names() {
        let item = PaletteModel.Item(
            id: .command(.go(Location(fileSystem: .local, path: .root))), title: "a\u{202E}b", detail: "/a\u{202E}b")
        #expect(PaletteRow.title(of: item) == VisibleName.isolated("a\u{202E}b"))
        #expect(PaletteRow.trailing(of: item) == VisibleName.isolated("/a\u{202E}b"))
        #expect(!PaletteRow.label(of: item).contains("\u{202E}"))
    }

    @Test("⌘↩ runs in the other pane")
    func otherPane() throws {
        let (panel, _) = try opened("new tab")
        panel.press("\r", keyCode: 36, modifiers: .command)
        #expect(window.panes.second.tabs.count == 2 && window.panes.first.tabs.count == 1)
    }

    @Test("The rows have the title with the shortcut, or with the reason of a disabled command")
    func rows() async throws {
        let panel = try opened("hidden files").panel
        try await wait("The command") { panel.elements.hasButton("Show Hidden Files, ⇧⌘.") }
        #expect(panel.elements.texts.contains("Commands"))
        presenter.open?.model.text = "back"
        try await wait("The reason") { panel.elements.texts.contains("Back, No earlier folder") }
        presenter.open?.model.text = "xyzzy"
        try await wait("No results") { panel.elements.texts.contains("No Matches") }
    }

    @Test("Commands are named as in the menus, those of a submenu after its name")
    func titles() {
        #expect(Command.sortBy(.name).title(in: window, submenu: "view.sortBy") == "Sort By: Name")
        for command in Command.ofSystem { #expect(!command.title.hasPrefix("command."), "\(command)") }
    }

    @Test("With less transparency the surface is opaque and has a border")
    func background() {
        let glass = PaletteBackground(NSView(), isReduced: { false })
        #expect(glass.subviews.first is NSGlassEffectView)
        let box = PaletteBackground(NSView(), isReduced: { true }).subviews.first as? NSBox
        #expect(box?.fillColor.alphaComponent == 1 && box?.borderWidth == 1)
    }
}
