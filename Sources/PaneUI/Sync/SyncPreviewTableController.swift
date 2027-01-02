import AppCore
import AppKit
import EngineProtocol
import Observation

/// The preview of a sync, one row per entry that shows (ui.md section 9.3). It follows the preview: new rows are loaded,
/// and a changed action is written into the cells that exist.
public final class SyncPreviewTableController: NSViewController {
    enum Column: String, CaseIterable {
        case check, left, action, right, reason

        var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
    }

    let rows: SyncPreviewRows
    let table = SyncTable()
    private let titles: (left: String, right: String)
    private(set) var shown: [SyncPreview.Row] = []
    /// Opens a menu below a rectangle of the table, and returns when it has closed.
    var popUp: (NSMenu, NSRect, NSTableView) -> Void = { menu, rect, table in
        menu.popUp(positioning: nil, at: NSPoint(x: rect.minX, y: rect.maxY), in: table)
    }
    /// The value of the row that was made last: its cells are asked for one after the other.
    private var last: (row: SyncPreview.Row, content: SyncPreviewRowContent)?

    private var preview: SyncPreview { rows.preview }

    /// `left` and `right` are the names of the two folders, for the headers.
    public init(rows: SyncPreviewRows, left: String, right: String) {
        self.rows = rows
        titles = (
            String(localized: "sync.column.left \(VisibleName.isolated(left))", bundle: .module),
            String(localized: "sync.column.right \(VisibleName.isolated(right))", bundle: .module)
        )
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    public override func loadView() {
        for column in Column.allCases { table.addTableColumn(makeColumn(column)) }
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 8, height: 0)
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = false
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel(SyncTexts.text("sync.table.label", "Sync Preview"))
        table.onKey = { [weak self] in self?.keyDown(with: $0) ?? false }
        table.target = self
        table.action = #selector(clicked)
        table.menu = NSMenu()
        table.menu?.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        view = scroll
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        followRows()
        followActions()
    }

    public func focusTable() {
        view.window?.makeFirstResponder(table)
    }

    private func makeColumn(_ column: Column) -> NSTableColumn {
        let made = NSTableColumn(identifier: column.identifier)
        let (title, width, minimum): (String, CGFloat, CGFloat) =
            switch column {
            case .check: ("", 20, 20)
            case .left: (titles.left, 360, 160)
            case .action: (SyncTexts.text("sync.column.action", "Action"), 130, 110)
            case .right: (titles.right, 360, 160)
            case .reason: (SyncTexts.text("sync.column.reason", "Reason"), 260, 100)
            }
        made.title = title
        made.width = width
        made.minWidth = minimum
        made.resizingMask =
            column == .check || column == .action ? .userResizingMask : [.autoresizingMask, .userResizingMask]
        if column == .check {
            made.maxWidth = width
            made.headerCell.setAccessibilityLabel(SyncTexts.text("sync.column.include", "Include"))
        }
        return made
    }

    // MARK: - Following the preview

    private func followRows() {
        let new = withObservationTracking {
            preview.rows
        } onChange: { [weak self] in
            Task { @MainActor in self?.followRows() }
        }
        show(new)
    }

    private func followActions() {
        withObservationTracking {
            // Reads the changes of the user.
            _ = preview.isOverridden(0)
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.updateCells()
                self?.followActions()
            }
        }
    }

    /// A folder that opens or closes only inserts or removes its rows: a reload makes every cell anew, which took too
    /// long.
    private func show(_ new: [SyncPreview.Row]) {
        guard new != shown else { return }
        let old = shown
        let limit = min(old.count, new.count)
        var start = 0
        while start < limit, old[start].id == new[start].id { start += 1 }
        var end = 0
        while end < limit - start, old[old.count - end - 1].id == new[new.count - end - 1].id { end += 1 }
        let removed = IndexSet(integersIn: start..<(old.count - end))
        let inserted = IndexSet(integersIn: start..<(new.count - end))
        let selected = selectedIDs
        shown = new
        // The actions are as they were, and so is what is in the folders.
        last = nil
        if removed.isEmpty || inserted.isEmpty {
            table.beginUpdates()
            table.removeRows(at: removed, withAnimation: [])
            table.insertRows(at: inserted, withAnimation: [])
            table.endUpdates()
            // The folder itself shows that it is open or closed.
            writeCells()
        } else {
            table.reloadData()
            let indexes = IndexSet(new.indices.filter { selected.contains(new[$0].id) })
            table.selectRowIndexes(indexes, byExtendingSelection: false)
        }
    }

    /// After a change of an action.
    private func updateCells() {
        last = nil
        rows.actionsChanged()
        writeCells()
    }

    /// Writes what has changed into the cells that exist; no row is loaded again.
    private func writeCells() {
        table.enumerateAvailableRowViews { _, row in
            guard row < shown.count else { return }
            let content = content(of: shown[row])
            for (index, column) in table.tableColumns.enumerated() {
                if let cell = table.view(atColumn: index, row: row, makeIfNecessary: false) as? SyncCell,
                    let kind = Column(rawValue: column.identifier.rawValue)
                {
                    cell.show(content, in: kind)
                }
            }
        }
    }

    private func content(of row: SyncPreview.Row) -> SyncPreviewRowContent {
        if let last, last.row == row { return last.content }
        let content = rows.content(of: row)
        last = (row, content)
        return content
    }

    // MARK: - Actions

    private var selectedIDs: Set<Int> {
        Set(table.selectedRowIndexes.compactMap { $0 < shown.count ? shown[$0].id : nil })
    }

    /// The selected rows when `id` is one of them, and else that row alone.
    private func targets(_ id: Int) -> Set<Int> {
        let selected = selectedIDs
        return selected.contains(id) ? selected : [id]
    }

    func choose(_ action: SyncPlanEntry.Action, on id: Int) {
        preview.setAction(action, for: targets(id))
        updateCells()
    }

    /// What the row allows. Empty when there is nothing to choose.
    private func addActions(of row: Int, to menu: NSMenu) {
        guard row >= 0, row < shown.count else { return }
        let id = shown[row].id
        for action in content(of: shown[row]).choices {
            let item = NSMenuItem(title: SyncTexts.choice(action), action: #selector(choose(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = (action, id)
            menu.addItem(item)
        }
    }

    @objc private func choose(_ item: NSMenuItem) {
        if let (action, id) = item.representedObject as? (SyncPlanEntry.Action, Int) { choose(action, on: id) }
    }

    private func openActions(of row: Int) {
        let menu = NSMenu()
        addActions(of: row, to: menu)
        guard !menu.items.isEmpty else { return }
        popUp(
            menu, table.frameOfCell(atColumn: table.column(withIdentifier: Column.action.identifier), row: row), table)
    }

    @objc private func clicked() {
        if table.clickedColumn == table.column(withIdentifier: Column.action.identifier) {
            openActions(of: table.clickedRow)
        }
    }

    func setIncluded(_ isIncluded: Bool, on id: Int) {
        preview.setIncluded(isIncluded, for: targets(id))
        updateCells()
    }

    private func setExpanded(_ isExpanded: Bool, _ id: Int) {
        preview.setExpanded(isExpanded, id)
        show(preview.rows)
    }

    // MARK: - Keys

    /// Space, ↩, ← and →; the table moves with the other arrows itself.
    private func keyDown(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { return false }
        let selected = table.selectedRowIndexes.filter { $0 < shown.count }.map { shown[$0] }
        switch event.charactersIgnoringModifiers?.unicodeScalars.first?.value {
        case 0x20:
            let checks = selected.map { content(of: $0) }.filter(\.canCheck)
            guard !checks.isEmpty else { break }
            preview.setIncluded(checks.contains { $0.check != .on }, for: Set(selected.map(\.id)))
            updateCells()
        case 0x0D, 0x03:
            if let row = table.selectedRowIndexes.first { openActions(of: row) }
        case UInt32(NSRightArrowFunctionKey):
            for row in selected where row.isExpandable && !row.isExpanded { setExpanded(true, row.id) }
        case UInt32(NSLeftArrowFunctionKey):
            let open = selected.filter(\.isExpanded)
            for row in open { setExpanded(false, row.id) }
            // From an item to its folder.
            if open.isEmpty, let index = table.selectedRowIndexes.first,
                let parent = shown.prefix(index).lastIndex(where: { $0.depth < shown[index].depth })
            {
                table.selectRowIndexes([parent], byExtendingSelection: false)
                table.scrollRowToVisible(parent)
            }
        default: return false
        }
        return true
    }
}

extension SyncPreviewTableController: NSTableViewDataSource, NSTableViewDelegate {
    public func numberOfRows(in tableView: NSTableView) -> Int { shown.count }

    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue), row < shown.count
        else { return nil }
        let id = shown[row].id
        let cell =
            tableView.makeView(withIdentifier: column.identifier, owner: nil) as? SyncCell
            ?? {
                let cell: SyncCell =
                    switch column {
                    case .check: SyncCheckCell()
                    case .left, .right: SyncSideCell()
                    case .action: SyncActionCell()
                    case .reason: SyncReasonCell()
                    }
                cell.identifier = column.identifier
                return cell
            }()
        cell.onToggle = { [weak self] isOn in self?.setIncluded(isOn, on: id) }
        (cell as? SyncActionCell)?.onPress = { [weak self] in
            guard let self, let row = shown.firstIndex(where: { $0.id == id }) else { return }
            openActions(of: row)
        }
        cell.onDisclose = { [weak self] in
            guard let self, let shownRow = shown.first(where: { $0.id == id }) else { return }
            setExpanded(!shownRow.isExpanded, id)
        }
        cell.show(content(of: shown[row]), in: column)
        return cell
    }

    public func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let view = TransferRowView()
        view.label = { [weak self, weak tableView] view in
            guard let self, let row = tableView?.row(for: view), row >= 0, row < shown.count else { return nil }
            return content(of: shown[row]).accessibilityLabel
        }
        return view
    }
}

extension SyncPreviewTableController: NSMenuDelegate {
    /// The context menu, which has the same actions.
    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        addActions(of: table.clickedRow, to: menu)
    }
}

final class SyncTable: NSTableView {
    var onKey: ((NSEvent) -> Bool)?

    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }
}
