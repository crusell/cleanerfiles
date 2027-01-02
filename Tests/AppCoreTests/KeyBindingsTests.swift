import Foundation
import TestSupport
import Testing

@testable import AppCore

@Suite(.tags(.unit, .app))
struct Unit_App_KeyBindings {
    @Test("The Cleaner preset is the table of ui.md section 3.1, chord for chord")
    func cleanerPreset() throws {
        var expected: [Command: Set<KeyChord>] = [:]
        for row in try CommandRow.documented() {
            for (item, chords) in zip(row.items, row.chords) where !chords.isEmpty {
                let command = try #require(CommandRow.commands[item]?.first, "\(item)")
                expected[command] = Set(chords)
            }
        }
        #expect(expected.count == 76)
        #expect(KeyBindingTable.cleaner.bindings.mapValues(Set.init) == expected)
    }

    @Test("No chord is bound twice")
    func unique() {
        let chords = KeyBindingTable.cleaner.bindings.values.flatMap { $0 }
        #expect(Set(chords).count == chords.count)
    }

    @Test("A chord finds its command, and a command its chords, the one to show first")
    func lookup() {
        let table = KeyBindingTable.cleaner
        #expect(table.command(for: KeyChord(.command, "y")) == .quickLook)
        #expect(table.command(for: KeyChord(.option, .up)) == .moveFocusRowUp)
        #expect(table.command(for: KeyChord([.command, .shift], "y")) == nil)
        #expect(
            table.chords(for: .newFolder) == [
                KeyChord([.shift, .command], "n"), KeyChord([], .function(7)),
            ])
        #expect(table.chords(for: .share) == [])
    }

    @Test("Every default chord survives being stored as text")
    func roundTrip() {
        for chord in KeyBindingTable.cleaner.bindings.values.flatMap({ $0 }) {
            #expect(KeyChord(chord.description) == chord, "\(chord)")
        }
    }

    @Test(
        "Chords as text",
        arguments: [
            ("ctrl+cmd+p", KeyChord([.control, .command], "p")),
            ("ctrl+opt+shift+cmd+up", KeyChord([.control, .option, .shift, .command], .up)),
            ("cmd+plus", KeyChord(.command, "+")),
            ("cmd+ö", KeyChord(.command, "ö")),
            ("f12", KeyChord([], .function(12))),
            ("space", KeyChord([], .space)),
        ])
    func text(text: String, chord: KeyChord) {
        #expect(chord.description == text)
        #expect(KeyChord(text) == chord)
    }

    @Test("Modifiers may come in any order, and letters in either case")
    func lenient() {
        #expect(KeyChord("cmd+ctrl+P") == KeyChord([.control, .command], "p"))
    }

    @Test(
        "Anything else is no chord",
        arguments: [
            "", "cmd", "cmd+", "+p", "cmd++", "cmd+pp", "p+cmd", "cmd+cmd+p", "hyper+p", "f0", "f36", "cmd+ ", "cmd+\n",
        ])
    func invalid(text: String) {
        #expect(KeyChord(text) == nil)
    }

    @Test(
        "Chords that macOS owns cannot be recorded",
        arguments: [
            "ctrl+up", "ctrl+down", "ctrl+space", "ctrl+cmd+d", "opt+cmd+m", "ctrl+f6", "ctrl+shift+f6", "cmd+tab",
            "cmd+space", "cmd+q", "cmd+h",
        ])
    func reserved(text: String) throws {
        #expect(try #require(KeyChord(text)).isReservedBySystem)
    }

    @Test("Of the defaults, only Hide and Quit are reserved")
    func reservedDefaults() {
        let reserved = KeyBindingTable.cleaner.bindings.filter { $0.value.contains(where: \.isReservedBySystem) }
        #expect(Set(reserved.keys) == [.hide, .quit])
    }

    // MARK: - The presets

    private func chords(_ texts: String...) throws -> [KeyChord] { try texts.map { try #require(KeyChord($0)) } }

    /// What a preset has that the Cleaner preset has not, and the other way round.
    private func changed(_ preset: ShortcutPreset) -> [Command: [KeyChord]] {
        let (table, cleaner) = (preset.table, KeyBindingTable.cleaner)
        return Set(table.bindings.keys).union(cleaner.bindings.keys).reduce(into: [:]) { changed, command in
            if table.chords(for: command) != cleaner.chords(for: command) {
                changed[command] = table.chords(for: command)
            }
        }
    }

    @Test("Finder-like is Cleaner without the bare function keys F2 to F8")
    func finderPreset() throws {
        #expect(
            try changed(.finder) == [
                .rename: chords("return"), .quickLook: chords("space", "cmd+y"), .editInExternalEditor: [],
                .copyToOtherPane: [], .moveToOtherPane: [], .newFolder: chords("shift+cmd+n"),
                .trashOrDelete: chords("cmd+delete"),
            ])
        #expect(ShortcutPreset.finder.table.chords(for: .prepareCopyToOtherPane) == (try chords("shift+f5")))
    }

    @Test("Commander-like has every row of its table in ui.md section 3.3")
    func commanderPreset() throws {
        #expect(
            try changed(.commander) == [
                .toggleFocusRowAndMoveDown: chords("space", "insert"), .quickLook: chords("f3", "cmd+y"),
                .open: chords("cmd+down", "return"), .rename: chords("f2"),
                .enclosingFolder: chords("cmd+up", "delete"),
            ])
        let table = ShortcutPreset.commander.table
        #expect(
            try ["f5", "f6", "f7", "f8", "tab"].map { table.command(for: try chords($0)[0]) }
                == [.copyToOtherPane, .moveToOtherPane, .newFolder, .trashOrDelete, .switchPane])
    }

    // MARK: - The user's own

    @Test("The table is the preset with the overrides on top, and an empty one takes the shortcut away")
    func overlay() throws {
        for preset in ShortcutPreset.allCases {
            let reload = try chords("f9", "cmd+j")
            let table = KeyBindingTable(preset, overrides: [.reload: reload, .find: []])
            #expect(table.chords(for: .reload) == reload && table.command(for: reload[1]) == .reload)
            #expect(table.chords(for: .find).isEmpty)
            #expect(table.command(for: try chords("cmd+r")[0]) == nil)
            let others = preset.table.bindings.filter { ![.reload, .find].contains($0.key) }
            #expect(table.bindings.filter { $0.key != .reload } == others)
        }
    }

    @Test("A chord of an override is taken from the command that has it in the preset")
    func overrideWins() throws {
        let table = KeyBindingTable(.cleaner, overrides: [.reload: try chords("f3")])
        #expect(table.command(for: try chords("f3")[0]) == .reload)
        #expect(table.chords(for: .quickLook) == (try chords("space", "cmd+y")))
        // Only written by hand.
        let twice = KeyBindingTable(.cleaner, overrides: [.reload: try chords("f9"), .back: try chords("f9")])
        #expect(twice.command(for: try chords("f9")[0]) == .back && twice.chords(for: .reload).isEmpty)
    }

    @Test(
        "Keys that type, select or belong to macOS cannot be recorded",
        arguments: [
            ("a", false), ("shift+a", false), ("opt+a", false), ("cmd+a", false), ("cmd+j", true), ("ctrl+a", true),
            ("up", false), ("shift+down", false), ("opt+left", true), ("cmd+c", false), ("cmd+q", false),
            ("shift+cmd+/", false), ("space", true), ("insert", true), ("delete", true), ("f9", true), ("tab", true),
            ("opt+cmd+t", false), ("ctrl+cmd+f", false), ("escape", false), ("cmd+.", false), ("shift+escape", true),
        ])
    func recordable(text: String, canBeRecorded: Bool) throws {
        #expect(try chords(text)[0].canBeRecorded == canBeRecorded)
    }

    @Test("A character that cannot be stored cannot be recorded")
    func vowelSign() {
        #expect(!KeyChord(.command, .character("\u{E31}")).canBeRecorded)
    }
}

/// Settings › Shortcuts, without its view.
@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_ShortcutSettings {
    private let defaults: UserDefaults
    private let settings: SettingsModel
    private let model: ShortcutsModel

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "cfm-shortcuts-\(UUID().uuidString)"))
        settings = SettingsModel(defaults)
        model = ShortcutsModel(settings: settings)
    }

    private func chord(_ text: String) -> KeyChord { KeyChord(text)! }
    private func shown(_ command: Command) -> [String] { settings.shortcuts.chords(for: command).map(\.description) }

    @Test("A free chord is recorded in the place of another, or as one more, and stored as text")
    func record() {
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("f9"))
        #expect(model.recording == nil && shown(.reload) == ["f9"])
        model.record(.reload)
        model.press(chord("cmd+j"))
        #expect(shown(.reload) == ["f9", "cmd+j"])
        #expect(
            defaults.dictionary(forKey: "shortcuts.overrides") as? [String: [String]] == ["go.reload": ["f9", "cmd+j"]])
        #expect(SettingsModel(defaults).shortcuts == settings.shortcuts)
    }

    @Test("A used chord says by what, and changes nothing before it is confirmed")
    func conflict() {
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("f3"))
        #expect(model.recording?.problem == .used(chord("f3"), by: .quickLook))
        #expect(settings.shortcutOverrides.isEmpty)
        model.replace()
        #expect(model.recording == nil && shown(.reload) == ["f3"] && shown(.quickLook) == ["space", "cmd+y"])

        // From a command that the user has changed.
        model.record(.find)
        model.press(chord("f3"))
        #expect(model.recording?.problem == .used(chord("f3"), by: .reload))
        model.replace()
        #expect(shown(.find) == ["cmd+f", "f3"] && shown(.reload).isEmpty)
    }

    @Test("Another chord can be pressed after a conflict, and Cancel keeps everything")
    func afterConflict() {
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("f3"))
        model.cancel()
        model.replace()
        #expect(model.recording == nil && settings.shortcutOverrides.isEmpty)
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("f3"))
        model.press(chord("f9"))
        #expect(shown(.reload) == ["f9"] && shown(.quickLook).contains("f3"))
    }

    @Test("A chord of macOS is refused, and recording goes on")
    func reserved() {
        model.record(.reload)
        for text in ["cmd+space", "cmd+h", "cmd+c", "a"] {
            model.press(chord(text))
            #expect(model.recording?.problem == .cannotBeUsed(chord(text)))
            model.replace()
        }
        #expect(settings.shortcutOverrides.isEmpty)
        model.press(chord("f9"))
        #expect(shown(.reload) == ["cmd+r", "f9"])
    }

    @Test("⇧ and a sign are the same key press as the sign with ⇧ in it")
    func shiftedSign() {
        // ⌘+ on a US keyboard.
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("shift+cmd+="), typed: chord("cmd+plus"))
        #expect(model.recording?.problem == .used(chord("cmd+plus"), by: .bigger))
        model.replace()
        #expect(shown(.reload) == ["shift+cmd+="] && shown(.bigger) == ["cmd+="])
        // The Help menu.
        model.record(.reload)
        model.press(chord("shift+cmd+/"), typed: chord("cmd+?"))
        #expect(model.recording?.problem == .cannotBeUsed(chord("shift+cmd+/")))
    }

    @Test("A shortcut can be taken away, and what is as in the preset again is not stored")
    func remove() {
        #expect(!model.canRestore)
        model.remove(chord("cmd+r"), of: .reload)
        #expect(model.canRestore && shown(.reload).isEmpty && settings.shortcutOverrides == [.reload: []])
        model.record(.reload)
        model.press(chord("cmd+r"))
        #expect(shown(.reload) == ["cmd+r"] && settings.shortcutOverrides.isEmpty)
    }

    @Test("The overrides stay when the preset changes, and Restore Defaults takes back both")
    func restore() {
        settings.shortcutPreset = .commander
        model.record(.reload, replacing: chord("cmd+r"))
        model.press(chord("f9"))
        settings.shortcutPreset = .finder
        #expect(shown(.reload) == ["f9"] && shown(.copyToOtherPane).isEmpty)
        #expect(defaults.string(forKey: "shortcuts.preset") == "finder")
        model.restoreDefaults()
        #expect(settings.shortcuts == .cleaner && settings.shortcutPreset == .cleaner)
        #expect(SettingsModel(defaults).shortcuts == .cleaner)
    }

    @Test("Another preset ends the recording, also with a conflict")
    func presetWhileRecording() {
        model.record(.copyToOtherPane, replacing: chord("f5"))
        #expect(model.takesKeys)
        model.press(chord("f3"))
        #expect(!model.takesKeys)
        model.preset = .finder
        #expect(model.recording == nil && settings.shortcutPreset == .finder)
        model.replace()
        #expect(settings.shortcutOverrides.isEmpty)
    }

    @Test("A command that works without a window leaves a key that types or edits to the other window")
    func elsewhere() {
        for (text, isEnabled) in [
            ("delete", false), ("space", false), ("opt+return", false), ("cmd+delete", false), ("ctrl+d", false),
            ("cmd+j", true), ("f9", true), ("ctrl+`", true),
        ] {
            settings.shortcutOverrides = [.closeWindow: [chord(text)]]
            #expect(settings.menuStateElsewhere(of: .closeWindow).isEnabled == isEnabled, "\(text)")
        }
    }

    @Test("⌃ with a letter edits text, so it gives no command there")
    func controlLetter() {
        #expect(chord("ctrl+d").isNeeded(by: .text) && !chord("ctrl+d").isNeeded(by: .fileView))
        #expect(!chord("ctrl+cmd+p").isNeeded(by: .text) && !chord("ctrl+`").isNeeded(by: .text))
    }

    @Test("Of what is stored, only what does not fit is left out")
    func damaged() {
        defaults.set("emacs", forKey: "shortcuts.preset")
        defaults.set(
            [
                "go.reload": ["f9"], "go.nowhere": ["f10"], "edit.find": ["cmd+nokey"], "edit.copy": ["f11"],
                "go.back": ["cmd+q"], "go.forward": "f12",
            ] as [String: Any], forKey: "shortcuts.overrides")
        let settings = SettingsModel(defaults)
        #expect(settings.shortcutPreset == .cleaner)
        #expect(settings.shortcutOverrides == [.reload: [chord("f9")]])
    }
}
