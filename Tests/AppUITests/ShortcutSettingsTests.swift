import AppCore
import AppKit
import SwiftUI
import TestSupport
import Testing

@testable import AppUI

/// Settings › Shortcuts, in windows that are never ordered in. What is recorded is in `Unit_App_ShortcutSettings`.
@MainActor
@Suite(.tags(.unit, .app), .timeLimit(.minutes(1)))
struct Unit_App_ShortcutsTab {
    private let settings = SettingsModel()

    private func key(
        _ text: String, _ flags: NSEvent.ModifierFlags = [], code: UInt16 = 0, isRepeat: Bool = false
    ) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 1, windowNumber: 0, context: nil,
                characters: text, charactersIgnoringModifiers: text, isARepeat: isRepeat, keyCode: code))
    }

    @Test("The list has every command with a name and its shortcuts once, by menu")
    func sections() {
        let sections = ShortcutSection.all(matching: "", settings.shortcuts)
        let commands = sections.flatMap(\.commands)
        #expect(sections.map(\.id) == ["app", "file", "edit", "view", "go", "server", "window", "help", "context"])
        #expect(Set(commands).count == commands.count)
        #expect(Set(KeyBindingTable.cleaner.bindings.keys).isSubset(of: commands))
        for command in commands { #expect(command.title != "command.\(command.id)") }
    }

    @Test("The search finds a command by its name and by its shortcut")
    func search() {
        let shortcuts = settings.shortcuts
        #expect(ShortcutSection.all(matching: "swap", shortcuts).flatMap(\.commands) == [.swapPanes])
        #expect(ShortcutSection.all(matching: "⌘U", shortcuts).flatMap(\.commands) == [.swapPanes])
        #expect(ShortcutSection.all(matching: "xyzzy", shortcuts).isEmpty)
    }

    @Test("A key press is recorded, Esc ends the recording, and a conflict shows by what it is used")
    func record() async throws {
        let model = ShortcutsModel(settings: settings)
        let panel = NSWindow.neverShown(ShortcutRow(settings: settings, model: model, command: .settings))
        try panel.elements.press(button: "Add a shortcut for Settings…")
        #expect(model.recording?.command == .settings && model.recording?.replaced == nil)
        let recorder = KeyRecorder()
        #expect(recorder.takes(try key("\u{1B}", code: 53), for: model))
        #expect(model.recording == nil)

        model.record(.settings)
        #expect(recorder.takes(try key("r", .command, code: 15), for: model))
        let message = "⌘R is already used by Reload. Replace?"
        #expect(model.recording?.problem.map(SettingsTexts.text) == message)
        try await wait("The message") { panel.elements.texts.contains { $0.contains(message) } }
        try panel.elements.press(button: "Replace")
        #expect(settings.shortcuts.chords(for: .settings).map(\.symbols) == ["⌘,", "⌘R"])
        #expect(settings.shortcuts.chords(for: .reload).isEmpty)
        try await wait("The new shortcut") {
            panel.elements.contains { $0.texts.contains("Remove the shortcut ⌘R of Settings…") }
        }
        try panel.elements.press(button: "Remove the shortcut ⌘R of Settings…")
        #expect(settings.shortcuts.chords(for: .settings).map(\.symbols) == ["⌘,"])
    }

    @Test("A key that is held down does not answer the conflict, but the next press does")
    func heldKey() throws {
        let (model, recorder) = (ShortcutsModel(settings: settings), KeyRecorder())
        #expect(!recorder.takes(try key("\r", code: 36), for: model), "Nothing is recorded")
        model.record(.open)
        #expect(recorder.takes(try key("\r", code: 36), for: model))
        #expect(model.recording?.problem == .used(KeyChord([], .return), by: .rename))
        #expect(recorder.takes(try key("\r", code: 36, isRepeat: true), for: model))
        #expect(!recorder.takes(try key("\r", code: 36), for: model))
    }

    @Test("On a Cyrillic layout the Latin letter of the key is recorded")
    func cyrillic() throws {
        let (model, recorder) = (ShortcutsModel(settings: settings), KeyRecorder())
        model.record(.reload)
        #expect(recorder.takes(try key("с", .command, code: 8), for: model))
        #expect(model.recording?.problem == .cannotBeUsed(KeyChord(.command, "c")))
        #expect(recorder.takes(try key("С", [.command, .shift], code: 8), for: model))
        #expect(settings.shortcuts.chords(for: .reload).last == KeyChord([.shift, .command], "c"))
    }

    @Test("A shortcut of macOS has no button")
    func fixed() {
        let model = ShortcutsModel(settings: settings)
        let panel = NSWindow.neverShown(ShortcutRow(settings: settings, model: model, command: .copy))
        #expect(panel.elements.texts.contains { $0.contains("⌘C") })
        #expect(!panel.elements.contains { $0.role == .button })
    }

    @Test("A menu takes the new shortcut, and the Help has it")
    func consumers() async throws {
        let menu = NSHostingMenu(rootView: MenuItems(menu: .go, window: nil, settings: settings) { _ in })
        let help = HelpModel(load: HelpTopic.pages) { [settings] in HelpTopic.adding(settings.shortcuts, to: $0) }
        help.show(HelpTopic.keyboardShortcuts)
        func keys() -> [String]? {
            help.topic?.blocks.compactMap {
                if case .shortcut("Reload", let keys) = $0 { keys } else { nil }
            }.first
        }
        menu.update()
        #expect(menu.items.first { $0.title == "Reload" }?.keyEquivalent == "r")
        #expect(keys() == ["⌘R"])

        let model = ShortcutsModel(settings: settings)
        model.record(.reload, replacing: KeyChord(.command, "r"))
        model.press(KeyChord(.command, "j"))
        try await wait("The menu") {
            menu.update()
            return menu.items.first { $0.title == "Reload" }?.keyEquivalent == "j"
        }
        #expect(keys() == ["⌘J"])
    }

    @Test("The empty transfer panel names the shortcut that copies now, or none")
    func emptyTransferPanel() {
        #expect(
            TransfersEmptyState.text(settings.shortcuts) == "Copy files to the other pane with F5, or drag them across."
        )
        settings.shortcutPreset = .finder
        #expect(TransfersEmptyState.text(settings.shortcuts) == "Copy files to the other pane, or drag them across.")
        let model = ShortcutsModel(settings: settings)
        model.record(.copyToOtherPane)
        model.press(KeyChord(.command, "j"))
        #expect(
            TransfersEmptyState.text(settings.shortcuts) == "Copy files to the other pane with ⌘J, or drag them across."
        )
    }
}
