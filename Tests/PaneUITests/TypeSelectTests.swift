import AppCore
import AppKit
import TestSupport
import Testing
import VFS

@testable import PaneUI

private func file(_ text: String) -> Entry {
    Entry(name: name(text), kind: .file, size: 1, isHidden: false, backendSpecific: [:])
}

@MainActor
@Suite(.serialized, .tags(.unit, .app))
struct Unit_App_TypeSelect {
    private func pane(_ mode: ViewMode, _ names: String...) async -> TestPane {
        let pane = TestPane(mode: mode)
        await pane.load(names.map(file))
        pane.window.makeFirstResponder(pane.table)
        return pane
    }

    @Test("Typed characters select the first name in display order that starts with them", arguments: fileViewModes)
    func prefix(mode: ViewMode) async {
        let pane = await pane(mode, "alpha", "beta", "berry", "bench", "zeta")
        defer { pane.close() }
        for (text, selected) in [("b", "bench"), ("e", "bench"), ("r", "berry"), ("x", "berry"), ("y", "berry")] {
            pane.press(.text(text))
            #expect(pane.selected == [selected])
            #expect(pane.tab.selection == Selection(names: [name(selected)], anchor: name(selected)))
        }
        // In the other order another name is the first.
        pane.tab.sort.ascending = false
        await pane.wait { pane.controller.dataSource.rows.names.first == name("zeta") }
        pane.press(.text("b"), at: 5)
        #expect(pane.selected == ["beta"])
    }

    @Test("After 1 s without a key the next one begins a new text", arguments: fileViewModes)
    func pause(mode: ViewMode) async {
        let pane = await pane(mode, "alpha", "beta", "bz", "zeta")
        defer { pane.close() }
        pane.press(.text("b"), at: 10)
        pane.press(.text("z"), at: 10.99)
        #expect(pane.selected == ["bz"])
        pane.press(.text("z"), at: 11.98)
        #expect(pane.selected == ["bz"], "Each key starts the second anew, and bzz is no name")
        pane.press(.text("z"), at: 12.98)
        #expect(pane.selected == ["zeta"])
    }

    @Test(
        "Case, diacritics and special letters are ignored, and digits count as text",
        arguments: [
            ("É", "eclair"), ("sma", "Småland"), ("SMÅ", "Småland"), ("oe", "Œuvre"), ("œu", "Œuvre"),
            ("cafe b", "Cafe\u{301} bar"), ("1", "10"), ("日", "日本"), ("strass", "Straße"),
            ("ก", "กิน"), ("क", "किताब"), ("한", "\u{1112}\u{1161}\u{11AB}글"),
        ], fileViewModes)
    func folding(text: (typed: String, selected: String), mode: ViewMode) async {
        let pane = await pane(
            mode, "eclair", "Småland", "Œuvre", "Cafe\u{301} bar", "10", "日本", "Straße", "กิน", "किताब",
            "\u{1112}\u{1161}\u{11AB}글")
        defer { pane.close() }
        pane.press(.text(text.typed))
        #expect(pane.selected == [text.selected])
    }

    @Test("A space belongs to the name that is being typed, but does not begin one", arguments: fileViewModes)
    func space(mode: ViewMode) async {
        let pane = await pane(mode, " x", "my car", "my dog")
        defer { pane.close() }
        pane.press(.space, at: 1)
        #expect(pane.selected == [])
        for key in [TestKey.text("m"), .text("y"), .space, .text("d")] { pane.press(key, at: 2) }
        #expect(pane.selected == ["my dog"])
    }

    @Test(
        "Characters with ⌘ or ⌃, and keys that type no text, select nothing; ⇧ and ⌥ type text",
        arguments: fileViewModes)
    func modifiers(mode: ViewMode) async {
        let pane = await pane(mode, "alpha", "beta")
        defer { pane.close() }
        pane.press(.text("b"), .command)
        pane.press(.text("b"), .control)
        pane.press(.text(""))
        pane.press(.f5)
        #expect(pane.selected == [])
        pane.press(.text("B"), .shift)
        #expect(pane.selected == ["beta"])
        pane.press(.text("å"), .option, at: 5)
        #expect(pane.selected == ["alpha"])
    }

    @Test("It works while the folder is still being read, and scrolls to the row", arguments: fileViewModes)
    func partial(mode: ViewMode) async {
        let pane = TestPane(mode: mode)
        defer { pane.close() }
        _ = await pane.list([(0..<300).map { file("m\($0)") }, [file("zeta")]])
        #expect(pane.tab.listing.state == .partial(count: 301))
        pane.window.makeFirstResponder(pane.table)
        pane.press(.text("z"))
        #expect(pane.selected == ["zeta"])
        #expect(pane.table.rows(in: pane.table.visibleRect).contains(300))
    }

    @Test("An arrow, a command and a click end the text", arguments: fileViewModes)
    func otherKeys(mode: ViewMode) async {
        let pane = await pane(mode, "alpha", "b x", "beta", "eta")
        defer { pane.close() }
        pane.press(.text("b"))
        pane.press(.down)
        pane.press(.text("e"))
        #expect(pane.selected == ["eta"], "Not beta")
        pane.press(.text("b"), at: 5)
        pane.press(.down, .option, at: 5)
        pane.press(.space, at: 5)
        #expect(pane.selected == ["b x"])
        pane.press(.text("e"), at: 5)
        #expect(pane.selected == ["eta"])
    }

    @Test("A navigation ends the text")
    func navigation() async {
        let pane = await pane(.list, "beta")
        defer { pane.close() }
        pane.press(.text("b"))
        pane.tab.navigate(to: Location(fileSystem: .local, path: path("x")))
        pane.press(.text("b"))
        #expect(pane.tab.selection.names == [], "The rows are those of the old folder")
        await pane.load([file("beta"), file("eta")])
        pane.press(.text("e"))
        #expect(pane.selected == ["eta"])
    }
}
