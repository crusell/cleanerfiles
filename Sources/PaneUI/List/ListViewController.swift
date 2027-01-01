import AppCore
import AppKit
import Observation
import VFS

/// The list view of one tab (ui.md sections 2.3 to 2.6), or one column of its column view.
@MainActor
public final class ListViewController: FileViewController {
    private let isColumn: Bool
    package let table: FileTable

    private var metrics: ListMetrics
    private let text = ListText()
    /// → (true) and ←. Set in column view.
    var onSideways: ((_ isForward: Bool) -> Void)?

    public convenience init(tab: TabModel, window: WindowModel) {
        self.init(tab: tab, window: window, table: FileTable(), icons: LocalIcons())
    }

    /// Shows the tab, unless a column of it is given.
    package init(
        tab: TabModel, window: WindowModel, table: FileTable, icons: LocalIcons, column: FolderColumn? = nil
    ) {
        isColumn = column != nil
        self.table = table
        metrics = ListMetrics(density: window.density, textSize: window.listTextSize)
        super.init(tab: tab, window: window, folder: column ?? tab, content: table, icons: icons)
    }

    // MARK: - View

    public override func loadView() {
        table.style = .inset
        table.rowSizeStyle = .custom
        table.usesAutomaticRowHeights = false
        table.rowHeight = metrics.rowHeight
        table.usesAlternatingRowBackgroundColors = !isColumn
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsTypeSelect = false
        // A width in the tab's columns is one that the user has chosen.
        table.columnAutoresizingStyle = isColumn ? .firstColumnOnlyAutoresizingStyle : .noColumnAutoresizing
        table.setAccessibilityIdentifier(isColumn ? "pane.column" : "pane.list")
        if isColumn { table.headerView = nil }
        table.dataSource = self
        table.delegate = self
        for isLocal in [true, false] { table.setDraggingSourceOperationMask(Self.dragOperations, forLocal: isLocal) }
        let menu = NSMenu()
        menu.delegate = self
        table.headerView?.menu = menu

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !isColumn
        scrollView.autohidesScrollers = true
        view = scrollView
    }

    public override func viewDidLoad() {
        table.target = self
        table.doubleAction = #selector(didDoubleClick)
        showSettings()
        super.viewDidLoad()
    }

    /// Also called for the header and for the space below the rows. A second ⌘-click takes the row out of the selection,
    /// and Open would open the other items.
    @objc private func didDoubleClick() {
        if table.clickedRow >= 0, table.isRowSelected(table.clickedRow) { window.perform(.open) }
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        if isColumn { table.sizeToFit() }
        placeRenameEditor()
        loadIcons()
        parentRowMayHaveMoved()
    }

    // MARK: - Cells

    /// Reads only the entry and the caches (ui.md section 2.6). Without an entry it is a cell of the parent row.
    private func configure(_ cell: ListCellView, for field: ColumnSpec.Field, with entry: Entry?) {
        let isName = field == .name
        guard let entry else {
            cell.show(
                ListCellView.Content(
                    text: isName ? ".." : "", icon: isName ? parentRowIcon : nil, isName: isName, isDimmed: false,
                    alignment: field.alignment, spokenText: isName ? parentRowText : ""),
                metrics: metrics)
            return
        }
        let isCut = isName && isCut(entry)
        cell.show(
            ListCellView.Content(
                text: field == .kind ? kinds.text(for: entry) : text.text(for: field, of: entry),
                icon: isName ? icon(for: entry) : nil,
                isName: isName, isDimmed: isName && (entry.isHidden || isCut), alignment: field.alignment,
                hasChevron: isColumn && entry.isFolder, spokenText: isCut ? Self.spokenCut(entry.name.display) : nil,
                isBusy: isName && isBusy(entry.name)),
            metrics: metrics)
    }

    /// Updates the cells that exist, which are a few more than the visible ones.
    override func rewriteItems(_ isIncluded: (Int) -> Bool = { _ in true }) {
        table.enumerateAvailableRowViews { rowView, row in
            guard dataSource.allRows.contains(row), isIncluded(row) else { return }
            let entry = dataSource.listedEntry(at: row)
            for (index, column) in table.tableColumns.enumerated() {
                if let field = (column as? ListTableColumn)?.field,
                    let cell = rowView.view(atColumn: index) as? ListCellView
                {
                    configure(cell, for: field, with: entry)
                }
            }
        }
    }

    /// The table draws it, and nothing for a drop that is not allowed.
    override func showDropPlace(_ place: DropPlace?) {
        switch place {
        case .row(let row): table.setDropRow(row, dropOperation: .on)
        case .folder: table.setDropRow(-1, dropOperation: .on)
        case nil: break
        }
    }

    override var iconSize: CGFloat { metrics.iconSize }

    override var nameFont: NSFont { metrics.nameFont }

    /// From the text of the name to the end of its column. The field draws its text a little inside its frame.
    override func nameRect(ofRow row: Int) -> NSRect {
        let column = table.column(withIdentifier: ColumnSpec.Field.name.identifier)
        let cell = table.frameOfCell(atColumn: column, row: row)
        let inset = metrics.iconSize + 1
        return NSRect(x: cell.minX + inset, y: cell.minY, width: max(0, cell.width - inset), height: cell.height)
    }

    override func moveSideways(isForward: Bool, _ modifiers: KeyChord.Modifiers) -> Bool {
        guard modifiers.isEmpty, let onSideways else { return false }
        onSideways(isForward)
        return true
    }

    // MARK: - Settings

    private func observeSettings() {
        track(for: self) {
            _ = tab.sort
            _ = tab.shownColumns
            _ = window.density
            _ = window.listTextSize
        } onChange: { controller in
            Task { [weak controller] in controller?.showSettings() }
        }
    }

    /// Each part does nothing when the table is so already, which is the case after a change made in the table.
    private func showSettings() {
        observeSettings()
        changeView {
            showColumns()
            showSort()
            showMetrics()
        }
        placeRenameEditor()
    }

    private func showMetrics() {
        let metrics = ListMetrics(density: window.density, textSize: window.listTextSize)
        guard metrics != self.metrics else { return }
        let position = topRows()
        let scale = metrics.rowHeight / self.metrics.rowHeight
        self.metrics = metrics
        table.rowHeight = metrics.rowHeight
        table.tile()
        rewriteItems()
        restore(position.map { ($0.name, $0.offset * scale) })
        loadIcons()
        parentRowMayHaveMoved()
    }

    private func showSort() {
        let key = table.tableColumns.first { ($0 as? ListTableColumn)?.field.sortKey == tab.sort.key }?.identifier
        // The column of the sort key may be switched off.
        let descriptors = key.map { [NSSortDescriptor(key: $0.rawValue, ascending: tab.sort.ascending)] } ?? []
        if table.sortDescriptors.first != descriptors.first {
            table.sortDescriptors = descriptors
        }
    }

    private func headerSortDidChange() {
        guard !isChangingView, let descriptor = table.sortDescriptors.first, let key = descriptor.key,
            let column = table.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(key)) as? ListTableColumn,
            let sortKey = column.field.sortKey
        else { return }
        tab.sort = AppCore.SortDescriptor(key: sortKey, ascending: descriptor.ascending)
    }

    private func showColumns() {
        if isColumn {
            if table.tableColumns.isEmpty { table.addTableColumn(ListTableColumn(.name)) }
            return
        }
        let columns = tab.shownColumns
        let identifiers = Set(columns.map(\.field.identifier))
        for column in table.tableColumns where !identifiers.contains(column.identifier) {
            table.removeTableColumn(column)
        }
        for (index, spec) in columns.enumerated() {
            var current = table.column(withIdentifier: spec.field.identifier)
            if current < 0 {
                table.addTableColumn(ListTableColumn(spec.field))
                current = table.numberOfColumns - 1
            }
            if current != index {
                table.moveColumn(current, toColumn: index)
            }
            let width = spec.width.map { CGFloat($0) } ?? spec.field.defaultWidth
            if table.tableColumns[index].width != width {
                table.tableColumns[index].width = width
            }
        }
    }

    @objc private func toggleColumn(_ item: NSMenuItem) {
        guard let field = item.representedObject as? ColumnSpec.Field else { return }
        if let index = tab.columns.firstIndex(where: { $0.field == field }) {
            tab.columns.remove(at: index)
        } else {
            tab.columns.append(ColumnSpec(field))
        }
    }
}

// MARK: - NSTableViewDataSource

extension ListViewController: NSTableViewDataSource {
    public func numberOfRows(in tableView: NSTableView) -> Int {
        dataSource.rowCount
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        headerSortDidChange()
    }

    // MARK: Drag and drop

    public func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        dragWriter(forRow: row)
    }

    public func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
        forRowIndexes rowIndexes: IndexSet
    ) {
        dragBegan(session, rows: rowIndexes)
    }

    public func tableView(
        _ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
        operation: NSDragOperation
    ) {
        dragEnded(session)
    }

    public func tableView(
        _ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        table.answerDrop { dragUpdated(info, over: dropOperation == .on && row >= 0 ? row : nil) }
    }

    public func tableView(
        _ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        performDrop(info)
    }
}

// MARK: - NSTableViewDelegate

extension ListViewController: NSTableViewDelegate {
    public func tableViewSelectionDidChange(_ notification: Notification) {
        viewSelectionDidChange()
    }

    /// Extends by the model's anchor on ⇧-click and ⇧-drag. The table keeps its own anchor as a row number, which is
    /// another row after a batch above, a re-sort or a selection made elsewhere. The parent row is never selected, and
    /// counts as the first entry there.
    public func tableView(
        _ tableView: NSTableView, selectionIndexesForProposedSelection proposed: IndexSet
    ) -> IndexSet {
        // The row under the mouse, also during a drag; -1 when the step does not come from the mouse.
        let target = table.clickedRow
        let flags = modifierFlags()
        guard !isStale, target >= 0, flags.contains(.shift), !flags.contains(.command) else {
            guard dataSource.hasParentRow else { return proposed }
            return proposed.subtracting([ListingDataSource.parentRow])
        }
        let entryRows = dataSource.entryRows
        guard !entryRows.isEmpty else { return [] }
        var selection = folder.selection
        selection.extend(
            to: dataSource.entry(at: max(target, entryRows.lowerBound)).name, in: dataSource.names)
        return dataSource.rows(of: selection.names)
    }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn as? ListTableColumn else { return nil }
        let cell: ListCellView
        if let reused = table.makeView(withIdentifier: column.identifier, owner: nil) as? ListCellView {
            cell = reused
        } else {
            cell = ListCellView()
            cell.identifier = column.identifier
        }
        configure(cell, for: column.field, with: dataSource.listedEntry(at: row))
        return cell
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("row")
        if let reused = table.makeView(withIdentifier: identifier, owner: nil) as? ListRowView { return reused }
        let rowView = ListRowView()
        rowView.identifier = identifier
        return rowView
    }

    /// Called for reused row views too.
    public func tableView(_ tableView: NSTableView, didAdd rowView: NSTableRowView, forRow row: Int) {
        raiseRenameEditorLater()
        guard dataSource.allRows.contains(row) else { return }
        rowView.setAccessibilityIdentifier(
            dataSource.listedEntry(at: row).map { "pane.list.row." + $0.name.display } ?? "pane.list.parentRow")
        (rowView as? ListRowView)?.isFocusRow = isFocusRow(row)
    }

    public func tableViewColumnDidMove(_ notification: Notification) {
        guard !isChangingView else { return }
        let columns = tab.shownColumns
        tab.shownColumns = table.tableColumns.compactMap { column in
            columns.first { $0.field.identifier == column.identifier }
        }
        placeRenameEditor()
    }

    public func tableViewColumnDidResize(_ notification: Notification) {
        placeRenameEditor()
        guard !isChangingView, !isColumn, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
            let index = tab.shownColumns.firstIndex(where: { $0.field.identifier == column.identifier })
        else { return }
        tab.shownColumns[index].width = Double(column.width)
    }
}

// MARK: - The header's menu

extension ListViewController: NSMenuDelegate {
    /// Name is always there. Tags and the backends' own values have no source yet.
    private static let optionalFields: [ColumnSpec.Field] = [.modified, .size, .kind, .created, .permissions, .owner]

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.items = Self.optionalFields.map { field in
            let item = NSMenuItem(title: field.title, action: #selector(toggleColumn), keyEquivalent: "")
            item.target = self
            item.representedObject = field
            item.state = tab.columns.contains { $0.field == field } ? .on : .off
            return item
        }
    }
}

private final class ListTableColumn: NSTableColumn {
    let field: ColumnSpec.Field

    init(_ field: ColumnSpec.Field) {
        self.field = field
        super.init(identifier: field.identifier)
        title = field.title
        headerCell.alignment = field.alignment
        headerCell.setAccessibilityIdentifier("pane.list.header." + field.identifier.rawValue)
        if field.sortKey != nil {
            sortDescriptorPrototype = NSSortDescriptor(key: field.identifier.rawValue, ascending: true)
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }
}
