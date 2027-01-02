import AppCore
import AppKit

/// The column view of one tab (ui.md section 2.3): a table for every folder from the root to that of the tab, one for the
/// selected folder, and the preview of a selected file. It serves that tab for life.
@MainActor
package final class ColumnViewController: NSViewController, FileView {
    package let tab: TabModel
    private let window: WindowModel
    /// Scrolls sideways. Its document view is set once and never replaced.
    package let scrollView = NSScrollView()
    private let documentView = ColumnsView()
    /// In the order of `tab.folderColumns`.
    private(set) var columns: [ColumnView] = []
    let preview = PreviewColumnView()
    /// The size of the pane when the columns were laid out.
    private var laidOutSize = NSSize.zero
    private var lastClick: ContinuousClock.Instant?
    private var waitingToScroll: Task<Void, Never>?
    package var contextMenuHost: ContextMenuHost? {
        didSet {
            for column in columns { column.list.contextMenuHost = contextMenuHost }
        }
    }
    package var drops: DropController? {
        didSet {
            for column in columns { column.list.drops = drops }
        }
    }

    package init(tab: TabModel, window: WindowModel) {
        self.tab = tab
        self.window = window
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    isolated deinit { waitingToScroll?.cancel() }

    /// The column of the tab's folder.
    var activeColumn: ColumnView { columns.first(where: \.folder.isActive) ?? columns[0] }

    package var content: any FileContentView { table }

    package var table: FileTable {
        loadViewIfNeeded()
        // The tab can have navigated just now.
        update()
        return activeColumn.list.table
    }

    package func openContextMenu() -> Bool { columns.isEmpty ? false : activeColumn.list.openContextMenu() }
    package func share() { if !columns.isEmpty { activeColumn.list.share() } }
    package func emptySpaceMenu() -> NSMenu? { columns.isEmpty ? nil : activeColumn.list.emptySpaceMenu() }

    package func endRename() {
        for column in columns { column.list.endRename() }
    }

    // MARK: - View

    package override func loadView() {
        scrollView.documentView = documentView
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        scrollView.setAccessibilityIdentifier("pane.columns")
        preview.isHidden = true
        documentView.addSubview(preview)
        view = scrollView
    }

    package override func viewDidLoad() {
        super.viewDidLoad()
        observe()
    }

    /// Also for a new size of the pane, which must not leave the last columns outside.
    package override func viewDidLayout() {
        super.viewDidLayout()
        if laidOutSize != scrollView.contentSize {
            showEnd()
        }
    }

    // MARK: - Following the tab

    private func observe() {
        track(for: self) {
            _ = (tab.folderColumns, tab.selection)
        } onChange: { controller in
            Task { [weak controller] in controller?.observe() }
        }
        update()
    }

    /// Shows the columns that the tab has now. Also called at once after a key or a click that has changed them.
    private func update() {
        // The tab has another view mode now, and this view goes.
        if tab.folderColumns.isEmpty { return }
        let old = columns
        let responder = view.window?.firstResponder
        let hadFocus = old.contains { $0.list.table === responder }
        columns = tab.folderColumns.map { folder in
            old.first { $0.folder === folder } ?? makeColumn(folder)
        }
        for column in columns { column.list.table.refusesFirstResponder = !column.folder.isActive }
        // Before the old columns go, because the window takes the focus when the view that has it goes.
        let table = activeColumn.list.table
        if hadFocus, responder !== table { view.window?.makeFirstResponder(table) }
        for column in old where !columns.contains(column) {
            column.list.removeRenameEditor()
            column.removeFromSuperview()
            column.list.removeFromParent()
        }
        if old != columns { showEnd() }
        showPreview()
    }

    private func makeColumn(_ folder: FolderColumn) -> ColumnView {
        let list = ListViewController(tab: tab, window: window, table: FileTable(), icons: LocalIcons(), column: folder)
        list.contextMenuHost = contextMenuHost
        list.drops = drops
        let column = ColumnView(folder, list: list)
        list.onRowsChange = { [weak self, weak column] in
            column?.showState()
            if column?.folder.isActive == true { self?.showPreview() }
        }
        list.onSideways = { [weak self] in self?.move(isForward: $0) }
        list.onUse = { [weak self, weak column] in
            guard let self, let column else { return }
            lastClick = .now
            guard !column.folder.isActive else { return }
            tab.enter(column.folder)
            update()
            view.window?.makeFirstResponder(table)
        }
        column.onResize = { [weak self] in self?.layoutColumns() }
        addChild(list)
        documentView.addSubview(column)
        return column
    }

    /// → enters the selected folder and ← the enclosing one.
    private func move(isForward: Bool) {
        if isForward {
            guard tab.enterNextColumn() else { return }
        } else {
            tab.goToEnclosingFolder()
        }
        update()
        activeColumn.list.followSelection()
        if let name = tab.selection.names.first { activeColumn.list.scrollToVisible(name) }
    }

    private func showPreview() {
        let file = tab.selectedFile
        preview.show(file, in: tab.location)
        if preview.isHidden != (file == nil) {
            preview.isHidden = file == nil
            showEnd()
        }
    }

    // MARK: - Layout

    /// Returns where the last column ends.
    @discardableResult
    private func layoutColumns() -> CGFloat {
        let size = scrollView.contentSize
        laidOutSize = size
        var x: CGFloat = 0
        for column in columns {
            column.frame = NSRect(x: x, y: 0, width: column.folder.width, height: size.height)
            x += column.folder.width
        }
        if !preview.isHidden {
            // It takes the rest of the pane.
            let width = max(FolderColumn.defaultWidth, size.width - x)
            preview.frame = NSRect(x: x, y: 0, width: width, height: size.height)
            x += width
        }
        // Less than what shows now would scroll the columns away under the mouse.
        documentView.setFrameSize(NSSize(width: max(x, scrollView.contentView.bounds.maxX), height: size.height))
        return x
    }

    /// Lays out the columns and scrolls to the last one. After a click that waits until it cannot become a double-click,
    /// whose second click has to meet the same row.
    private func showEnd() {
        waitingToScroll?.cancel()
        let end = layoutColumns()
        let interval = Duration.seconds(NSEvent.doubleClickInterval)
        guard let lastClick, lastClick + interval > .now else {
            scroll(toEnd: end)
            return
        }
        waitingToScroll = Task { [weak self] in
            repeat {
                try? await Task.sleep(for: interval)
            } while !Task.isCancelled && NSEvent.pressedMouseButtons & 1 != 0
            guard !Task.isCancelled, let self else { return }
            scroll(toEnd: layoutColumns())
        }
    }

    private func scroll(toEnd end: CGFloat) {
        let clip = scrollView.contentView
        documentView.setFrameSize(NSSize(width: max(end, clip.bounds.width), height: documentView.frame.height))
        clip.scroll(to: NSPoint(x: max(0, end - clip.bounds.width), y: 0))
        scrollView.reflectScrolledClipView(clip)
    }
}

/// Holds the columns side by side.
private final class ColumnsView: NSView {
    override var isFlipped: Bool { true }
}
