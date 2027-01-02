extension Command {
    /// The commands of the menus that macOS provides, and Cancel. Their shortcuts are those of macOS, and text fields and
    /// sheets use the same keys, so these cannot be changed here.
    public static let withFixedShortcuts: [Command] = [
        .hide, .hideOthers, .quit, .undo, .redo, .cut, .copy, .paste, .selectAll, .minimise, .cancel,
    ]

    /// Whose menu items macOS or SwiftUI provides.
    public static let ofSystem: [Command] =
        withFixedShortcuts.filter { $0 != .cancel } + [.zoom, .enterFullScreen, .customiseToolbar]

    var isOfSystem: Bool { Self.ofSystem.contains(self) }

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
        uniqueKeysWithValues: (MenuBar.Menu.allCases.flatMap(withShortcuts) + [.openContextMenu]).map { ($0.id, $0) })
}

extension KeyChord {
    /// Whether it can be the shortcut of a command. A character that types something is for type-select and text, and the
    /// arrow keys are for the selection. macOS and its commands keep their own.
    public var canBeRecorded: Bool {
        if isReservedBySystem || Self.fixed.contains(self) { return false }
        // Some characters, such as the vowel signs of Thai, cannot be stored.
        guard KeyChord(description) == self else { return false }
        return switch key {
        case .character: !modifiers.isDisjoint(with: [.command, .control])
        case .up, .down, .left, .right: !modifiers.isSubset(of: .shift)
        default: true
        }
    }

    /// Whether a view needs the key itself while it has the keyboard, so that no menu item may take it. Without modifiers,
    /// or with ⌥ or ⇧ alone, a key belongs to every view but the file view. In text the arrow keys and ⌫ also edit with ⌘,
    /// and the letters with ⌃.
    func isNeeded(by focus: WindowModel.KeyFocus) -> Bool {
        switch key {
        case .function: false
        // Focus Next and Previous Region: any view but a text field has to let the focus go on.
        case .tab where modifiers.contains(.option): focus == .text
        case _ where modifiers.isSubset(of: [.option, .shift]): focus != .fileView
        case .delete, .up, .down, .left, .right: focus == .text
        case .character(let character) where !modifiers.contains(.command): focus == .text && character.isLetter
        default: false
        }
    }

    private static let fixed = Set(Command.withFixedShortcuts.flatMap(KeyBindingTable.cleaner.chords))
}
