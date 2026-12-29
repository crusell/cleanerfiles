/// Which command is in which menu (ui.md section 3.1), in the order of design-spec.md section 19.1. Neither the titles
/// nor the items that are no commands are here.
public enum MenuBar {
    public enum Menu: CaseIterable, Sendable {
        case app, file, edit, view, go, server, window, help
    }

    public enum Item: Hashable, Sendable {
        case command(Command)
        /// The identifier stands for the title. Without commands, the task that builds the submenu is still to come.
        case submenu(String, [Command])
    }

    /// The items that the app adds to a menu, in groups with a line between them.
    public static func groups(in menu: Menu) -> [[Item]] {
        switch menu {
        case .app: [commands(.settings)]
        case .file:
            [
                commands(.newWindow, .newTab, .newFolder, .newFile),
                commands(.open, .openWith, .editInExternalEditor, .quickLook),
                commands(
                    .copyToOtherPane, .moveToOtherPane, .prepareCopyToOtherPane, .prepareMoveToOtherPane, .rename,
                    .batchRename, .duplicate, .extractHere, .extractToOtherPane),
                commands(.getInfo, .share, .trashOrDelete),
                commands(.closeTab, .closeWindow),
            ]
        case .edit:
            [
                commands(.moveItemHere, .copyPath, .copyURL),
                commands(.selectByPattern, .invertSelection, .deselectAll),
                commands(.moveFocusRowUp, .moveFocusRowDown, .toggleFocusRow),
                commands(.find, .filterInPane),
            ]
        case .view:
            [
                commands(.setViewMode(.icons), .setViewMode(.list), .setViewMode(.columns)),
                [.submenu("view.sortBy", [SortKey.name, .modified, .created, .size, .kind].map(Command.sortBy))]
                    + commands(.showHiddenFiles) + [.submenu("view.density", Density.allCases.map(Command.setDensity))]
                    + commands(.bigger, .smaller),
                commands(.showSidebar, .showInspector, .showTransfers, .showTerminal, .showTabBar),
                [.submenu("view.layout", [.setLayout(.sideBySide), .setLayout(.stacked), .setLayout(.single)])]
                    + commands(.swapPanes, .equalisePanes),
                commands(.commandPalette),
            ]
        case .go:
            [
                commands(
                    .back, .forward, .enclosingFolder, .switchPane, .sameFolderInOtherPane, .focusNextRegion,
                    .focusPreviousRegion),
                commands(.home, .desktop, .documents, .downloads, .goToFolder) + [.submenu("go.location", [])],
                commands(.reload),
            ]
        case .server:
            [
                commands(.connectToServer, .connections) + [.submenu("server.connect", [])],
                commands(.disconnect, .reconnect, .openTerminalHere),
                commands(.synchroniseFolders) + [.submenu("server.runSyncPreset", [])],
                commands(
                    .startPreparedTransfers, .transferLists, .pauseAllTransfers, .resumeAllTransfers,
                    .clearCompletedTransfers),
            ]
        case .window: [commands(.showPreviousTab, .showNextTab, .moveTabToOtherPane, .moveTabToNewWindow)]
        case .help: [commands(.help)]
        }
    }

    /// The commands whose items macOS or SwiftUI adds. Those of the Edit menu go along the responder chain, so that they
    /// also work in text fields (ui.md section 1.5).
    public static func systemCommands(in menu: Menu) -> [Command] {
        switch menu {
        case .app: [.hide, .hideOthers, .quit]
        case .edit: [.undo, .redo, .cut, .copy, .paste, .selectAll]
        case .view: [.customiseToolbar, .enterFullScreen]
        case .window: [.minimise, .zoom]
        case .file, .go, .server, .help: []
        }
    }

    private static func commands(_ commands: Command...) -> [Item] {
        commands.map(Item.command)
    }
}

extension WindowModel {
    /// Where the keys of the window go.
    public enum KeyFocus: Sendable { case fileView, text, elsewhere }

    /// As `state(of:)`, but a menu item must not take a key from a view that needs it. Without modifiers, or with ⌥ or ⇧
    /// alone, a key belongs to every view but the file view. The arrow keys and ⌫ with ⌘ also edit text.
    public func menuState(of command: Command) -> CommandState {
        var state = state(of: command)
        guard state.isEnabled, let chord = KeyBindingTable.cleaner.chords(for: command).first else { return state }
        let isTaken =
            switch chord.key {
            case .function: false
            case _ where chord.modifiers.isSubset(of: [.option, .shift]): keyFocus != .fileView
            case .up, .down, .left, .right, .delete: keyFocus == .text
            default: false
            }
        if isTaken { state.disabledReason = .keyIsInUse }
        return state
    }
}
