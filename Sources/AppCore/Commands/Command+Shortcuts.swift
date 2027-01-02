extension Command {
    /// The commands of the menus that macOS provides. Their items have the shortcuts of macOS, and text fields use the
    /// same keys, so these cannot be changed here.
    public static let withFixedShortcuts: [Command] = [
        .hide, .hideOthers, .quit, .undo, .redo, .cut, .copy, .paste, .selectAll, .minimise,
    ]

    /// Those of a menu that can have a shortcut of the user's own, in the order of the menu. A folder, server or list is
    /// not among them.
    public static func withShortcuts(in menu: MenuBar.Menu) -> [Command] {
        MenuBar.groups(in: menu).joined().flatMap { item in
            switch item {
            case .command(let command): [command]
            case .submenu(_, let commands): commands
            }
        }
    }

    /// Those that are in no menu.
    public static let contextCommands: [Command] = [.openContextMenu, .cancel]

    static let byID: [String: Command] = Dictionary(
        uniqueKeysWithValues: (MenuBar.Menu.allCases.flatMap(withShortcuts) + contextCommands).map { ($0.id, $0) })
}

extension KeyChord {
    /// Whether it can be the shortcut of a command. A character that types something is for type-select and text, and the
    /// arrow keys are for the selection. macOS and its commands keep their own.
    public var canBeRecorded: Bool {
        if isReservedBySystem || Self.fixed.contains(self) { return false }
        return switch key {
        case .character: !modifiers.isDisjoint(with: [.command, .control])
        case .up, .down, .left, .right: !modifiers.isSubset(of: .shift)
        default: true
        }
    }

    private static let fixed = Set(Command.withFixedShortcuts.flatMap(KeyBindingTable.cleaner.chords))
}
