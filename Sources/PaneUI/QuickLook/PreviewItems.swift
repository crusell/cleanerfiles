import AppCore
import AppKit
import QuickLookUI

/// What the Quick Look panel shows for a pane, for as long as the pane controls the panel (ui.md section 6).
@MainActor
final class PreviewItems: NSObject, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    private var list: PreviewList
    private let folder: PaneFolder
    /// Gets the keys that change the selection.
    private weak var pane: PaneViewController?
    /// Gets the list before and after the change.
    private let onChange: (PreviewList, PreviewList) -> Void
    private var following: Task<Void, Never>?

    init(pane: PaneViewController, onChange: @escaping (PreviewList, PreviewList) -> Void) {
        self.pane = pane
        folder = pane.folder
        list = PreviewList(of: pane.folder.tab)
        self.onChange = onChange
        super.init()
        observe()
    }

    isolated deinit { following?.cancel() }

    /// The order of the items and which of them exist are the listing's, which is not observable.
    private func observe() {
        track(for: self) {
            _ = (folder.tab.selection, folder.tab.visit)
        } onChange: { items in
            Task { [weak items] in items?.observe() }
        }
        following?.cancel()
        following = Task { [weak self, changes = folder.tab.listing.changes] in
            for await _ in changes { self?.update() }
        }
        update()
    }

    private func update() {
        let list = PreviewList(of: folder.tab)
        let earlier = self.list
        guard list != earlier else { return }
        self.list = list
        onChange(earlier, list)
    }

    // MARK: - The panel

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { list.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        list.url(at: index) as NSURL?
    }

    /// ↑ and ↓ select in the file view, as ← and → do for a single item in icon view, and the keys of Quick Look close the panel, which itself knows only Space. It
    /// keeps the others, such as ← and → for several items.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        if KeyChord(event).flatMap(KeyBindingTable.cleaner.command) == .quickLook {
            pane?.closeQuickLook()
            return true
        }
        let fileView = pane?.fileViewController
        let isInLine = list.count == 1 && fileView is IconViewController
        let keys: [NSEvent.SpecialKey] =
            isInLine ? [.upArrow, .downArrow, .leftArrow, .rightArrow] : [.upArrow, .downArrow]
        guard let key = event.specialKey, keys.contains(key) else { return false }
        fileView?.content.keyDown(with: event)
        return true
    }
}
