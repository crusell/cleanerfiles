import AppCore
import AppKit
import VFS

extension ListViewController {
    func connectKeyboard() {
        table.onKeyDown = { [weak self] in self?.keyDown($0) ?? false }
        table.isTyping = { [weak self] in self?.isTypedSpace($0) ?? false }
        table.onMouseDown = { [weak self] in self?.willClick(with: $0) }
        table.onCommand = { [weak self] in self?.perform($0) }
        table.target = self
        table.doubleAction = #selector(didDoubleClick)
        table.isCommandEnabled = { [weak self] in self?.window.state(of: $0).isEnabled ?? false }
    }

    /// Returns whether the key is used. A chord with ⌘ or ⌃ or a function key gets here only when no menu has taken it.
    private func keyDown(_ event: NSEvent) -> Bool {
        let chord = KeyChord(event)
        if !isTypedSpace(event), let command = chord.flatMap(KeyBindingTable.cleaner.command) {
            typeSelect = TypeSelect()
            if command == .cancel { table.cancelOperation(nil) } else { perform(command) }
        } else if let (direction, extends) = chord.flatMap(Self.step(for:)) {
            typeSelect = TypeSelect()
            show(window.moveSelection(direction, extends: extends))
        } else if let onSideways, let isForward = chord.flatMap(Self.isForward) {
            typeSelect = TypeSelect()
            onSideways(isForward)
        } else if let text = typeSelect.add(event) {
            show(window.selectFirst(startingWith: text))
        } else {
            return false
        }
        return true
    }

    /// A space inside a name that is being typed belongs to it.
    private func isTypedSpace(_ event: NSEvent) -> Bool {
        KeyChord(event) == KeyChord([], .space) && typeSelect.isTyping(at: event.timestamp)
    }

    /// Shows a new selection at once and not only when the observation tells of it.
    private func perform(_ command: Command) {
        window.perform(command)
        // To look up 100,000 names takes a third of the time of Select All.
        let isEveryRow =
            command == .selectAll && folder.selection.names.count == dataSource.rows.order.count
            && dataSource.shows(folder.listing.rows)
        followSelection(in: isEveryRow ? IndexSet(dataSource.rows.order.indices) : nil)
    }

    /// The arrow keys are not left to the table, which goes on from the row that it has itself selected last (see also
    /// `selectionIndexesForProposedSelection`).
    private static func step(for chord: KeyChord) -> (Selection.Direction, extends: Bool)? {
        guard chord.modifiers.isSubset(of: .shift) else { return nil }
        switch chord.key {
        case .up: return (.up, chord.modifiers == .shift)
        case .down: return (.down, chord.modifiers == .shift)
        default: return nil
        }
    }

    /// nil for a key other than → and ←.
    private static func isForward(_ chord: KeyChord) -> Bool? {
        switch chord {
        case KeyChord([], .right): true
        case KeyChord([], .left): false
        default: nil
        }
    }

    /// Whether the keys are for this tab. One that comes after ⇥ and before the focus has moved is for the other pane.
    private var isActive: Bool { window.pane(window.activePane).currentTab === tab && folder.isActive }

    /// Shows a selection that a key has just made in the active pane, whose view follows it by itself if it is another.
    private func show(_ name: FileName?) {
        followSelection()
        if isActive, let name { scrollToVisible(name) }
    }

    /// The table reports no change for a click on the only selected row, but that clears the focus row too.
    private func willClick(with event: NSEvent) {
        onClick?()
        typeSelect = TypeSelect()
        if !event.modifierFlags.contains(.command), folder.selection.focusRow != nil {
            folder.selection.focusRow = nil
            followSelection()
        }
    }

    /// Also called for the header and for the space below the rows. A second ⌘-click takes the row out of the selection,
    /// and Open would open the other items.
    @objc private func didDoubleClick() {
        if table.clickedRow >= 0, table.isRowSelected(table.clickedRow) { window.perform(.open) }
    }

    // MARK: - The focus row

    /// The focus row, if it is to be drawn: only in the active pane.
    var shownFocusRow: FileName? {
        isActive ? folder.selection.focusRow : nil
    }

    func showFocusRow() {
        let focusRow = shownFocusRow.flatMap(dataSource.row)
        table.enumerateAvailableRowViews { view, row in
            (view as? ListRowView)?.isFocusRow = row == focusRow
        }
    }

    func observeActivePane() {
        track(for: self) {
            _ = window.activePane
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeActivePane()
                controller?.showFocusRow()
            }
        }
    }
}
