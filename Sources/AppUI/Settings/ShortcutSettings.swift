import AppCore
import AppKit
import PaneUI
import SwiftUI

/// Settings › Shortcuts (design-spec.md section 18.1). `ShortcutsModel` decides what can be recorded.
struct ShortcutSettings: View {
    let settings: SettingsModel
    @State private var model: ShortcutsModel
    @State private var query = ""
    @State private var recorder = KeyRecorder()

    init(settings: SettingsModel, model: ShortcutsModel? = nil) {
        self.settings = settings
        _model = State(initialValue: model ?? ShortcutsModel(settings: settings))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                SettingsPicker("shortcuts.preset", $model.preset, ShortcutPreset.allCases) {
                    SettingsTexts.name(of: $0)
                }
                .fixedSize()
                Spacer()
                TextField(SettingsTexts.text("shortcuts.search"), text: $query)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 180)
            }
            list
            HStack {
                Text(verbatim: SettingsTexts.text("shortcuts.hint")).font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button(SettingsTexts.text("shortcuts.restore")) { model.restoreDefaults() }
                    .disabled(!model.canRestore)
            }
        }
        .padding(20)
        .frame(height: 460)
        .onAppear { recorder.start(model) }
        .onDisappear {
            recorder.stop()
            model.cancel()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            model.cancel()
        }
    }

    private var list: some View {
        let sections = ShortcutSection.all(matching: query, settings.shortcuts)
        return List(sections) { section in
            Section(section.title) {
                ForEach(section.commands, id: \.self) { ShortcutRow(settings: settings, model: model, command: $0) }
            }
        }
        .overlay {
            if sections.isEmpty { ContentUnavailableView.search(text: query) }
        }
    }

}

/// A command with its shortcuts, each a button that records another in its place.
struct ShortcutRow: View {
    let settings: SettingsModel
    let model: ShortcutsModel
    let command: Command

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: command.title)
                Spacer()
                if Command.withFixedShortcuts.contains(command) {
                    ForEach(settings.shortcuts.chords(for: command), id: \.self) {
                        Text(verbatim: $0.symbols).foregroundStyle(.secondary)
                    }
                    .help(SettingsTexts.text("shortcuts.fixed"))
                } else {
                    chords
                }
            }
            if let recording = model.recording, recording.command == command, let problem = recording.problem {
                message(problem)
            }
        }
    }

    @ViewBuilder private var chords: some View {
        let recording = model.recording.flatMap { $0.command == command ? $0 : nil }
        ForEach(settings.shortcuts.chords(for: command), id: \.self) { chord in
            if let recording, recording.replaced == chord {
                prompt
            } else {
                Button(chord.symbols) { model.record(command, replacing: chord) }
                    .accessibilityLabel(SettingsTexts.text("shortcuts.change \(chord.symbols) \(command.title)"))
                Button(SettingsTexts.text("shortcuts.remove"), systemImage: "xmark.circle") {
                    model.remove(chord, of: command)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .accessibilityLabel(SettingsTexts.text("shortcuts.remove \(chord.symbols) \(command.title)"))
            }
        }
        if let recording, recording.replaced == nil {
            prompt
        } else {
            Button(SettingsTexts.text("shortcuts.add"), systemImage: "plus") { model.record(command) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .accessibilityLabel(SettingsTexts.text("shortcuts.add \(command.title)"))
        }
    }

    private var prompt: some View {
        HStack {
            Text(verbatim: SettingsTexts.text("shortcuts.press")).foregroundStyle(.secondary)
            Button(SettingsTexts.text("shortcuts.cancel")) { model.cancel() }.keyboardShortcut(.cancelAction)
        }
    }

    private func message(_ problem: ShortcutsModel.Problem) -> some View {
        HStack {
            Label(SettingsTexts.text(problem), systemImage: "exclamationmark.triangle")
            if case .used = problem {
                Button(SettingsTexts.text("shortcuts.replace")) { model.replace() }.keyboardShortcut(.defaultAction)
            }
        }
        .font(.callout)
    }
}

/// The commands of one menu, and last those that are in none.
struct ShortcutSection: Identifiable {
    let id: String
    let commands: [Command]
    var title: String { MenuBar.title(for: id) }

    /// Matches names and shortcuts. Without a match there is no section.
    static func all(matching query: String, _ shortcuts: KeyBindingTable) -> [ShortcutSection] {
        let menus = MenuBar.Menu.allCases.map { ("\($0)", Command.withShortcuts(in: $0)) }
        return (menus + [("context", Command.contextCommands)]).compactMap { id, own in
            let commands = (own + Command.withFixedShortcuts.filter { $0.id.hasPrefix(id + ".") && !own.contains($0) })
                .filter { command in
                    query.isEmpty || command.title.localizedStandardContains(query)
                        || shortcuts.chords(for: command).contains { $0.symbols.localizedStandardContains(query) }
                }
            return commands.isEmpty ? nil : ShortcutSection(id: id, commands: commands)
        }
    }
}

/// Takes the keys from the app while a shortcut is recorded, before the menus see them.
@MainActor final class KeyRecorder {
    private var monitor: Any?
    /// The key that was recorded last. While it is held down, its repeats must not answer the conflict or give the command.
    private var held: UInt16?

    func start(_ model: ShortcutsModel) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak model] event in
            // AppKit calls the monitor on the main thread.
            let isTaken = MainActor.assumeIsolated {
                if let self, let model { self.takes(event, for: model) } else { false }
            }
            return isTaken ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func takes(_ event: NSEvent, for model: ShortcutsModel) -> Bool {
        if event.isARepeat, event.keyCode == held { return true }
        held = nil
        guard model.takesKeys else { return false }
        held = event.keyCode
        // A key that types nothing by itself, such as a dead key, is no chord.
        guard let (chord, typed) = KeyChord.recorded(event) else { return true }
        if chord == KeyChord([], .escape) { model.cancel() } else { model.press(chord, typed: typed) }
        return true
    }
}
