import AppCore
import Foundation
import Testing
import VFS

@MainActor
@Suite(.tags(.unit, .app))
struct Unit_App_MenuBar {
    private static let menus: [String: MenuBar.Menu] = [
        "App": .app, "File": .file, "Edit": .edit, "View": .view, "Go": .go, "Server": .server, "Window": .window,
        "Help": .help,
    ]

    /// The commands whose items macOS or SwiftUI adds. Those of the Edit menu go along the responder chain, so that they
    /// also work in text fields (ui.md section 1.5).
    private static let systemCommands: [MenuBar.Menu: [Command]] = [
        .app: [.hide, .hideOthers, .quit], .edit: [.undo, .redo, .cut, .copy, .paste, .selectAll],
        .view: [.customiseToolbar, .enterFullScreen], .window: [.minimise, .zoom],
    ]

    /// The identifiers of all commands in the menu.
    private func identifiers(in menu: MenuBar.Menu) -> [String] {
        let own = MenuBar.groups(in: menu).joined().flatMap { item in
            switch item {
            case .command(let command): [command.id]
            // A submenu without commands stands for a command with a value, such as the folder to go to.
            case .submenu(let id, let commands): commands.isEmpty ? [id] : commands.map(\.id)
            }
        }
        return own + Self.systemCommands[menu, default: []].map(\.id)
    }

    @Test("Every command of ui.md section 3.1 is in exactly one menu, the one that the table names")
    func everyCommand() throws {
        var expected: [MenuBar.Menu: [String]] = [:]
        for row in try CommandRow.documented() where row.menu != "(context)" {
            let menu = try #require(Self.menus[row.menu])
            expected[menu, default: []] += try row.items.flatMap { try #require(CommandRow.commands[$0]).map(\.id) }
        }
        for menu in MenuBar.Menu.allCases {
            #expect(identifiers(in: menu).sorted() == expected[menu]?.sorted(), "\(menu)")
        }
    }

    // MARK: - Keys

    private func window() throws -> WindowModel {
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a", "b"))),
            second: PaneModel(tab: TabModel(location: try location("c"))))
        window.pane(.first).currentTab.selection.select(name("x"))
        return window
    }

    @Test(
        "A menu item leaves its key to the view that needs it",
        arguments: [
            // Bare keys and those with ⌥: only for the file view.
            (Command.switchPane, WindowModel.KeyFocus.fileView, true), (.switchPane, .text, false),
            (.switchPane, .elsewhere, false), (.moveFocusRowUp, .elsewhere, false), (.toggleFocusRow, .text, false),
            // These edit text too.
            (.open, .fileView, true), (.open, .elsewhere, true), (.open, .text, false),
            (.enclosingFolder, .elsewhere, true), (.enclosingFolder, .text, false),
            // The rest is always there.
            (.reload, .text, true), (.newTab, .elsewhere, true),
        ])
    func keys(command: Command, focus: WindowModel.KeyFocus, isEnabled: Bool) throws {
        let window = try window()
        window.keyFocus = focus
        #expect(window.state(of: command).isEnabled)
        #expect(window.menuState(of: command) == (isEnabled ? .enabled : .disabled(.keyIsInUse)))
    }

    @Test("The chords with ⌫ delete text in a text field and items elsewhere")
    func deleteKeys() throws {
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b"))),
            transfers: TransferQueueModel(engine: JobEngineDouble().engine))
        window.pane(.first).currentTab.selection.select(name("x"))
        for command in [Command.trashOrDelete, .deleteImmediately] {
            window.keyFocus = .text
            #expect(window.menuState(of: command) == .disabled(.keyIsInUse))
            window.keyFocus = .fileView
            #expect(window.menuState(of: command) == .enabled)
        }
    }

    @Test("While the window has a sheet, only what is not about the window is left, and the check marks stay")
    func sheet() throws {
        let window = WindowModel(
            first: PaneModel(tab: TabModel(location: try location("a"))),
            second: PaneModel(tab: TabModel(location: try location("b"))),
            transfers: TransferQueueModel(engine: JobEngineDouble().engine))
        window.pane(.first).currentTab.selection.select(name("x"))
        window.keyFocus = .fileView
        window.hasSheet = true
        for command in [Command.trashOrDelete, .deleteImmediately, .rename, .reload, .closeTab, .closeWindow] {
            #expect(window.state(of: command).isEnabled, "\(command)")
            #expect(window.menuState(of: command) == .disabled(.keyIsInUse), "\(command)")
        }
        for command in [Command.newWindow, .connections, .help, .keyboardShortcuts] {
            #expect(window.menuState(of: command) == .enabled, "\(command)")
        }
        let list = window.menuState(of: .setViewMode(.list))
        #expect(list.isChecked && !list.isEnabled)
        window.hasSheet = false
        #expect(window.menuState(of: .trashOrDelete) == .enabled)
    }

    /// They stay with the responder chain, and so with the text field of a sheet.
    @Test("The app adds no item for an Edit action of the system")
    func editActions() {
        let items = MenuBar.Menu.allCases.flatMap { MenuBar.groups(in: $0).joined() }
        for command in [Command.cut, .copy, .paste, .selectAll, .undo, .redo] {
            #expect(!items.contains(.command(command)), "\(command)")
        }
    }

    @Test("The reason of a disabled command stays")
    func reason() throws {
        let window = try window()
        window.pane(.first).currentTab.selection = Selection()
        window.keyFocus = .text
        #expect(window.menuState(of: .open) == .disabled(.nothingSelected))
        #expect(window.menuState(of: .copyToOtherPane) == .disabled(.notAvailableYet))
    }
}
