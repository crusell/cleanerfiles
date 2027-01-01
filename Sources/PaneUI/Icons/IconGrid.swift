import AppCore
import AppKit

/// The collection view of the icon view. All items are in one section, so a row is an item number. That is not the place
/// in the listing when there is a parent row (`ListingDataSource`).
package final class IconGrid: NSCollectionView, FileContentView, NSUserInterfaceValidations {
    package let actions = FileViewActions()
    /// A click on an item. One beside the items is left to AppKit, which draws a frame to select in.
    var onClick: ((_ row: Int, NSEvent) -> Void)?
    /// The focus or the key window has changed.
    var onFocusChange: (() -> Void)?
    /// The window has moved to a display with another scale.
    var onScaleChange: (() -> Void)?
    var onWidthChange: (() -> Void)?
    private static let smallChange = 100

    package override func keyDown(with event: NSEvent) {
        if actions.onKeyDown?(event) != true { super.keyDown(with: event) }
    }

    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        actions.performKeyEquivalent(with: event, in: self) ?? super.performKeyEquivalent(with: event)
    }

    package override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            actions.onControlClick?(event)
            return
        }
        if actions.onMouseDown?(event) == true { return }
        if let item = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
            // AppKit does this in the call that is left out here.
            window?.makeFirstResponder(self)
            onClick?(item.item, event)
        } else {
            super.mouseDown(with: event)
        }
    }

    package override func menu(for event: NSEvent) -> NSMenu? { actions.onMenu?(event) }

    package override func accessibilityPerformShowMenu() -> Bool { actions.onShowMenu?() == true }

    package func row(at point: NSPoint) -> Int? { indexPathForItem(at: point)?.item }

    @objc func cut(_ sender: Any?) { actions.onCommand?(.cut) }
    @objc func copy(_ sender: Any?) { actions.onCommand?(.copy) }
    @objc func paste(_ sender: Any?) { actions.onCommand?(.paste) }
    @objc func delete(_ sender: Any?) { actions.onCommand?(.trashOrDelete) }
    @objc func undo(_ sender: Any?) { actions.onCommand?(.undo) }
    @objc func redo(_ sender: Any?) { actions.onCommand?(.redo) }
    package override func selectAll(_ sender: Any?) { actions.onCommand?(.selectAll) }
    package override func cancelOperation(_ sender: Any?) { actions.cancel(sender, in: self) }

    package func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        actions.validate(item) ?? true
    }

    // MARK: - Focus

    /// Whether the selection has the accent colour.
    var isEmphasized: Bool { window?.isKeyWindow == true && window?.firstResponder === self }

    package override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            center.removeObserver(self, name: name, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(focusDidChange), name: name, object: window)
            }
        }
    }

    package override func setFrameSize(_ newSize: NSSize) {
        let old = frame.width
        super.setFrameSize(newSize)
        if frame.width != old { onWidthChange?() }
    }

    package override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        onScaleChange?()
    }

    package override func becomeFirstResponder() -> Bool { changeFocus(super.becomeFirstResponder()) }
    package override func resignFirstResponder() -> Bool { changeFocus(super.resignFirstResponder()) }

    /// The window still has the old first responder.
    private func changeFocus(_ isAllowed: Bool) -> Bool {
        if isAllowed {
            Task { [weak self] in self?.onFocusChange?() }
        }
        return isAllowed
    }

    @objc private func focusDidChange() { onFocusChange?() }

    // MARK: - Rows

    package var shownSelectedRows: IndexSet { selectionIndexes }

    package func selectRows(_ rows: IndexSet) { selectionIndexes = rows }

    package func reloadRows() {
        reloadData()
        // Otherwise the frames are the old ones until a later pass.
        layoutSubtreeIfNeeded()
    }

    /// Inserting takes longer the more items there are, 250 ms for 14,000 of them, and a reload always about 5 ms. So only
    /// a small change, after which the items on the screen keep their views, is not a reload.
    package func updateRows(removing removed: IndexSet, inserting inserted: IndexSet, _ change: () -> Void) -> Bool {
        guard removed.count + inserted.count <= Self.smallChange else {
            change()
            reloadRows()
            return false
        }
        // The view compares the number of items before and after, and reads the first one only when it needs it.
        _ = numberOfItems(inSection: 0)
        performBatchUpdates {
            change()
            if !removed.isEmpty { deleteItems(at: Self.items(removed)) }
            if !inserted.isEmpty { insertItems(at: Self.items(inserted)) }
        }
        layoutSubtreeIfNeeded()
        return true
    }

    private static func items(_ rows: IndexSet) -> Set<IndexPath> {
        Set(rows.map { IndexPath(item: $0, section: 0) })
    }

    package func frame(ofRow row: Int) -> NSRect {
        layoutAttributesForItem(at: IndexPath(item: row, section: 0))?.frame ?? .zero
    }

    package func fileRows(in rect: NSRect) -> Range<Int> {
        let items = collectionViewLayout?.layoutAttributesForElements(in: rect).compactMap { $0.indexPath?.item } ?? []
        guard let first = items.min(), let last = items.max() else { return 0..<0 }
        return first..<last + 1
    }

    package func scrollToRow(_ row: Int) { scrollToVisible(frame(ofRow: row)) }

    package func showFocusRow(_ row: Int?) {
        for path in indexPathsForVisibleItems() { iconItem(at: path.item)?.icon.isFocusRow = path.item == row }
    }

    func iconItem(at row: Int) -> IconItem? {
        guard row < numberOfItems(inSection: 0) else { return nil }
        return item(at: row) as? IconItem
    }
}
