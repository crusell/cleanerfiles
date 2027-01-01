import AppCore
import Foundation
import Testing
import VFS

/// The table of ui.md section 3.1, which is authoritative, with the command of each of its items.
struct CommandRow {
    /// As the table names it.
    var menu: String
    /// As the table names them.
    var items: [String]
    /// The shortcuts of each item, or empty for those that macOS owns.
    var chords: [[KeyChord]]

    /// The rows of the document.
    static func documented() throws -> [CommandRow] {
        let file = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../docs/ui.md")
        let text = try String(contentsOf: file.standardizedFileURL, encoding: .utf8)
        let section = try #require(text.components(separatedBy: "### 3.1 Default shortcuts").last)
        let table = section.split(separator: "\n").drop { !$0.hasPrefix("|---") }.dropFirst().prefix {
            $0.hasPrefix("|")
        }
        var rows = try table.map { line in
            let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            try #require(cells.count == 3)
            let items = cells[1].components(separatedBy: " / ")
            let defaults = cells[2] == "none" ? items.map { _ in "none" } : cells[2].components(separatedBy: " / ")
            try #require(items.count == defaults.count, "\(line)")
            return CommandRow(menu: cells[0], items: items, chords: try defaults.map(chords))
        }
        let deleteImmediately = "Delete Immediately…"
        if !rows.contains(where: { $0.items.contains(deleteImmediately) }) {
            rows.append(
                CommandRow(
                    menu: "File", items: [deleteImmediately], chords: [[KeyChord([.option, .command], .delete)]]))
        }
        return rows
    }

    private static func chords(_ text: String) throws -> [KeyChord] {
        if text == "none" || text.hasSuffix("system") || text.hasSuffix("(system)") { return [] }
        return try text.replacing("(also ", with: "and ").replacing(")", with: "").replacing(", ", with: " and ")
            .components(separatedBy: " and ").map(chord)
    }

    private static func chord(_ text: String) throws -> KeyChord {
        let symbols: [Character: KeyChord.Modifiers] = ["⌃": .control, "⌥": .option, "⇧": .shift, "⌘": .command]
        let names: [String: KeyChord.Key] = [
            "↑": .up, "↓": .down, "↩": .return, "⇥": .tab, "⌫": .delete, "Space": .space, "Esc": .escape,
            "−": .character("-"),
        ]
        let key = String(text.drop { symbols[$0] != nil })
        let modifiers = text.prefix { symbols[$0] != nil }.reduce(into: KeyChord.Modifiers()) {
            $0.formUnion(symbols[$1]!)
        }
        if let named = names[key] { return KeyChord(modifiers, named) }
        if key.count > 1, key.hasPrefix("F"), let number = Int(key.dropFirst()) {
            return KeyChord(modifiers, .function(number))
        }
        try #require(key.count == 1, "\(text)")
        return KeyChord(modifiers, .character(Character(key.lowercased())))
    }

    /// The commands of an item, more than one for a submenu.
    static let commands: [String: [Command]] = [
        "Settings…": [.settings], "Hide": [.hide], "Hide Others": [.hideOthers], "Quit": [.quit],
        "New Window": [.newWindow], "New Tab": [.newTab], "New Folder": [.newFolder], "New File": [.newFile],
        "Open": [.open], "Edit in External Editor": [.editInExternalEditor], "Quick Look": [.quickLook],
        "Copy to Other Pane": [.copyToOtherPane], "Move to Other Pane": [.moveToOtherPane],
        "Prepare Copy to Other Pane": [.prepareCopyToOtherPane],
        "Prepare Move to Other Pane": [.prepareMoveToOtherPane],
        "Rename": [.rename], "Rename Items…": [.batchRename], "Duplicate": [.duplicate],
        "Extract Here": [.extractHere], "Extract to Other Pane": [.extractToOtherPane], "Open With": [.openWith],
        "Share…": [.share], "Get Info": [.getInfo], "Move to Trash or Delete…": [.trashOrDelete],
        "Delete Immediately…": [.deleteImmediately],
        "Close Tab": [.closeTab], "Close Window": [.closeWindow],
        "Undo": [.undo], "Redo": [.redo], "Cut": [.cut], "Copy": [.copy], "Paste": [.paste],
        "Move Item Here": [.moveItemHere], "Copy Path": [.copyPath], "Copy URL": [.copyURL],
        "Select All": [.selectAll], "Select by Pattern…": [.selectByPattern],
        "Invert Selection": [.invertSelection], "Deselect All": [.deselectAll],
        "Move Focus Row Up": [.moveFocusRowUp], "Down": [.moveFocusRowDown], "Toggle Focus Row": [.toggleFocusRow],
        "Find": [.find], "Filter in Pane": [.filterInPane],
        "as Icons": [.setViewMode(.icons)], "as List": [.setViewMode(.list)], "as Columns": [.setViewMode(.columns)],
        "Show Hidden Files": [.showHiddenFiles], "Bigger": [.bigger], "Smaller": [.smaller],
        "Show Parent Folder Row": [.showParentFolderRow],
        "Sort By items": [SortKey.name, .modified, .created, .size, .kind].map(Command.sortBy),
        "Density items": Density.allCases.map(Command.setDensity),
        "Pane Layout: Side by Side, Stacked": [.setLayout(.sideBySide), .setLayout(.stacked)],
        "Show Sidebar": [.showSidebar], "Inspector": [.showInspector], "Transfers": [.showTransfers],
        "Terminal": [.showTerminal], "Tab Bar": [.showTabBar],
        "Single Pane": [.setLayout(.single)], "Swap Panes": [.swapPanes], "Equalise Panes": [.equalisePanes],
        "Command Palette…": [.commandPalette], "Customise Toolbar…": [.customiseToolbar],
        "Enter Full Screen": [.enterFullScreen],
        "Back": [.back], "Forward": [.forward], "Enclosing Folder": [.enclosingFolder],
        "Switch Pane": [.switchPane], "Same Folder in Other Pane": [.sameFolderInOtherPane],
        "Focus Next Region": [.focusNextRegion], "Focus Previous Region": [.focusPreviousRegion],
        "Home": [.home], "Desktop": [.desktop], "Documents": [.documents], "Downloads": [.downloads],
        "Go to Folder…": [.goToFolder], "Recent Folders": [.go(Location(fileSystem: .local, path: .root))],
        "Reload": [.reload],
        "Connect to Server…": [.connectToServer], "Connections…": [.connections], "Disconnect": [.disconnect],
        "Reconnect": [.reconnect], "Open Terminal Here": [.openTerminalHere], "Favourite Servers": [.connect(someID)],
        "Sync Presets": [.runSyncPreset(someID)], "Synchronise Folders…": [.synchroniseFolders],
        "Start Prepared Transfers": [.startPreparedTransfers], "Transfer Lists": [.transferLists],
        "Pause All Transfers": [.pauseAllTransfers], "Resume All Transfers": [.resumeAllTransfers],
        "Clear Completed": [.clearCompletedTransfers],
        "Minimise": [.minimise], "Zoom and tiling items": [.zoom],
        "Show Previous Tab": [.showPreviousTab], "Show Next Tab": [.showNextTab],
        "Move Tab to Other Pane": [.moveTabToOtherPane], "Move Tab to New Window": [.moveTabToNewWindow],
        "CleanerFiles Help": [.help], "Keyboard Shortcuts": [.keyboardShortcuts],
        "Open context menu for the selection": [.openContextMenu],
        "Cancel loading or a long operation": [.cancel],
    ]

    private static let someID = UUID()
}
