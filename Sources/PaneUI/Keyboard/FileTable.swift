import AppCore
import AppKit

/// The table of the list view.
package class FileTable: NSTableView, FileContentView {
    package let actions = FileViewActions()

    package override func keyDown(with event: NSEvent) {
        if actions.onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        actions.performKeyEquivalent(with: event, in: self) ?? super.performKeyEquivalent(with: event)
    }

    package override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            actions.onControlClick?(event)
        } else if actions.onMouseDown?(event) != true {
            super.mouseDown(with: event)
        }
    }

    /// Of a right click. The header keeps its own.
    package override func menu(for event: NSEvent) -> NSMenu? { actions.onMenu?(event) }

    package override func accessibilityPerformShowMenu() -> Bool { actions.onShowMenu?() == true }

    package func row(at point: NSPoint) -> Int? {
        let row: Int = row(at: point)
        return row < 0 ? nil : row
    }

    @objc func cut(_ sender: Any?) { actions.onCommand?(.cut) }
    @objc func copy(_ sender: Any?) { actions.onCommand?(.copy) }
    @objc func paste(_ sender: Any?) { actions.onCommand?(.paste) }
    @objc func delete(_ sender: Any?) { actions.onCommand?(.trashOrDelete) }
    @objc func undo(_ sender: Any?) { actions.onCommand?(.undo) }
    @objc func redo(_ sender: Any?) { actions.onCommand?(.redo) }
    package override func selectAll(_ sender: Any?) { actions.onCommand?(.selectAll) }
    package override func cancelOperation(_ sender: Any?) { actions.cancel(sender, in: self) }

    package override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        actions.validate(item) ?? super.validateUserInterfaceItem(item)
    }

    // MARK: - Dragging

    /// AppKit calls this when the mouse has moved far enough with the button down.
    package override func beginDraggingSession(
        with items: [NSDraggingItem], event: NSEvent, source: any NSDraggingSource
    ) -> NSDraggingSession {
        actions.beginDrag?(items, source) ?? super.beginDraggingSession(with: items, event: event, source: source)
    }

    /// `DropController` reads the keys itself. Otherwise the system takes out of the mask what the keys do not ask for,
    /// and can refuse the answer.
    package override func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    /// Asked for each drag, and not set as a mask beforehand, because it depends on the folder.
    package override func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        actions.dragOperations?(context) ?? super.draggingSession(session, sourceOperationMaskFor: context)
    }

    /// What the data source has said to the movement of a drag that the table is dealing with now.
    private var dropAnswer: NSDragOperation?

    /// For the data source. After a refusal the table asks again, for the place beside the row: a folder that takes no
    /// drop would then pass it to the folder that it is in.
    func answerDrop(_ answer: () -> NSDragOperation) -> NSDragOperation {
        if let dropAnswer { return dropAnswer }
        let new = answer()
        dropAnswer = new
        return new
    }

    package override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation {
        dropAnswer = nil
        return super.draggingEntered(info)
    }

    /// The table asks the data source only when the pointer has moved, but a key can have been pressed since, or another
    /// folder have come under it. It always asks for a drag that enters.
    package override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        dropAnswer = nil
        let operation = super.draggingUpdated(info)
        return dropAnswer == nil ? super.draggingEntered(info) : operation
    }

    package override func draggingExited(_ info: (any NSDraggingInfo)?) {
        super.draggingExited(info)
        actions.onDragExited?()
    }

    /// `NSTableView` has no such method to call.
    package override func draggingEnded(_ info: any NSDraggingInfo) { actions.onDragEnded?() }

    // MARK: - Rows

    package var shownSelectedRows: IndexSet { selectedRowIndexes }

    package func selectRows(_ rows: IndexSet) {
        selectRowIndexes(rows, byExtendingSelection: false)
    }

    package func reloadRows() {
        reloadData()
        // Without this the document keeps its old height until a later pass.
        tile()
    }

    package func updateRows(removing removed: IndexSet, inserting inserted: IndexSet, _ change: () -> Void) -> Bool {
        change()
        beginUpdates()
        if !removed.isEmpty { removeRows(at: removed, withAnimation: []) }
        insertRows(at: inserted, withAnimation: [])
        endUpdates()
        return true
    }

    package func frame(ofRow row: Int) -> NSRect { rect(ofRow: row) }

    package func fileRows(in rect: NSRect) -> Range<Int> { Range(rows(in: rect)) ?? 0..<0 }

    package func scrollToRow(_ row: Int) { scrollRowToVisible(row) }

    package func showFocusRow(_ focusRow: Int?) {
        enumerateAvailableRowViews { view, row in
            (view as? ListRowView)?.isFocusRow = row == focusRow
        }
    }
}
