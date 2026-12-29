import AppCore
import AppKit

/// The table of the list view. It offers every key to the pane first, and turns the standard Edit actions, which stay
/// ordinary responder-chain actions, into commands (ui.md section 1.5).
package class FileTable: NSTableView {
    /// Returns whether it has used the key. The table does what is left.
    var onKeyDown: ((NSEvent) -> Bool)?
    /// Called before the table selects.
    var onMouseDown: ((NSEvent) -> Void)?
    var onCommand: ((Command) -> Void)?
    var isCommandEnabled: ((Command) -> Bool)?

    package override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    package override func mouseDown(with event: NSEvent) {
        onMouseDown?(event)
        super.mouseDown(with: event)
    }

    private static let commands: [Selector: Command] = [
        #selector(cut): .cut, #selector(copy(_:)): .copy, #selector(paste): .paste, #selector(delete): .trashOrDelete,
        #selector(undo): .undo, #selector(redo): .redo, #selector(selectAll): .selectAll,
    ]

    @objc func cut(_ sender: Any?) { onCommand?(.cut) }
    @objc func copy(_ sender: Any?) { onCommand?(.copy) }
    @objc func paste(_ sender: Any?) { onCommand?(.paste) }
    @objc func delete(_ sender: Any?) { onCommand?(.trashOrDelete) }
    @objc func undo(_ sender: Any?) { onCommand?(.undo) }
    @objc func redo(_ sender: Any?) { onCommand?(.redo) }
    package override func selectAll(_ sender: Any?) { onCommand?(.selectAll) }
    /// AppKit sends this for ⌘. too. With nothing to cancel here it is for another responder.
    package override func cancelOperation(_ sender: Any?) {
        if isCommandEnabled?(.cancel) == true {
            onCommand?(.cancel)
        } else {
            nextResponder?.tryToPerform(#selector(cancelOperation), with: sender)
        }
    }

    package override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if let command = item.action.flatMap({ Self.commands[$0] }) {
            return isCommandEnabled?(command) == true
        }
        return super.validateUserInterfaceItem(item)
    }
}
