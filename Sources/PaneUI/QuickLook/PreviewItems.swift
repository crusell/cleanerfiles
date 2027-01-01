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

    private let previews: QuickLookCache?
    /// Covers the content of the panel while the file of its item is not here.
    private(set) lazy var placeholder = PreviewPlaceholderView { [weak self] in self?.perform($0) }
    private var texts = PreviewTexts()
    private var isClosed = false
    /// Of the item that the panel shows. It has to be asked: that the property can be observed is not documented.
    private let currentIndex: () -> Int
    /// The file of the item that is shown has come.
    private let onFile: () -> Void

    init(
        pane: PaneViewController, currentIndex: @escaping () -> Int = { 0 }, onFile: @escaping () -> Void = {},
        onChange: @escaping (PreviewList, PreviewList) -> Void
    ) {
        self.pane = pane
        folder = pane.folder
        list = PreviewList(of: pane.folder.tab)
        previews = pane.folder.window.previews
        self.currentIndex = currentIndex
        self.onFile = onFile
        self.onChange = onChange
        super.init()
        observe()
        observeState()
        currentItemMayHaveChanged()
    }

    isolated deinit { following?.cancel() }

    /// The panel is closed, or another pane controls it.
    func close() {
        isClosed = true
        following?.cancel()
        placeholder.removeFromSuperview()
        previews?.close()
    }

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
        currentItemMayHaveChanged()
    }

    // MARK: - Files of servers

    private func observeState() {
        track(for: self) {
            _ = (previews?.state, folder.summary)
        } onChange: { items in
            Task { [weak items] in items?.observeState() }
        }
        updatePlaceholder()
    }

    private func currentItemMayHaveChanged() {
        // The files of the last panel are being removed.
        guard !isClosed else { return }
        previews?.show(list.item(at: currentIndex()))
        updatePlaceholder()
    }

    private func updatePlaceholder() {
        guard list.isRemote, list.count > 0, let previews else {
            placeholder.content = nil
            return
        }
        let connection = folder.tab.location.fileSystem.connectionID.flatMap { folder.window.remote?.connection($0) }
        let host = connection?.name ?? ""
        let wasCovered = placeholder.content != nil
        if let entry = list.entry(at: currentIndex()) {
            placeholder.content = texts.content(previews.state, of: entry, host)
        } else {
            placeholder.content = texts.content(
                ofFolder: folderName ?? host, itemCount: folder.summary.itemCount, host)
        }
        if wasCovered, placeholder.content == nil { onFile() }
    }

    /// nil for the top of the server.
    private var folderName: String? {
        let path = folder.tab.location.path
        return path == .root ? nil : path.name
    }

    private func perform(_ action: PreviewPlaceholderView.Content.Action) {
        switch action {
        case .download, .tryAgain: previews?.download()
        case .cancel: previews?.cancel()
        case .reconnect:
            guard let connection = folder.tab.location.fileSystem.connectionID else { return }
            folder.window.remote?.reconnect(connection, in: folder.window.id)
        }
    }

    // MARK: - The panel

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { list.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        guard list.isRemote else { return list.url(at: index) as NSURL? }
        // The panel asks when it goes to another item. It can be there only after this call.
        Task { [weak self] in self?.currentItemMayHaveChanged() }
        let item = list.item(at: index)
        return RemotePreviewItem(title: list.entry(at: index)?.name.display ?? folderName) { [weak previews] in
            item.flatMap { previews?.url(of: $0) }
        }
    }

    /// ↑ and ↓ select in the file view, as ← and → do for a single item in icon view, and the keys of Quick Look close the panel, which itself knows only Space. It
    /// keeps the others, such as ← and → for several items.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        if KeyChord(event).flatMap(KeyBindingTable.cleaner.command) == .quickLook {
            pane?.closeQuickLook()
            return true
        }
        if event.specialKey == .carriageReturn || event.specialKey == .enter, let action = placeholder.content?.action,
            action != .cancel
        {
            perform(action)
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

/// An item of a server. Without a URL as long as its file is not here.
@MainActor
private final class RemotePreviewItem: NSObject, @preconcurrency QLPreviewItem {
    let previewItemTitle: String!
    private let url: () -> URL?

    init(title: String?, url: @escaping () -> URL?) {
        previewItemTitle = title
        self.url = url
    }

    var previewItemURL: URL! { url() }
}
