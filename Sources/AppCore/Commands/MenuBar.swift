/// Which command is in which menu (ui.md section 3.1), in the order of design-spec.md section 19.1. Neither the titles
/// nor the items that are no commands are here.
public enum MenuBar {
    public enum Menu: CaseIterable, Sendable {
        case app, file, edit, view, go, server, window, help
    }

    public enum Item: Hashable, Sendable {
        case command(Command)
        /// The identifier stands for the title. `WindowModel.commands(inSubmenu:or:)` has what is shown.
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
                commands(.getInfo, .calculateSize, .share, .trashOrDelete, .deleteImmediately),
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
                [sortBy]
                    + commands(.showHiddenFiles, .showParentFolderRow)
                    + [.submenu("view.density", Density.allCases.map(Command.setDensity))]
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
                commands(.startPreparedTransfers)
                    + [.submenu("server.transferLists", transferLists)]
                    + commands(.pauseAllTransfers, .resumeAllTransfers, .clearCompletedTransfers),
            ]
        case .window: [commands(.showPreviousTab, .showNextTab, .moveTabToOtherPane, .moveTabToNewWindow)]
        case .help: [commands(.help, .keyboardShortcuts)]
        }
    }

    /// The saved lists come between them.
    public static let transferLists = [Command.saveTransferList, .manageTransferLists]

    private static let sortBy = Item.submenu(
        "view.sortBy", [SortKey.name, .modified, .created, .size, .kind].map(Command.sortBy))

    /// What a context menu was opened on.
    public enum ContextTarget: Hashable, Sendable {
        case items(isLocal: Bool)
        case emptySpace
    }

    /// The items of a context menu, in the order of design-spec.md section 9.1.
    public static func contextGroups(for target: ContextTarget) -> [[Item]] {
        switch target {
        case .items(let isLocal):
            [
                commands(.open, .openWith) + (isLocal ? [] : commands(.editInExternalEditor)) + commands(.quickLook),
                commands(.copyToOtherPane, .moveToOtherPane),
                commands(.rename, .batchRename, .extractHere, .duplicate),
                commands(.copy, .copyPath) + (isLocal ? [] : commands(.copyURL)),
                commands(.getInfo, .calculateSize),
                commands(.share),
                commands(.trashOrDelete),
            ]
        case .emptySpace:
            [
                commands(.newFolder, .newFile),
                commands(.paste),
                commands(.setViewMode(.icons), .setViewMode(.list), .setViewMode(.columns)) + [sortBy],
                commands(.openTerminalHere),
            ]
        }
    }

    private static func commands(_ commands: Command...) -> [Item] {
        commands.map(Item.command)
    }
}

extension WindowModel {
    /// Where the keys of the window go.
    public enum KeyFocus: Sendable { case fileView, text, elsewhere }

    /// The items of a submenu: the fixed ones, and those that change with the app. Empty also when the task that builds it
    /// is still to come.
    public func commands(inSubmenu id: String, or fixed: [Command] = []) -> [Command] {
        switch id {
        case "go.location": recentFolders.locations.map(Command.go)
        case "server.connect": (remote?.saved ?? []).filter(\.isFavourite).map { .connect($0.id) }
        case "server.runSyncPreset": (remote?.syncPresets ?? []).map { .runSyncPreset($0.id) }
        case "server.transferLists":
            fixed.prefix(1) + (prepared?.savedLists ?? []).map { .openTransferList($0.name) } + fixed.dropFirst()
        default: fixed
        }
    }

    /// As `state(of:)`, but a menu item must not take a key from a view that needs it. Without modifiers, or with ⌥ or ⇧
    /// alone, a key belongs to every view but the file view. The arrow keys and ⌫ with ⌘ also edit text.
    /// While the window has a sheet, that has the keyboard, and only what is not about the window is left.
    public func menuState(of command: Command) -> CommandState {
        var state = state(of: command)
        if state.isEnabled, hasSheet, ![.newWindow, .connections, .help, .keyboardShortcuts].contains(command) {
            state.disabledReason = .keyIsInUse
            return state
        }
        guard state.isEnabled, let chord = KeyBindingTable.cleaner.chords(for: command).first else { return state }
        let isTaken =
            switch chord.key {
            case .function: false
            // Focus Next and Previous Region: any view but a text field has to let the focus go on.
            case .tab where chord.modifiers.contains(.option): keyFocus == .text
            case _ where chord.modifiers.isSubset(of: [.option, .shift]): keyFocus != .fileView
            // Move to Trash is for the files of the pane, and not for what is selected in the list.
            case .delete: keyFocus == .text || preparedListHasFocus && keyFocus != .fileView
            case .up, .down, .left, .right: keyFocus == .text
            default: false
            }
        if isTaken { state.disabledReason = .keyIsInUse }
        return state
    }
}
