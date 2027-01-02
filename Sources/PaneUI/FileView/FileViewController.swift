import AppCore
import AppKit
import Observation
import UniformTypeIdentifiers
import VFS
import os

/// The file view of one tab: the list, the icons or the columns.
@MainActor
package protocol FileView: NSViewController {
    var tab: TabModel { get }
    /// Shows the tab's folder, and has the focus when the file view has it.
    var content: any FileContentView { get }
    /// Set by the pane.
    var contextMenuHost: ContextMenuHost? { get set }
    /// Set by the pane: where drags go and come from.
    var drops: DropController? { get set }
    /// For ⌃↩.
    func openContextMenu() -> Bool
    /// Opens the share picker of macOS for the selected files.
    func share()
    /// For a click on empty space.
    func emptySpaceMenu() -> NSMenu?
    /// To be called before the view goes: an open rename ends and nothing is submitted.
    func endRename()
}

/// What the list and the icons have in common: they show the rows of one folder, the selection, the scroll position and
/// the keys (ui.md sections 2.5 and 2.6). It serves its tab, or its column of a tab, for life.
///
/// It takes the rows of the listing once, as a baseline, and then applies every update of the listing in order. A
/// navigation makes the baseline stale: what is still queued belongs to the old folder and is dropped, and a new
/// baseline is taken.
@MainActor
public class FileViewController: NSViewController, FileView {
    private static let signposter = OSSignposter(subsystem: "org.crusell.cleanerfiles", category: "PaneUI")
    /// Without a scroll event for this long, scrolling has settled.
    private static let scrollPause = Duration.milliseconds(100)

    package let tab: TabModel
    let window: WindowModel
    /// Whose rows and selection it shows: the tab, or one of its columns.
    let folder: any ShownFolder
    package let content: any FileContentView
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

    /// Called with every baseline and after every update, and whenever `parentRowBottom` can have changed.
    var onRowsChange: (() -> Void)?
    /// Called before the view deals with a click, and before a selection made in another way in a column that is not
    /// the active one.
    var onUse: (() -> Void)?

    /// Raised with every baseline, so that an update for an older one is recognised.
    private(set) var generation = 0
    /// The tab has navigated, and the baseline of the new folder has not been taken yet.
    private(set) var isStale = false
    private var following: Task<Void, Never>?

    /// The controller itself changes the view, so what the view reports is not the user's doing.
    private(set) var isChangingView = false
    /// The selection of the model that the view has last been given or has itself made.
    var shownSelection = Selection()
    var typeSelect = TypeSelect()
    /// The open editor of a row of this view, with the edit that it is for.
    var renameEditor: (id: RenameEdit.ID, view: RenameEditorView)?
    package var contextMenuHost: ContextMenuHost?
    package var drops: DropController?
    /// Of the drag that is over the view.
    var dropTarget: DropTarget?
    /// What the writers of a drag that is about to begin have been made for, by row.
    var offered: [Int: Location] = [:]
    /// Of the items that are being dragged out. Spring-loading can show another folder here meanwhile.
    var draggedFileSystem: FileSystemID?
    /// This controller itself, while a drag that began in its view goes on.
    var dragSource: FileViewController?
    /// Replaced by tests, which must not open a menu.
    var popUpMenu: @MainActor (NSMenu, NSPoint, NSView) -> Void = { menu, point, view in
        menu.popUp(positioning: nil, at: point, in: view)
    }
    /// Replaced by tests, which must not open the picker.
    var showShare: @MainActor ([URL], NSRect, NSView) -> Void = { files, frame, view in
        NSSharingServicePicker(items: files).show(relativeTo: frame, of: view, preferredEdge: .maxY)
    }
    /// The row to scroll to as soon as it has arrived.
    private var pendingAnchor: FileName?
    /// While a column before that of the tab's folder is read for the first time: the folder that leads to the next column
    /// has to be in view.
    private var keepsSelectionInView = false
    private var settling: Task<Void, Never>?

    var kinds = KindText()
    private let typeIcons = TypeIcons()
    private let icons: LocalIcons

    init(
        tab: TabModel, window: WindowModel, folder: any ShownFolder, content: any FileContentView, icons: LocalIcons
    ) {
        self.tab = tab
        self.window = window
        self.folder = folder
        self.content = content
        self.icons = icons
        dataSource = ListingDataSource(listing: folder.listing)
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

    public override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification,
            object: scrollView.contentView)
        connectKeyboard()
        connectContextMenu()
        connectDragAndDrop()
        observeSelection()
        observeActivePane()
        if folder === tab { observeParentRow() }
        takeBaseline()
        observeRename()
        observeAccessories()
    }

    // MARK: - What the views do differently

    /// Where the name of the row is drawn, in the content view.
    func nameRect(ofRow row: Int) -> NSRect { content.frame(ofRow: row) }

    var nameFont: NSFont { .systemFont(ofSize: NSFont.systemFontSize) }
    var nameAlignment: NSTextAlignment { .natural }

    /// The size at which icons are drawn.
    var iconSize: CGFloat { 0 }

    /// Whether the rows are where the view's size puts them. Until then the top row is not the one to remember.
    var isLaidOut: Bool { true }

    /// Updates the cells or items that exist, which are a few more than the visible ones. Asks for the parent row too.
    func rewriteItems(_ isIncluded: (Int) -> Bool) {}

    /// Asks for the icons of these local files.
    func load(_ entries: [Entry], for drawing: LocalIcons.Drawing) {
        icons.load(entries, in: folder.location.path, for: drawing) { [weak self] in self?.rewriteItem(of: $0) }
    }

    /// For another folder, or another size.
    func forgetIcons() { icons.removeAll() }

    /// nil when a drop is not allowed, or no drag is over the view. To be called for every movement.
    func showDropPlace(_ place: DropPlace?) {}

    /// Returns whether the view has used ← or →, alone or with a modifier.
    func moveSideways(isForward: Bool, _ modifiers: KeyChord.Modifiers) -> Bool { false }

    // MARK: - Icons

    /// Reads only the caches (ui.md section 2.6).
    func icon(for entry: Entry) -> NSImage {
        icons.cached(for: entry) ?? typeIcons.icon(for: kinds.type(for: entry))
    }

    var parentRowIcon: NSImage { typeIcons.icon(for: .folder) }

    /// What VoiceOver reads for the parent row.
    var parentRowText: String {
        let name = tab.location.path.parent?.name ?? "/"
        return String(
            localized: "pane.parentRow.accessibility", defaultValue: "Enclosing folder, \(name)", bundle: .module)
    }

    func rewriteItem(of name: FileName) {
        rewriteItems { dataSource.listedEntry(at: $0)?.name == name }
    }

    /// Asks for the icons of the visible rows. Nothing is read from a server for them (ui.md section 6). Without a window
    /// the size and the scale are not known yet; the first layout in it asks again.
    func loadIcons() {
        guard folder.location.fileSystem == .local, !isStale, let window = view.window else { return }
        load(
            content.fileRows(in: content.visibleRect).clamped(to: dataSource.entryRows).map(dataSource.entry),
            for: LocalIcons.Drawing(
                size: iconSize, scale: window.backingScaleFactor,
                appearance: content.effectiveAppearance.name))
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

    /// What the view reports during `change` is not taken for the user's doing.
    func changeView(_ change: () -> Void) {
        let wasChanging = isChangingView
        isChangingView = true
        change()
        isChangingView = wasChanging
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
        forgetIcons()

        let listing = folder.listing
        let updates = listing.changes
        pendingAnchor = folder.scrollAnchor
        keepsSelectionInView = !folder.isActive && pendingAnchor == nil
        changeView {
            dataSource.showParentRow(wantsParentRow)
            show(listing.rows)
            content.reloadRows()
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
            changeView {
                // The places in an update are those of the listing.
                switch update.change {
                case .inserted(let places):
                    let inserted = dataSource.viewRows(places)
                    let isSelected = content.updateRows(removing: [], inserting: inserted) { show(update.rows) }
                    if !isSelected {
                        selectNames()
                    } else if hadUnlistedNames {
                        selectArrived(inserted)
                    }
                    restore(position)
                case .refreshed(let removed, let inserted, let updated):
                    let updated = dataSource.viewRows(updated)
                    content.updateRows(
                        removing: dataSource.viewRows(removed), inserting: dataSource.viewRows(inserted)
                    ) { show(update.rows) }
                    rewriteItems { updated.contains($0) }
                    selectNames()
                    restore(position)
                case .reset:
                    show(update.rows)
                    content.reloadRows()
                    selectNames()
                    if let selected = content.shownSelectedRows.first {
                        content.scrollToRow(selected)
                    } else {
                        restore(position)
                    }
                case .stateChanged:
                    show(update.rows)
                }
            }
            rowsDidChange(isComplete: update.state == .loaded && !update.isRefreshing)
            didApply?(update)
        }
    }

    /// The view still has to be told.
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

    private func rowsDidChange(isComplete: Bool) {
        if isComplete {
            dropUnlistedNames()
        }
        scrollToPendingAnchor(isComplete: isComplete)
        if keepsSelectionInView, let row = content.shownSelectedRows.first {
            changeView { content.scrollToRow(row) }
        }
        if isComplete { keepsSelectionInView = false }
        recordScrollAnchor()
        loadIcons()
        placeRenameEditor()
        onRowsChange?()
    }

    // MARK: - The parent row

    /// A column has none: its parent is the column to the left.
    private var wantsParentRow: Bool { folder === tab && window.hasParentRow(tab) }

    /// The lower edge of the parent row, from the top of the scroll view with the header included. nil without the row.
    var parentRowBottom: CGFloat? {
        dataSource.hasParentRow ? headerHeight + content.frame(ofRow: ListingDataSource.parentRow).maxY : nil
    }

    /// To be called after a change of the sizes. Without the row nobody has to hear of that.
    func parentRowMayHaveMoved() {
        if dataSource.hasParentRow { onRowsChange?() }
    }

    /// Whatever else decides whether there is a row raises `visit` too, and so takes a new baseline.
    private func observeParentRow() {
        track(for: self) {
            _ = window.settings.showsParentFolderRow
        } onChange: { controller in
            Task { [weak controller] in
                controller?.observeParentRow()
                controller?.showParentRow()
            }
        }
    }

    /// Reloads, because the icon view takes long to insert an item into a large folder. Updates that still wait are turned
    /// into rows when they are applied.
    func showParentRow() {
        guard !isStale, dataSource.hasParentRow != wantsParentRow else { return }
        let position = topRows()
        changeView {
            dataSource.showParentRow(wantsParentRow)
            content.reloadRows()
            selectNames()
            restore(position)
        }
        rowsDidChange(isComplete: false)
    }

    /// To the very top, so that rows that arrive later do not push it out of view.
    func scrollToParentRow() {
        scrollToTop()
        dropPendingAnchor()
    }

    /// For a state view, which begins below the row: rows that are kept under it, as after a failed refresh, may have
    /// scrolled the row away. A list at its top keeps the anchor that it still has to scroll to.
    func revealParentRow() {
        if !isStale, top > 0.5 { scrollToParentRow() }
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

    private var shownRows: Range<Int> {
        let height = scrollView.contentView.bounds.height - headerHeight
        return content.fileRows(in: NSRect(x: 0, y: top, width: content.bounds.width, height: height))
    }

    /// The visible entries from the top, and how far below the header each begins. Empty when the list is at its top.
    func topRows() -> [(name: FileName, offset: CGFloat)] {
        let top = top
        guard top > 0.5 else { return [] }
        return shownRows.clamped(to: dataSource.entryRows).map {
            (dataSource.entry(at: $0).name, content.frame(ofRow: $0).minY - top)
        }
    }

    /// Puts the first of these rows that is still there back where it was.
    func restore(_ position: [(name: FileName, offset: CGFloat)]) {
        guard !position.isEmpty, !dataSource.rows.order.isEmpty else {
            scrollToTop()
            return
        }
        for (name, offset) in position {
            if let row = dataSource.row(of: name) {
                scroll(to: content.frame(ofRow: row).minY - offset)
                return
            }
        }
    }

    /// For a change that moves every row: the top row stays in the top line. Before the change, because afterwards other
    /// rows are there.
    func keepTopRow(_ change: () -> Void) {
        let anchor = folder.scrollAnchor
        change()
        if let anchor {
            changeView { restore([(anchor, 0)]) }
        } else if dataSource.hasParentRow {
            // The parent row is no anchor, but was in the top line.
            changeView { scrollToTop() }
        }
    }

    private func scrollToPendingAnchor(isComplete: Bool) {
        guard let anchor = pendingAnchor else { return }
        if let row = dataSource.row(of: anchor) {
            let target = content.frame(ofRow: row).minY
            changeView { scroll(to: target) }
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
        guard pendingAnchor == nil, isLaidOut else { return }
        // A view that still shows the parent row counts as one at its top.
        let anchor = top > 0.5 ? shownRows.first.flatMap(dataSource.listedEntry)?.name : nil
        if folder.scrollAnchor != anchor {
            folder.scrollAnchor = anchor
        }
    }

    @objc private func didScroll() {
        guard !isChangingView, !isStale, isLaidOut else { return }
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
}
