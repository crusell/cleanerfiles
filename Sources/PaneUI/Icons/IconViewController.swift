import AppCore
import AppKit
import VFS

/// The icon view of one tab (ui.md section 2.3).
@MainActor
package final class IconViewController: FileViewController {
    package let grid = IconGrid()
    private let layout = NSCollectionViewFlowLayout()
    private var metrics: IconMetrics
    private let thumbnails: LocalIcons
    /// For how many items in a line the scroll position is right. A new view of the tab has not been laid out at all.
    private var lineLength = 0
    /// The item that the mouse went down on. nil when the button is up.
    private var pressed: FileName?
    /// The mouse went down on a selected item, and the click would take items out of the selection. They stay selected until
    /// it goes up, so that all of them can be dragged.
    private var pendingClick: PendingClick?
    private enum PendingClick { case select, toggle }
    /// Around the grid while a drop would go into its folder. It does not scroll.
    private let dropRing = DropRingView()

    package init(
        tab: TabModel, window: WindowModel, icons: LocalIcons = LocalIcons(),
        thumbnails: LocalIcons = LocalIcons(thumbnail: LocalIcons.quickLookThumbnail)
    ) {
        self.thumbnails = thumbnails
        metrics = IconMetrics(iconSize: window.iconSize, textSize: window.listTextSize)
        super.init(tab: tab, window: window, folder: tab, content: grid, icons: icons)
    }

    // MARK: - View

    package override func loadView() {
        layout.itemSize = metrics.itemSize
        layout.minimumInteritemSpacing = 4
        layout.minimumLineSpacing = 4
        layout.sectionInset = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = true
        grid.backgroundColors = [.controlBackgroundColor]
        grid.register(IconItem.self, forItemWithIdentifier: IconItem.identifier)
        grid.dataSource = self
        grid.delegate = self
        grid.setAccessibilityIdentifier("pane.icons")
        grid.onClick = { [weak self] in self?.click($0, $1) }
        grid.onMouseUp = { [weak self] in self?.mouseUp() }
        grid.onDrag = { [weak self] in self?.drag(with: $0) }
        grid.onDragUpdated = { [weak self] in self?.dragUpdated($0, over: $1) ?? [] }
        grid.onDrop = { [weak self] in self?.performDrop($0) ?? false }
        grid.recogniseDrags()
        grid.onFocusChange = { [weak self] in self?.showEmphasis() }
        grid.onScaleChange = { [weak self] in self?.loadIcons() }
        // A scroll bar that appears makes the grid narrower without a layout of the scroll view.
        grid.onWidthChange = { [weak self] in self?.scrollView.needsLayout = true }

        // The place of an item follows from the width, so the first rows need one.
        scrollView.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        scrollView.documentView = grid
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        view = scrollView
    }

    package override func viewDidLoad() {
        observeSettings()
        super.viewDidLoad()
    }

    package override func viewDidLayout() {
        super.viewDidLayout()
        if !isLaidOut { keepTopRow(showLineLength) }
        placeRenameEditor()
        loadIcons()
        parentRowMayHaveMoved()
    }

    override var isLaidOut: Bool { itemsInLine == lineLength }

    private func showLineLength() {
        lineLength = itemsInLine
        tab.iconsInLine = lineLength
    }

    /// As the layout places them.
    private var itemsInLine: Int {
        let space = grid.bounds.width - layout.sectionInset.left - layout.sectionInset.right
        let spacing = layout.minimumInteritemSpacing
        return max(1, Int((space + spacing) / (layout.itemSize.width + spacing)))
    }

    // MARK: - Settings

    private func observeSettings() {
        track(for: self) {
            _ = (window.iconSize, window.listTextSize)
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeSettings()
                controller?.showMetrics()
            }
        }
    }

    private func showMetrics() {
        let metrics = IconMetrics(iconSize: window.iconSize, textSize: window.listTextSize)
        guard metrics != self.metrics else { return }
        if metrics.iconSize != self.metrics.iconSize { forgetIcons() }
        self.metrics = metrics
        keepTopRow {
            changeView {
                layout.itemSize = metrics.itemSize
                grid.layoutSubtreeIfNeeded()
                rewriteItems { _ in true }
            }
            showLineLength()
        }
        loadIcons()
        placeRenameEditor()
        parentRowMayHaveMoved()
    }

    // MARK: - Items

    /// Reads only the entry and the caches.
    private func configure(_ item: IconItem, at row: Int) {
        if dataSource.isParentRow(row) {
            item.icon.show(
                IconItemView.Content(name: "..", icon: parentRowIcon, isDimmed: false, spokenText: parentRowText),
                metrics: metrics)
            item.icon.setAccessibilityIdentifier("pane.icons.parentRow")
        } else {
            let entry = dataSource.entry(at: row)
            let icon = thumbnails.cached(for: entry) ?? icon(for: entry)
            let isCut = isCut(entry)
            item.icon.show(
                IconItemView.Content(
                    name: entry.name.display, icon: icon, isDimmed: entry.isHidden || isCut,
                    spokenText: isCut ? Self.spokenCut(entry.name.display) : nil, isBusy: isBusy(entry.name)),
                metrics: metrics)
        }
        item.icon.isEmphasized = grid.isEmphasized
        item.icon.isFocusRow = isFocusRow(row)
        item.icon.isDropTarget = grid.dropRow == row
    }

    override func rewriteItems(_ isIncluded: (Int) -> Bool) {
        for path in grid.indexPathsForVisibleItems() where isIncluded(path.item) {
            if let item = grid.iconItem(at: path.item) { configure(item, at: path.item) }
        }
    }

    private func showEmphasis() {
        for case let item as IconItem in grid.visibleItems() { item.icon.isEmphasized = grid.isEmphasized }
    }

    override var iconSize: CGFloat { metrics.iconSize }

    override var nameFont: NSFont { metrics.font }
    override var nameAlignment: NSTextAlignment { .center }

    /// The first line of the name, below the icon.
    override func nameRect(ofRow row: Int) -> NSRect {
        let item = grid.frame(ofRow: row)
        let top = item.minY + IconMetrics.padding + metrics.plateSize + 4
        return NSRect(x: item.minX + 2, y: top, width: item.width - 4, height: metrics.font.lineHeight)
    }

    override func forgetIcons() {
        super.forgetIcons()
        thumbnails.removeAll()
    }

    /// Making a thumbnail of a file whose content is in iCloud would download it.
    override func load(_ entries: [Entry], for drawing: LocalIcons.Drawing) {
        super.load(entries, for: drawing)
        let files = entries.filter { $0.kind == .file && $0.backendSpecific["isDataless"] != "1" }
        thumbnails.load(files, in: folder.location.path, for: drawing) { [weak self] in self?.rewriteItem(of: $0) }
    }

    // MARK: - Clicks and keys

    /// By the rules of the list. `NSCollectionView` has others for ⇧ and an anchor of its own.
    private func click(_ row: Int, _ event: NSEvent) {
        guard !isStale else { return }
        let name = dataSource.entry(at: row).name
        pressed = name
        let names = folder.selection.names
        pendingClick = nil
        if event.clickCount == 1, names.contains(name) {
            if event.modifierFlags.contains(.command) {
                pendingClick = .toggle
            } else if names.count > 1, !event.modifierFlags.contains(.shift) {
                pendingClick = .select
            }
        }
        if pendingClick != nil { return }
        if event.modifierFlags.contains(.command) {
            folder.selection.toggle(name, in: dataSource.names)
        } else if event.modifierFlags.contains(.shift) {
            folder.selection.extend(to: name, in: dataSource.names)
        } else {
            folder.selection.select(name)
        }
        followSelection()
        // A second ⌘-click takes the item out of the selection, and Open would open the others.
        if event.clickCount == 2, folder.selection.names.contains(name) { window.perform(.open) }
    }

    private func mouseUp() {
        if let pendingClick, let pressed, dataSource.row(of: pressed) != nil {
            switch pendingClick {
            case .select: folder.selection.select(pressed)
            case .toggle: folder.selection.toggle(pressed, in: dataSource.names)
            }
            followSelection()
        }
        endPress()
    }

    private func endPress() {
        pressed = nil
        pendingClick = nil
    }

    // MARK: - Dragging

    /// Drags all selected items, or only the pressed one if it is not one of them.
    private func drag(with recogniser: NSGestureRecognizer) {
        guard !isStale, let pressed, dataSource.row(of: pressed) != nil else { return }
        endPress()
        if !folder.selection.names.contains(pressed) {
            folder.selection.select(pressed)
            followSelection()
        }
        let rows = grid.shownSelectedRows
        let visible = grid.fileRows(in: grid.visibleRect)
        let items = rows.compactMap { draggingItem(forRow: $0, showsIcon: visible.contains($0)) }
        guard !items.isEmpty, let session = grid.beginDrag(items, with: recogniser, source: self) else { return }
        dragBegan(session, rows: rows)
    }

    /// Shows the icon that is there already, and loads none.
    private func draggingItem(forRow row: Int, showsIcon: Bool) -> NSDraggingItem? {
        guard let writer = dragWriter(forRow: row) else { return nil }
        let item = NSDraggingItem(pasteboardWriter: writer)
        let square = metrics.iconSquare(in: grid.frame(ofRow: row))
        item.draggingFrame = square
        if showsIcon, let icon = grid.iconItem(at: row)?.icon.content?.icon {
            item.imageComponentsProvider = {
                let component = NSDraggingImageComponent(key: .icon)
                component.contents = icon
                component.frame = IconMetrics.place(of: icon, in: NSRect(origin: .zero, size: square.size))
                return [component]
            }
        }
        return item
    }

    override func showDropPlace(_ place: DropPlace?) {
        if case .row(let row) = place { grid.showDropRow(row) } else { grid.showDropRow(nil) }
        if place != .folder {
            dropRing.removeFromSuperview()
        } else if dropRing.superview == nil {
            dropRing.frame = scrollView.contentView.frame
            scrollView.addSubview(dropRing)
        }
    }

    /// They go on from line to line. With ⌥ they move the focus, as ⌥↑ and ⌥↓ do.
    override func moveSideways(isForward: Bool, _ modifiers: KeyChord.Modifiers) -> Bool {
        let direction: Selection.Direction = isForward ? .down : .up
        if modifiers == .option {
            window.moveFocusRow(direction, inLine: true)
            followSelection()
        } else if modifiers.isSubset(of: .shift) {
            moveSelection(direction, inLine: true, extends: modifiers == .shift)
        } else {
            return false
        }
        return true
    }
}

extension IconViewController: NSDraggingSource {
    package func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        Self.dragOperations
    }

    /// See `FileTable`.
    package func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    package func draggingSession(
        _ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation
    ) {
        dragEnded(session)
    }
}

extension IconViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    package func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        dataSource.rowCount
    }

    package func collectionView(
        _ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath
    ) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: IconItem.identifier, for: indexPath)
        if let item = item as? IconItem { configure(item, at: indexPath.item) }
        return item
    }

    /// The view makes items before they show, and an icon can have arrived since.
    package func collectionView(
        _ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
        forRepresentedObjectAt indexPath: IndexPath
    ) {
        raiseRenameEditorLater()
        guard dataSource.allRows.contains(indexPath.item), let item = item as? IconItem else { return }
        configure(item, at: indexPath.item)
    }

    package func collectionView(
        _ collectionView: NSCollectionView, shouldSelectItemsAt indexPaths: Set<IndexPath>
    ) -> Set<IndexPath> {
        withoutParentRow(indexPaths)
    }

    /// While the mouse draws a frame, only the highlight shows what it will select.
    package func collectionView(
        _ collectionView: NSCollectionView, shouldChangeItemsAt indexPaths: Set<IndexPath>,
        to highlightState: NSCollectionViewItem.HighlightState
    ) -> Set<IndexPath> {
        withoutParentRow(indexPaths)
    }

    private func withoutParentRow(_ indexPaths: Set<IndexPath>) -> Set<IndexPath> {
        guard dataSource.hasParentRow else { return indexPaths }
        return indexPaths.subtracting([IndexPath(item: ListingDataSource.parentRow, section: 0)])
    }

    /// These come from the frame that the mouse draws, and from VoiceOver.
    package func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        viewSelectionDidChange()
    }

    package func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        viewSelectionDidChange()
    }
}
