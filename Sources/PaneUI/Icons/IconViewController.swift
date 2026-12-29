import AppCore
import AppKit
import VFS

/// The icon view of one tab (ui.md section 2.3).
@MainActor
package final class IconViewController: FileViewController {
    package let grid = IconGrid()
    private let layout = NSCollectionViewFlowLayout()
    private var metrics: IconMetrics
    private var kinds = KindText()
    private let typeIcons = TypeIcons()
    private let icons: LocalIcons
    private let thumbnails: LocalIcons

    package init(
        tab: TabModel, window: WindowModel, icons: LocalIcons = LocalIcons(),
        thumbnails: LocalIcons = LocalIcons(thumbnail: LocalIcons.quickLookThumbnail)
    ) {
        self.icons = icons
        self.thumbnails = thumbnails
        metrics = IconMetrics(iconSize: window.iconSize, textSize: window.listTextSize)
        super.init(tab: tab, window: window, folder: tab, content: grid)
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
        grid.onFocusChange = { [weak self] in self?.showEmphasis() }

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
        showLineLength()
        loadIcons()
    }

    /// Another number of items in a line moves them all, so what was at the top is put back there.
    private func showLineLength() {
        let space = grid.bounds.width - layout.sectionInset.left - layout.sectionInset.right
        let spacing = layout.minimumInteritemSpacing
        let length = max(1, Int((space + spacing) / (layout.itemSize.width + spacing)))
        guard length != tab.iconsInLine else { return }
        let anchor = folder.scrollAnchor
        tab.iconsInLine = length
        if let anchor { restore([(anchor, 0)]) }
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
        let anchor = folder.scrollAnchor
        self.metrics = metrics
        forgetIcons()
        changeView {
            layout.itemSize = metrics.itemSize
            grid.layoutSubtreeIfNeeded()
            rewriteItems { _ in true }
        }
        showLineLength()
        restore(anchor.map { [($0, 0)] } ?? [])
        loadIcons()
    }

    // MARK: - Items

    /// Reads only the entry and the caches.
    private func configure(_ item: IconItem, at row: Int) {
        let entry = dataSource.entry(at: row)
        let icon =
            thumbnails.cached(for: entry) ?? icons.cached(for: entry) ?? typeIcons.icon(for: kinds.type(for: entry))
        item.icon.show(
            IconItemView.Content(name: entry.name.display, icon: icon, isDimmed: entry.isHidden), metrics: metrics)
        item.icon.isEmphasized = grid.isEmphasized
        item.icon.isFocusRow = entry.name == shownFocusRow
    }

    override func rewriteItems(_ isIncluded: (Int) -> Bool) {
        for path in grid.indexPathsForVisibleItems() where isIncluded(path.item) {
            if let item = grid.iconItem(at: path.item) { configure(item, at: path.item) }
        }
    }

    private func showEmphasis() {
        for case let item as IconItem in grid.visibleItems() { item.icon.isEmphasized = grid.isEmphasized }
    }

    override func forgetIcons() {
        icons.removeAll()
        thumbnails.removeAll()
    }

    /// Nothing is read from a server for its icons (ui.md section 6), and nothing is fetched from iCloud.
    override func loadIcons() {
        guard folder.location.fileSystem == .local, !isStale else { return }
        let visible = grid.fileRows(in: grid.visibleRect).map(dataSource.entry)
        let drawing = LocalIcons.Drawing(
            size: metrics.iconSize, scale: view.window?.backingScaleFactor ?? 1,
            appearance: grid.effectiveAppearance.name)
        let onLoad: @MainActor (FileName) -> Void = { [weak self] name in
            guard let self, let row = dataSource.row(of: name) else { return }
            rewriteItems { $0 == row }
        }
        icons.load(visible, in: folder.location.path, for: drawing, onLoad: onLoad)
        let files = visible.filter { $0.kind == .file && $0.backendSpecific["isDataless"] != "1" }
        thumbnails.load(files, in: folder.location.path, for: drawing, onLoad: onLoad)
    }

    // MARK: - Clicks and keys

    /// By the rules of the list. `NSCollectionView` has others for ⇧ and an anchor of its own.
    private func click(_ row: Int, _ event: NSEvent) {
        guard !isStale else { return }
        let name = dataSource.entry(at: row).name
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

    /// ← and → go through the lines. With ⌥ they move the focus, as ⌥↑ and ⌥↓ do.
    override func useArrow(_ chord: KeyChord) -> Bool {
        let direction: Selection.Direction
        switch chord.key {
        case .left: direction = .up
        case .right: direction = .down
        default: return false
        }
        switch chord.modifiers {
        case []: show(window.moveSelection(direction, inLine: true, extends: false))
        case .shift: show(window.moveSelection(direction, inLine: true, extends: true))
        case .option:
            window.moveFocusInLine(direction)
            followSelection()
        default: return false
        }
        return true
    }
}

extension IconViewController: NSCollectionViewDataSource, NSCollectionViewDelegate {
    package func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        dataSource.rows.order.count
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
        guard dataSource.rows.order.indices.contains(indexPath.item), let item = item as? IconItem else { return }
        configure(item, at: indexPath.item)
    }

    /// These come from the frame that the mouse draws, and from VoiceOver.
    package func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        viewSelectionDidChange()
    }

    package func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) {
        viewSelectionDidChange()
    }
}
