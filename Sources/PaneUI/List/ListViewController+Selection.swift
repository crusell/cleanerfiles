import AppCore
import AppKit
import VFS

/// The table owns the interaction and the model the names (ui.md section 2.5).
extension ListViewController {
    public func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isChangingTable, !isStale else { return }
        let old = tab.selection.names
        let names = Set(table.selectedRowIndexes.map { dataSource.entry(at: $0).name })
        guard names != old else { return }
        var selection = tab.selection
        selection.names = names
        selection.anchor = anchor(after: old, and: selection)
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
        let rows = dataSource.rows
        var selection = tab.selection
        selection.extend(
            to: dataSource.entry(at: target).name, in: rows.order.lazy.map { rows.entries[Int($0)].name })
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
        // Switched off: the next selected row, else the one before (`Selection.toggle`).
        guard let row = dataSource.row(of: name) else { return new.anchor }
        let selected = table.selectedRowIndexes
        let neighbour = selected.integerGreaterThan(row) ?? selected.integerLessThan(row)
        return neighbour.map { dataSource.entry(at: $0).name }
    }

    /// Makes the table show the selection of the model.
    func selectNames() {
        let rows = dataSource.rows(of: tab.selection.names)
        if rows != table.selectedRowIndexes {
            changeTable { table.selectRowIndexes(rows, byExtendingSelection: false) }
        }
    }

    /// Selected names that have no selected row. Some may still arrive.
    var hasUnlistedNames: Bool {
        tab.selection.names.count != table.numberOfSelectedRows
    }

    /// Selects those of the new rows whose names were selected before they arrived.
    func selectArrived(_ inserted: IndexSet) {
        let rows = inserted.filteredIndexSet { tab.selection.names.contains(dataSource.entry(at: $0).name) }
        if !rows.isEmpty {
            changeTable { table.selectRowIndexes(rows, byExtendingSelection: true) }
        }
    }

    /// Only for a complete listing: before that the names may still arrive.
    func dropUnlistedNames() {
        guard hasUnlistedNames else { return }
        let listed = Set(dataSource.rows(of: tab.selection.names).map { dataSource.entry(at: $0).name })
        if listed.count != tab.selection.names.count {
            var selection = tab.selection
            selection.names = listed
            setSelection(selection)
        }
    }

    /// Follows changes that are made elsewhere.
    func observeSelection() {
        guard !isObservingSelection else { return }
        isObservingSelection = true
        track {
            _ = tab.selection
        } onChange: { controller in
            controller.isObservingSelection = false
            guard !controller.isSettingSelection else { return }
            Task { [weak controller] in
                guard let controller else { return }
                controller.observeSelection()
                if !controller.isStale {
                    controller.selectNames()
                }
            }
        }
    }

    /// The table shows this selection already, so it is not told.
    private func setSelection(_ selection: Selection) {
        isSettingSelection = true
        tab.selection = selection
        isSettingSelection = false
        observeSelection()
    }
}
