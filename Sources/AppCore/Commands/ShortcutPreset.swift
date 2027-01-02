/// The sets of shortcuts to choose from (ui.md section 3.3).
public enum ShortcutPreset: String, CaseIterable, Sendable {
    case cleaner, finder, commander

    public var table: KeyBindingTable {
        switch self {
        case .cleaner: .cleaner
        case .finder: Self.finderTable
        case .commander: Self.commanderTable
        }
    }

    private static let finderTable: KeyBindingTable = {
        let bareKeys = Set((2...8).map { KeyChord([], .function($0)) })
        let bindings = KeyBindingTable.cleaner.bindings.mapValues { $0.filter { !bareKeys.contains($0) } }
        return KeyBindingTable(bindings.filter { !$0.value.isEmpty })
    }()

    private static let commanderTable = KeyBindingTable(
        KeyBindingTable.cleaner.bindings.merging([
            .toggleFocusRowAndMoveDown: [KeyChord([], .space), KeyChord([], .insert)],
            .quickLook: [KeyChord([], .function(3)), KeyChord(.command, "y")],
            .open: [KeyChord(.command, .down), KeyChord([], .return)],
            .rename: [KeyChord([], .function(2))],
            .enclosingFolder: [KeyChord(.command, .up), KeyChord([], .delete)],
        ]) { $1 })
}
