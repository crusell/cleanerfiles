import AppCore
import Testing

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
}
