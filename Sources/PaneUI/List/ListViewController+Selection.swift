import AppCore
import AppKit
import VFS

/// The table owns the interaction and the model the names (ui.md section 2.5).
extension ListViewController {
    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isChangingTable, !isStale else { return }
        // VoiceOver selects without a click.
        if !folder.isActive { onUse?() }
        let old = folder.selection.names
        let names = Set(
            table.selectedRowIndexes.lazy.map { [rows = dataSource.rows] in rows.entries[Int(rows.order[$0])].name })
        guard names != old else { return }
        var selection = folder.selection
        selection.names = names
        selection.anchor = anchor(after: old, and: selection)
        // Switching one row on or off leaves the focus row where it is (`Selection.toggle`).
        if !modifierFlags().contains(.command) || abs(names.count - old.count) != 1 {
            selection.focusRow = nil
        }
        setSelection(selection)
    }

    /// Extends by the model's anchor on ⇧-click and ⇧-drag. The table keeps its own anchor as a row number, which is
    /// another row after a batch above, a re-sort or a selection made elsewhere.
    public func tableView(
        _ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet
    ) -> IndexSet {
        // The row under the mouse, also during a drag; -1 when the step does not come from the mouse.
        let target = table.clickedRow
        let flags = modifierFlags()
        guard !isStale, target >= 0, flags.contains(.shift), !flags.contains(.command) else { return proposed }
        var selection = folder.selection
        selection.extend(to: dataSource.entry(at: target).name, in: dataSource.names)
        return dataSource.rows(of: selection.names)
    }

    /// The anchor after a step in the table, by the rules of `Selection`, which are the table's own.
    private func anchor(after old: Set<FileName>, and new: Selection) -> FileName? {
        if new.names.count <= 1 { return new.names.first }
        if modifierFlags().contains(.shift) {
            // ⇧ keeps the anchor. Without a selected one the table starts at the last selected row or the first row.
            if let anchor = new.anchor, old.contains(anchor), new.names.contains(anchor) { return anchor }
            return dataSource.entry(at: dataSource.rows(of: old).last ?? 0).name
        }
        // Comparing the names takes long for 100,000 rows, so only after a step that can be one row.
        guard abs(new.names.count - old.count) == 1 else { return new.anchor }
        let changed = new.names.symmetricDifference(old)
        guard changed.count == 1, let name = changed.first else { return new.anchor }
        if new.names.contains(name) { return name }
        var toggled = folder.selection
        toggled.toggle(name, in: dataSource.names)
        return toggled.anchor
    }

    /// Makes the table show the selection of the model. `rows` are its rows, for a caller that knows them.
    func selectNames(in rows: IndexSet? = nil) {
        shownSelection = folder.selection
        let rows = rows ?? dataSource.rows(of: folder.selection.names)
        if rows != table.selectedRowIndexes {
            changeTable { table.selectRowIndexes(rows, byExtendingSelection: false) }
        }
        showFocusRow()
    }

    /// Shows a selection that was not made in the table, and scrolls to a focus row that has moved.
    func followSelection(in rows: IndexSet? = nil) {
        guard !isStale, folder.selection != shownSelection else { return }
        let old = shownSelection.focusRow
        if folder.selection.names == shownSelection.names {
            shownSelection = folder.selection
            showFocusRow()
        } else {
            selectNames(in: rows)
        }
        if let focusRow = folder.selection.focusRow, focusRow != old { scrollToVisible(focusRow) }
    }

    func scrollToVisible(_ name: FileName) {
        guard let row = dataSource.row(of: name) else { return }
        table.scrollRowToVisible(row)
        dropPendingAnchor()
    }

    /// Selected names that have no selected row. Some may still arrive.
    var hasUnlistedNames: Bool {
        folder.selection.names.count != table.numberOfSelectedRows
    }

    /// Selects those of the new rows whose names were selected before they arrived.
    func selectArrived(_ inserted: IndexSet) {
        let names = folder.selection.names
        let rows = inserted.filteredIndexSet { names.contains(dataSource.entry(at: $0).name) }
        if !rows.isEmpty {
            changeTable { table.selectRowIndexes(rows, byExtendingSelection: true) }
        }
    }

    /// Only for a complete listing: before that the names may still arrive.
    func dropUnlistedNames() {
        guard hasUnlistedNames else { return }
        let listed = Set(dataSource.rows(of: folder.selection.names).map { dataSource.entry(at: $0).name })
        if listed.count != folder.selection.names.count {
            var selection = folder.selection
            selection.names = listed
            setSelection(selection)
        }
    }

    /// Follows changes that are made elsewhere.
    func observeSelection() {
        track(for: self) {
            _ = folder.selection
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeSelection()
                controller?.followSelection()
            }
        }
    }

    /// The table shows this selection already, so it is not told.
    private func setSelection(_ selection: Selection) {
        shownSelection = selection
        folder.selection = selection
        showFocusRow()
    }
}
