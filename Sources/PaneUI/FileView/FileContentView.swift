import AppCore
import AppKit

/// The view that draws the rows of a folder: the table of the list or the grid of the icons. A row is a place in display
/// order in both, after the parent row if there is one (`ListingDataSource`).
@MainActor
package protocol FileContentView: NSView {
    var actions: FileViewActions { get }
    var shownSelectedRows: IndexSet { get }
    func selectRows(_ rows: IndexSet)
    /// Never scrolls.
    func reloadRows()
    /// `removed` are places before the change and `inserted` places after it. `change` replaces the rows of the data
    /// source. Returns whether the rows that stay are still selected.
    @discardableResult
    func updateRows(removing removed: IndexSet, inserting inserted: IndexSet, _ change: () -> Void) -> Bool
    func frame(ofRow row: Int) -> NSRect
    func fileRows(in rect: NSRect) -> Range<Int>
    func scrollToRow(_ row: Int)
    /// The row under this point; nil for empty space.
    func row(at point: NSPoint) -> Int?
    /// Draws the ring of the keyboard focus row around this row only.
    func showFocusRow(_ row: Int?)
}

/// What a file view does with keys, clicks and the standard Edit actions. It offers every key to the pane first, and
/// turns the Edit actions, which stay ordinary responder-chain actions, into commands (ui.md section 1.5).
@MainActor
package final class FileViewActions {
    /// Returns whether it has used the key. The view does what is left.
    var onKeyDown: ((NSEvent) -> Bool)?
    /// Whether the file view uses the key itself although it is also the key of a command: it goes on with a name that is
    /// being typed, or opens the parent row.
    var isOwnKey: ((NSEvent) -> Bool)?
    /// Called before the view selects. Returns whether it has used the click, and the view then does nothing.
    var onMouseDown: ((NSEvent) -> Bool)?
    /// The context menu for a right click.
    var onMenu: ((NSEvent) -> NSMenu?)?
    var onControlClick: ((NSEvent) -> Void)?
    /// VoiceOver's show-menu action. Returns whether there was a menu.
    var onShowMenu: (() -> Bool)?
    var onCommand: ((Command) -> Void)?
    var isCommandEnabled: ((Command) -> Bool)?
    /// A drag has left the view.
    var onDragExited: (() -> Void)?
    /// A drag that was over the view is over, by drop or cancel.
    var onDragEnded: (() -> Void)?
    /// What a drag out of the view allows.
    var dragOperations: ((NSDraggingContext) -> NSDragOperation)?
    /// Set by tests, which must not begin a real drag.
    var beginDrag: (([NSDraggingItem], any NSDraggingSource) -> NSDraggingSession)?
    var undoOffer: ((UndoDirection) -> UndoOffer?)?

    private static let commands: [Selector: Command] = [
        #selector(FileTable.cut): .cut, #selector(FileTable.copy(_:)): .copy, #selector(FileTable.paste): .paste,
        #selector(FileTable.delete): .trashOrDelete, #selector(FileTable.undo): .undo,
        #selector(FileTable.redo): .redo, #selector(FileTable.selectAll): .selectAll,
    ]

    /// AppKit asks here before it asks the menus. While a name is typed, a space belongs to it and not to Quick Look, and
    /// at the parent row Return is not that of Rename. nil for a key that is for others.
    func performKeyEquivalent(with event: NSEvent, in view: NSView) -> Bool? {
        guard view.window?.firstResponder === view, isOwnKey?(event) == true else { return nil }
        return onKeyDown?(event) == true
    }

    /// AppKit sends this for ⌘. too. With nothing to cancel here it is for another responder.
    func cancel(_ sender: Any?, in view: NSView) {
        if isCommandEnabled?(.cancel) == true {
            onCommand?(.cancel)
        } else {
            view.nextResponder?.tryToPerform(#selector(NSResponder.cancelOperation), with: sender)
        }
    }

    /// nil for an action that is not one of a command.
    func validate(_ item: any NSValidatedUserInterfaceItem) -> Bool? {
        guard let command = item.action.flatMap({ Self.commands[$0] }) else { return nil }
        // Where a text has the focus, the window gives the two items their titles, and it does so each time.
        if let item = item as? NSMenuItem, let direction = UndoDirection(command) {
            item.title = direction.title(undoOffer?(direction))
        }
        return isCommandEnabled?(command) == true
    }
}
