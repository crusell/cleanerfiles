import AppCore
import AppKit
import VFS

extension ListViewController {
    func connectKeyboard() {
        table.onKeyDown = { [weak self] in self?.keyDown($0) ?? false }
        table.onMouseDown = { [weak self] in self?.willClick(with: $0) }
        table.onCommand = { [weak self] in self?.perform($0) }
        table.isCommandEnabled = { [weak self] in self?.window.state(of: $0).isEnabled ?? false }
    }

    /// Returns whether the key is used. A chord with ⌘ or ⌃ or a function key gets here only when no menu has taken it.
    private func keyDown(_ event: NSEvent) -> Bool {
        let chord = KeyChord(event)
        // A space inside a name that is being typed belongs to it.
        let isTyped = chord == KeyChord([], .space) && typeSelect.isTyping(at: event.timestamp)
        if !isTyped, let command = chord.flatMap(KeyBindingTable.cleaner.command) {
            typeSelect = TypeSelect()
            if command == .cancel { table.cancelOperation(nil) } else { perform(command) }
        } else if let (direction, extends) = chord.flatMap(Self.step(for:)) {
            typeSelect = TypeSelect()
            step(direction, extends: extends)
        } else if let text = typeSelect.add(event) {
            selectFirst(startingWith: text)
        } else {
            return false
        }
        return true
    }

    /// Shows a new selection at once and not only when the observation tells of it.
    private func perform(_ command: Command) {
        window.perform(command)
        // To look up 100,000 names takes a third of the time of Select All.
        let isEveryRow =
            command == .selectAll && tab.selection.names.count == dataSource.rows.order.count
            && dataSource.shows(tab.listing.rows)
        followSelection(in: isEveryRow ? IndexSet(dataSource.rows.order.indices) : nil)
    }

    private static func step(for chord: KeyChord) -> (Selection.Direction, extends: Bool)? {
        guard chord.modifiers.isSubset(of: .shift) else { return nil }
        switch chord.key {
        case .up: return (.up, chord.modifiers == .shift)
        case .down: return (.down, chord.modifiers == .shift)
        default: return nil
        }
    }

    /// A key can come after ⇥ and before the focus has moved, and is then for the other pane, whose view follows the
    /// model.
    private var activeTab: TabModel { window.pane(window.activePane).currentTab }

    /// Not left to the table, which goes on from the row that it has itself selected last (see also
    /// `selectionIndexesForProposedSelection`).
    private func step(_ direction: Selection.Direction, extends: Bool) {
        let tab = activeTab
        let names = tab.listing.rows.orderedNames
        let row = extends ? tab.selection.extend(direction, in: names) : tab.selection.move(direction, in: names)
        followSelection()
        if tab === self.tab { row.map(scrollToVisible) }
    }

    private func selectFirst(startingWith text: String) {
        let tab = activeTab
        guard let name = tab.listing.rows.firstName(startingWith: text) else { return }
        tab.selection.select(name)
        followSelection()
        if tab === self.tab { scrollToVisible(name) }
    }

    /// The table reports no change for a click on the only selected row, but that clears the focus row too.
    private func willClick(with event: NSEvent) {
        typeSelect = TypeSelect()
        if !event.modifierFlags.contains(.command), tab.selection.focusRow != nil {
            tab.selection.focusRow = nil
            followSelection()
        }
    }

    // MARK: - The focus row

    /// The focus row, if it is to be drawn: only in the active pane.
    var shownFocusRow: FileName? {
        activeTab === tab ? tab.selection.focusRow : nil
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
