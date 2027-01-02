/// Which chords perform which command.
public struct KeyBindingTable: Equatable, Sendable {
    /// Only commands with a chord. A menu shows the first.
    public let bindings: [Command: [KeyChord]]
    private let commands: [KeyChord: Command]

    /// No chord may occur twice.
    init(_ bindings: [Command: [KeyChord]]) {
        self.bindings = bindings
        commands = Dictionary(
            uniqueKeysWithValues: bindings.flatMap { command, chords in chords.map { ($0, command) } })
    }

    /// The preset overlaid with what the user has changed (ui.md section 3.3). A chord of an override is taken from the
    /// command that has it in the preset.
    public init(_ preset: ShortcutPreset, overrides: [Command: [KeyChord]] = [:]) {
        guard !overrides.isEmpty else {
            self = preset.table
            return
        }
        var taken: Set<KeyChord> = []
        var bindings: [Command: [KeyChord]] = [:]
        // In a fixed order, because what is stored can have a chord twice.
        for (command, chords) in overrides.sorted(by: { $0.key.id < $1.key.id }) {
            bindings[command] = chords.filter { taken.insert($0).inserted }
        }
        for (command, chords) in preset.table.bindings where overrides[command] == nil {
            bindings[command] = chords.filter { !taken.contains($0) }
        }
        self.init(bindings.filter { !$0.value.isEmpty })
    }

    public func chords(for command: Command) -> [KeyChord] {
        bindings[command] ?? []
    }

    public func command(for chord: KeyChord) -> Command? {
        commands[chord]
    }

    /// The defaults of ui.md section 3.1, without those that macOS provides.
    public static let cleaner = KeyBindingTable([
        .settings: [KeyChord(.command, ",")],
        .hide: [KeyChord(.command, "h")],
        .hideOthers: [KeyChord([.option, .command], "h")],
        .quit: [KeyChord(.command, "q")],

        .newWindow: [KeyChord(.command, "n")],
        .newTab: [KeyChord(.command, "t")],
        .newFolder: [KeyChord([.shift, .command], "n"), KeyChord([], .function(7))],
        .newFile: [KeyChord([.control, .command], "n")],
        .open: [KeyChord(.command, .down)],
        .editInExternalEditor: [KeyChord([], .function(4))],
        .quickLook: [KeyChord([], .space), KeyChord(.command, "y"), KeyChord([], .function(3))],
        .copyToOtherPane: [KeyChord([], .function(5))],
        .moveToOtherPane: [KeyChord([], .function(6))],
        .prepareCopyToOtherPane: [KeyChord(.shift, .function(5))],
        .prepareMoveToOtherPane: [KeyChord(.shift, .function(6))],
        .rename: [KeyChord([], .return), KeyChord([], .function(2))],
        .batchRename: [KeyChord([.control, .command], "r")],
        .duplicate: [KeyChord(.command, "d")],
        .getInfo: [KeyChord(.command, "i")],
        .trashOrDelete: [KeyChord(.command, .delete), KeyChord([], .function(8))],
        .deleteImmediately: [KeyChord([.option, .command], .delete)],
        .closeTab: [KeyChord(.command, "w")],
        .closeWindow: [KeyChord([.shift, .command], "w")],

        .undo: [KeyChord(.command, "z")],
        .redo: [KeyChord([.shift, .command], "z")],
        .cut: [KeyChord(.command, "x")],
        .copy: [KeyChord(.command, "c")],
        .paste: [KeyChord(.command, "v")],
        .moveItemHere: [KeyChord([.option, .command], "v")],
        .copyPath: [KeyChord([.option, .command], "c")],
        .selectAll: [KeyChord(.command, "a")],
        .selectByPattern: [KeyChord([.control, .command], "a")],
        .invertSelection: [KeyChord([.shift, .command], "i")],
        .deselectAll: [KeyChord([.option, .command], "a")],
        .moveFocusRowUp: [KeyChord(.option, .up)],
        .moveFocusRowDown: [KeyChord(.option, .down)],
        .toggleFocusRow: [KeyChord(.option, .return)],
        .find: [KeyChord(.command, "f")],
        .filterInPane: [KeyChord([.option, .command], "f")],

        .setViewMode(.icons): [KeyChord(.command, "1")],
        .setViewMode(.list): [KeyChord(.command, "2")],
        .setViewMode(.columns): [KeyChord(.command, "3")],
        .showHiddenFiles: [KeyChord([.shift, .command], ".")],
        .bigger: [KeyChord(.command, "+"), KeyChord(.command, "=")],
        .smaller: [KeyChord(.command, "-")],
        .showSidebar: [KeyChord([.control, .command], "s")],
        .showInspector: [KeyChord([.option, .command], "i")],
        .showTransfers: [KeyChord([.shift, .command], "j")],
        .showTerminal: [KeyChord(.control, "`")],
        .showTabBar: [KeyChord([.shift, .command], "t")],
        .setLayout(.single): [KeyChord([.control, .command], "p")],
        .swapPanes: [KeyChord(.command, "u")],
        .commandPalette: [KeyChord([.shift, .command], "p")],

        .back: [KeyChord(.command, "[")],
        .forward: [KeyChord(.command, "]")],
        .enclosingFolder: [KeyChord(.command, .up)],
        .switchPane: [KeyChord([], .tab)],
        .sameFolderInOtherPane: [KeyChord([.option, .command], "o")],
        .focusNextRegion: [KeyChord(.option, .tab)],
        .focusPreviousRegion: [KeyChord([.option, .shift], .tab)],
        .home: [KeyChord([.shift, .command], "h")],
        .desktop: [KeyChord([.shift, .command], "d")],
        .documents: [KeyChord([.shift, .command], "o")],
        .downloads: [KeyChord([.option, .command], "l")],
        .goToFolder: [KeyChord([.shift, .command], "g")],
        .reload: [KeyChord(.command, "r")],

        .connectToServer: [KeyChord(.command, "k")],
        .connections: [KeyChord([.shift, .command], "k")],
        .disconnect: [KeyChord([.option, .command], "k")],
        .synchroniseFolders: [KeyChord([.control, .command], "y")],

        .minimise: [KeyChord(.command, "m")],
        .showPreviousTab: [KeyChord([.control, .shift], .tab)],
        .showNextTab: [KeyChord(.control, .tab)],
        .moveTabToOtherPane: [KeyChord([.shift, .command], "m")],

        .openContextMenu: [KeyChord(.control, .return)],
        .cancel: [KeyChord([], .escape), KeyChord(.command, ".")],
    ])
}
