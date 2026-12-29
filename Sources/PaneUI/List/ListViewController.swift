import AppCore
import AppKit
import Observation
import UniformTypeIdentifiers
import VFS
import os

/// The file view of one tab: the list or the columns.
@MainActor
package protocol FileView: NSViewController {
    var tab: TabModel { get }
    /// The table of the tab's folder, which has the focus when the file view has it.
    var table: FileTable { get }
}

/// The list view of one tab (ui.md sections 2.3 to 2.6), or one column of its column view. It serves that tab, or that
/// column, for life.
///
/// It takes the rows of the listing once, as a baseline, and then applies every update of the listing in order. A
/// navigation makes the baseline stale: what is still queued belongs to the old folder and is dropped, and a new
/// baseline is taken.
@MainActor
public final class ListViewController: NSViewController, FileView {
    private static let signposter = OSSignposter(subsystem: "org.crusell.cleanerfiles", category: "PaneUI")
    /// Without a scroll event for this long, scrolling has settled.
    private static let scrollPause = Duration.milliseconds(100)

    package let tab: TabModel
    let window: WindowModel
    /// Whose rows and selection it shows: the tab, or one of its columns.
    let folder: any ShownFolder
    private let isColumn: Bool
    package let table: FileTable
    /// Its document view is set once and never replaced (ui.md section 1.3).
    package let scrollView = NSScrollView()
    let dataSource: ListingDataSource

    /// For tests: called inside the "apply" signpost interval, after an update has been applied.
    package var didApply: (@MainActor (ListingUpdate) -> Void)?
    /// For measurements: the duration of each signpost interval, because `OSLogStore` does not return the signposts of
    /// its own process.
    package var didMeasure: (@MainActor (_ interval: StaticString, Duration) -> Void)?
    /// Replaced by tests, which must not depend on the keys that somebody holds down.
    var modifierFlags: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    /// Called with every baseline and after every update.
    var onRowsChange: (() -> Void)?
    /// → (true) and ←, which the list itself does not use.
    var onSideways: ((_ isForward: Bool) -> Void)?
    /// Called before the table deals with a click, and before a selection made in another way in a column that is not
    /// the active one.
    var onUse: (() -> Void)?

    /// Raised with every baseline, so that an update for an older one is recognised.
    private(set) var generation = 0
    /// The tab has navigated, and the baseline of the new folder has not been taken yet.
    private(set) var isStale = false
    private var following: Task<Void, Never>?

    /// The controller itself changes the table, so what the table reports is not the user's doing.
    private(set) var isChangingTable = false
    /// The selection of the model that the table has last been given or has itself made.
    var shownSelection = Selection()
    var typeSelect = TypeSelect()
    /// The row to scroll to as soon as it has arrived.
    private var pendingAnchor: FileName?
    /// While a column before that of the tab's folder is read for the first time: the folder that leads to the next column
    /// has to be in view.
    private var keepsSelectionInView = false

    private var metrics: ListMetrics
    private let text = ListText()
    private var kinds = KindText()
    private let typeIcons = TypeIcons()
    private let icons: LocalIcons
    private var settling: Task<Void, Never>?

    public convenience init(tab: TabModel, window: WindowModel) {
        self.init(tab: tab, window: window, table: FileTable(), icons: LocalIcons())
    }

    /// Shows the tab, unless a column of it is given.
    package init(
        tab: TabModel, window: WindowModel, table: FileTable, icons: LocalIcons, column: FolderColumn? = nil
    ) {
        self.tab = tab
        folder = column ?? tab
        isColumn = column != nil
        self.window = window
        self.table = table
        self.icons = icons
        dataSource = ListingDataSource(listing: folder.listing)
        metrics = ListMetrics(density: window.density, textSize: window.listTextSize)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        following?.cancel()
        settling?.cancel()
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
        let menu = NSMenu()
        menu.delegate = self
        table.headerView?.menu = menu

        scrollView.documentView = table
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !isColumn
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        view = scrollView
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
        showSettings()
        connectKeyboard()
        observeSelection()
        observeActivePane()
        takeBaseline()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        if isColumn { table.sizeToFit() }
        loadIcons()
    }

    /// Text would let ⇧⌘M start the service "Open man Page in Terminal" (ui.md section 3.2).
    public override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        let isText = [sendType, returnType].contains { type in
            guard let name = type?.rawValue else { return false }
            // A service may name an old pasteboard type, such as NSStringPboardType.
            let contentType =
                UTType(name)
                ?? UTType(tag: name, tagClass: UTTagClass(rawValue: "com.apple.nspboard-type"), conformingTo: nil)
            return contentType?.conforms(to: .text) == true
        }
        return isText ? nil : super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    /// What the table reports during `change` is not taken for the user's doing.
    func changeTable(_ change: () -> Void) {
        let wasChanging = isChangingTable
        isChangingTable = true
        change()
        isChangingTable = wasChanging
    }

    // MARK: - Following the listing

    /// Every navigation raises `visit`, also one to the same location, and does so before it stops the listing.
    private func observeNavigation() {
        track(for: self) {
            _ = folder.visit
        } onChange: { controller in
            controller.isStale = true
            Task { [weak controller] in controller?.takeBaseline() }
        }
    }

    /// Everything here is one step on the main actor, so that no update is missed or applied twice.
    private func takeBaseline() {
        following?.cancel()
        generation += 1
        isStale = false
        typeSelect = TypeSelect()
        observeNavigation()
        icons.removeAll()

        let listing = folder.listing
        let updates = listing.changes
        pendingAnchor = folder.scrollAnchor
        keepsSelectionInView = !folder.isActive && pendingAnchor == nil
        changeTable {
            show(listing.rows)
            reload()
            scrollToTop()
            selectNames()
        }
        rowsDidChange(isComplete: listing.state == .loaded && !listing.isRefreshing)

        following = Task { [weak self, generation] in
            for await update in updates {
                self?.apply(update, of: generation)
            }
        }
    }

    private func apply(_ update: ListingUpdate, of generation: Int) {
        // The task may have been resumed with this update before it was cancelled.
        guard generation == self.generation, !isStale else { return }
        measure("apply") {
            let position = topRows()
            let hadUnlistedNames = hasUnlistedNames
            changeTable {
                show(update.rows)
                switch update.change {
                case .inserted(let inserted):
                    table.beginUpdates()
                    table.insertRows(at: inserted, withAnimation: [])
                    table.endUpdates()
                    if hadUnlistedNames { selectArrived(inserted) }
                    restore(position)
                case .refreshed(let removed, let inserted, let updated):
                    table.beginUpdates()
                    table.removeRows(at: removed, withAnimation: [])
                    table.insertRows(at: inserted, withAnimation: [])
                    table.endUpdates()
                    rewriteCells { updated.contains($0) }
                    selectNames()
                    restore(position)
                case .reset:
                    reload()
                    selectNames()
                    if let selected = table.selectedRowIndexes.first {
                        table.scrollRowToVisible(selected)
                    } else {
                        restore(position)
                    }
                case .stateChanged:
                    break
                }
            }
            rowsDidChange(isComplete: update.state == .loaded && !update.isRefreshing)
            didApply?(update)
        }
    }

    /// The table still has to be told.
    private func show(_ rows: ListingRows) {
        // The view's reference to the old rows is often the last one.
        measure("release") {
            dataSource.show(rows)
        }
    }

    /// A signpost interval around `body`.
    private func measure(_ interval: StaticString, _ body: () -> Void) {
        let start = ContinuousClock.now
        Self.signposter.withIntervalSignpost(interval, around: body)
        didMeasure?(interval, ContinuousClock.now - start)
    }

    private func reload() {
        table.reloadData()
        // Without this the document keeps its old height until a later pass.
        table.tile()
    }

    private func rowsDidChange(isComplete: Bool) {
        if isComplete {
            dropUnlistedNames()
        }
        scrollToPendingAnchor(isComplete: isComplete)
        if keepsSelectionInView, let row = table.selectedRowIndexes.first {
            changeTable { table.scrollRowToVisible(row) }
        }
        if isComplete { keepsSelectionInView = false }
        recordScrollAnchor()
        loadIcons()
        onRowsChange?()
    }

    // MARK: - Scroll position

    /// The header lies over the clip view, so the top of the list is at minus this.
    private var headerHeight: CGFloat { scrollView.contentView.contentInsets.top }

    /// The first y of the list that the header does not cover.
    private var top: CGFloat { scrollView.contentView.bounds.minY + headerHeight }

    private func scroll(to top: CGFloat) {
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin.y = top - headerHeight
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func scrollToTop() {
        scroll(to: 0)
    }

    /// The visible rows from the top, and how far below the header each begins. Empty when the list is at its top.
    private func topRows() -> [(name: FileName, offset: CGFloat)] {
        let top = top
        guard top > 0.5 else { return [] }
        let height = scrollView.contentView.bounds.height - headerHeight
        return rows(in: NSRect(x: 0, y: top, width: 1, height: height)).map {
            (dataSource.entry(at: $0).name, table.rect(ofRow: $0).minY - top)
        }
    }

    /// Puts the first of these rows that is still there back where it was.
    private func restore(_ position: [(name: FileName, offset: CGFloat)]) {
        guard !position.isEmpty, !dataSource.rows.order.isEmpty else {
            scrollToTop()
            return
        }
        for (name, offset) in position {
            if let row = dataSource.row(of: name) {
                scroll(to: table.rect(ofRow: row).minY - offset)
                return
            }
        }
    }

    private func scrollToPendingAnchor(isComplete: Bool) {
        guard let anchor = pendingAnchor else { return }
        if let row = dataSource.row(of: anchor) {
            let target = table.rect(ofRow: row).minY
            changeTable { scroll(to: target) }
            // Rows that are still to come may be needed before it can be the top one.
            if abs(top - target) < 0.5 { pendingAnchor = nil }
        }
        if isComplete { pendingAnchor = nil }
    }

    /// For a key that has moved the selection or the focus row: what it shows must not be scrolled away later.
    func dropPendingAnchor() {
        pendingAnchor = nil
        recordScrollAnchor()
    }

    /// Keeps the anchor of a folder that is not that far yet.
    private func recordScrollAnchor() {
        guard pendingAnchor == nil else { return }
        let anchor = topRows().first?.name
        if folder.scrollAnchor != anchor {
            folder.scrollAnchor = anchor
        }
    }

    @objc private func didScroll() {
        guard !isChangingTable, !isStale else { return }
        // AppKit moves the clip view to its top itself when the header is laid out.
        if top > 0.5 {
            pendingAnchor = nil
            keepsSelectionInView = false
        }
        recordScrollAnchor()
        settling?.cancel()
        settling = Task { [weak self] in
            try? await Task.sleep(for: Self.scrollPause)
            if !Task.isCancelled { self?.loadIcons() }
        }
    }

    // MARK: - Cells

    private func rows(in rect: NSRect) -> Range<Int> {
        Range(table.rows(in: rect)) ?? 0..<0
    }

    /// Reads only the entry and the caches (ui.md section 2.6).
    private func configure(_ cell: ListCellView, for field: ColumnSpec.Field, with entry: Entry) {
        let isName = field == .name
        cell.show(
            ListCellView.Content(
                text: field == .kind ? kinds.text(for: entry) : text.text(for: field, of: entry),
                icon: isName ? icons.cached(for: entry) ?? typeIcons.icon(for: kinds.type(for: entry)) : nil,
                isName: isName, isDimmed: isName && entry.isHidden, alignment: field.alignment,
                hasChevron: isColumn && entry.isFolder),
            metrics: metrics)
    }

    /// Updates the cells that exist, which are a few more than the visible ones.
    private func rewriteCells(_ isIncluded: (Int) -> Bool = { _ in true }) {
        table.enumerateAvailableRowViews { rowView, row in
            guard dataSource.rows.order.indices.contains(row), isIncluded(row) else { return }
            let entry = dataSource.entry(at: row)
            for (index, column) in table.tableColumns.enumerated() {
                if let field = (column as? ListTableColumn)?.field,
                    let cell = rowView.view(atColumn: index) as? ListCellView
                {
                    configure(cell, for: field, with: entry)
                }
            }
        }
    }

    /// Asks for the icons of the visible rows.
    private func loadIcons() {
        guard folder.location.fileSystem == .local, !isStale else { return }
        let visible = rows(in: table.visibleRect).map(dataSource.entry)
        let drawing = LocalIcons.Drawing(
            size: metrics.iconSize, scale: view.window?.backingScaleFactor ?? 1,
            appearance: table.effectiveAppearance.name)
        icons.load(visible, in: folder.location.path, for: drawing) { [weak self] name in
            self?.rewriteCells { self?.dataSource.entry(at: $0).name == name }
        }
    }

    // MARK: - Settings

    private func observeSettings() {
        track(for: self) {
            _ = tab.sort
            _ = tab.columns
            _ = window.density
            _ = window.listTextSize
        } onChange: { controller in
            Task { [weak controller] in controller?.showSettings() }
        }
    }

    /// Each part does nothing when the table is so already, which is the case after a change made in the table.
    private func showSettings() {
        observeSettings()
        changeTable {
            showColumns()
            showSort()
            showMetrics()
        }
    }

    private func showMetrics() {
        let metrics = ListMetrics(density: window.density, textSize: window.listTextSize)
        guard metrics != self.metrics else { return }
        let position = topRows()
        let scale = metrics.rowHeight / self.metrics.rowHeight
        self.metrics = metrics
        table.rowHeight = metrics.rowHeight
        table.tile()
        rewriteCells()
        restore(position.map { ($0.name, $0.offset * scale) })
        loadIcons()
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
        guard !isChangingTable, let descriptor = table.sortDescriptors.first, let key = descriptor.key,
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
        let identifiers = Set(tab.columns.map(\.field.identifier))
        for column in table.tableColumns where !identifiers.contains(column.identifier) {
            table.removeTableColumn(column)
        }
        for (index, spec) in tab.columns.enumerated() {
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
        dataSource.rows.order.count
    }

    public func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        headerSortDidChange()
    }
}

// MARK: - NSTableViewDelegate

extension ListViewController: NSTableViewDelegate {
    public func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let column = tableColumn as? ListTableColumn else { return nil }
        let cell: ListCellView
        if let reused = table.makeView(withIdentifier: column.identifier, owner: nil) as? ListCellView {
            cell = reused
        } else {
            cell = ListCellView()
            cell.identifier = column.identifier
        }
        configure(cell, for: column.field, with: dataSource.entry(at: row))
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
        guard dataSource.rows.order.indices.contains(row) else { return }
        rowView.setAccessibilityIdentifier("pane.list.row." + dataSource.entry(at: row).name.display)
        (rowView as? ListRowView)?.isFocusRow = dataSource.entry(at: row).name == shownFocusRow
    }

    public func tableViewColumnDidMove(_ notification: Notification) {
        guard !isChangingTable else { return }
        tab.columns = table.tableColumns.compactMap { column in
            tab.columns.first { $0.field.identifier == column.identifier }
        }
    }

    public func tableViewColumnDidResize(_ notification: Notification) {
        guard !isChangingTable, !isColumn, let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
            let index = tab.columns.firstIndex(where: { $0.field.identifier == column.identifier })
        else { return }
        tab.columns[index].width = Double(column.width)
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
