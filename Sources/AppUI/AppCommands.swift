import AppCore
import AppKit
import SwiftUI

/// The menu bar (ui.md section 9.10). `TextEditingCommands` and `InspectorCommands` are left out, because they bring
/// shortcuts of their own (ui.md section 3.2).
struct AppCommands: Commands {
    let help: HelpModel
    let windows: MainWindows
    @FocusedValue(\.mainWindow) private var window
    @Environment(\.openWindow) private var openWindow

    /// Only SwiftUI can open a window, and the app delegate has no environment.
    private func connectWindows() {
        windows.onNewWindow = { [openWindow, weak windows] in
            if let windows { openWindow(id: MainWindowView.sceneID, value: windows.nextWindow()) }
        }
        windows.onOpenSync = { [openWindow] in openWindow(id: SyncWindow.sceneID, value: $0) }
    }

    var body: some Commands {
        let _ = connectWindows()
        CommandGroup(replacing: .appSettings) { items(.app) }
        CommandGroup(replacing: .newItem) { items(.file) }
        // SwiftUI's Close and Close All.
        CommandGroup(replacing: .saveItem) {}
        CommandGroup(after: .pasteboard) {
            Divider()
            items(.edit)
        }
        // In this order the items of SwiftUI come last.
        ToolbarCommands()
        CommandGroup(before: .toolbar) { items(.view) }
        CommandMenu(Text("menu.go", bundle: .module)) { items(.go) }
        CommandMenu(Text("menu.server", bundle: .module)) { items(.server) }
        CommandGroup(after: .windowSize) {
            Divider()
            items(.window)
        }
        CommandGroup(replacing: .help) { items(.help) }
    }

    private func items(_ menu: MenuBar.Menu) -> some View {
        MenuItems(menu: menu, window: window, perform: perform)
    }

    private func perform(_ command: Command) {
        switch command {
        case .newWindow: openWindow(id: MainWindowView.sceneID, value: WindowID())
        case .help, .keyboardShortcuts:
            help.show(command == .help ? nil : HelpTopic.keyboardShortcuts)
            openWindow(id: HelpWindow.sceneID)
        case .connections: openWindow(id: ConnectionsWindow.sceneID)
        // Another window, such as the About panel, has no model.
        case .closeTab where window == nil, .closeWindow where window == nil:
            NSApplication.shared.keyWindow?.performClose(nil)
        case .showTransfers:
            window?.perform(command)
            // The panel that a key opens takes the focus (ui.md section 3.4).
            if window?.bottomPanel.tab != nil { window?.bottomPanelHasFocus = true }
        default: window?.perform(command)
        }
    }
}

/// The items that the app adds to one menu.
struct MenuItems: View {
    let menu: MenuBar.Menu
    /// nil when no main window is in front.
    let window: WindowModel?
    let perform: (Command) -> Void

    var body: some View {
        let groups = MenuBar.groups(in: menu)
        ForEach(groups.indices, id: \.self) { index in
            if index > 0 { Divider() }
            ForEach(groups[index], id: \.self) { item in
                switch item {
                case .command(let command): button(command)
                case .submenu(let id, let commands):
                    submenu(id, window?.commands(inSubmenu: id, or: commands) ?? commands)
                }
            }
        }
    }

    @ViewBuilder private func submenu(_ id: String, _ commands: [Command]) -> some View {
        if commands.isEmpty {
            Button(Command.title(for: id)) {}.disabled(true)
        } else {
            Menu(Command.title(for: id)) {
                ForEach(commands, id: \.self, content: button)
            }
        }
    }

    /// A toggle that is off looks like any other item.
    private func button(_ command: Command) -> some View {
        let state = state(of: command)
        return Toggle(
            title(of: command), isOn: Binding(get: { state.isChecked }, set: { _ in perform(command) })
        )
        .keyboardShortcut(KeyBindingTable.cleaner.chords(for: command).first.map(KeyboardShortcut.init))
        .disabled(!state.isEnabled)
        .help(help(for: command, state))
    }

    /// File must not say Move to Trash where the command deletes for good.
    private func title(of command: Command) -> String {
        // A favourite server is named by its connection.
        if case .connect(let id) = command, let connection = window?.remote?.connection(id) {
            return VisibleName.isolated(connection.name)
        }
        // And a preset by its name.
        if case .runSyncPreset(let id) = command, let preset = window?.remote?.syncPreset(id) {
            return VisibleName.isolated(preset.name)
        }
        guard command == .trashOrDelete else { return command.title }
        let tab = window.map { $0.pane($0.activePane).currentTab }
        return Command.title(for: command.id, hasTrash: tab?.movesToTrash != false)
    }

    /// Tells folders of the same name apart.
    private func help(for command: Command, _ state: CommandState) -> String {
        if case .go(let location) = command { return location.path.typed }
        return state.disabledReason.flatMap(TransferListTexts.reason) ?? ""
    }

    private func state(of command: Command) -> CommandState {
        if let window { return window.menuState(of: command) }
        return switch command {
        case .newWindow, .closeTab, .closeWindow, .connections, .help, .keyboardShortcuts: .enabled
        default: .disabled(.notAvailableYet)
        }
    }
}

extension Command {
    /// A folder to go to and a saved list are named by themselves.
    var title: String {
        if case .go(let location) = self { return location.path.name }
        if case .openTransferList(let name) = self { return VisibleName.isolated(name) }
        return Self.title(for: id)
    }

    /// Of a command, or of a submenu of the menu bar.
    static func title(for id: String) -> String {
        Bundle.module.localizedString(forKey: "command.\(id)", value: nil, table: nil)
    }

    /// The same for the menus of a location. Without a Trash, Move to Trash is Delete….
    static func title(for id: String, hasTrash: Bool) -> String {
        title(for: id == Command.trashOrDelete.id && !hasTrash ? "file.delete" : id)
    }
}

extension MenuBar {
    /// Of a menu, or "context" for the commands that are in none.
    static func title(for menu: String) -> String {
        Bundle.module.localizedString(forKey: "menu.\(menu)", value: nil, table: nil)
    }
}
