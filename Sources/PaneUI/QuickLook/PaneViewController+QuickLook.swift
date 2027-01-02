import AppKit
import QuickLookUI

/// The panel looks for its controller along the responder chain, so the pane with the focus controls it.
extension PaneViewController {
    public override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // AppKit calls both on the main thread. They are declared for every object, so without an actor.

    public override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            let items = PreviewItems(
                pane: self, currentIndex: { [weak panel] in panel?.currentPreviewItemIndex ?? 0 },
                onFile: { [weak panel] in panel?.refreshCurrentPreviewItem() }
            ) { [weak panel] earlier, list in
                guard let panel else { return }
                // The panel knows its item by the index only.
                let index = list.index(ofItem: panel.currentPreviewItemIndex, in: earlier) ?? 0
                panel.reloadData()
                if list.count > 0 { panel.currentPreviewItemIndex = index }
            }
            previewItems = items
            panel.dataSource = items
            panel.delegate = items
            if let content = panel.contentView {
                items.placeholder.frame = content.bounds
                items.placeholder.autoresizingMask = [.width, .height]
                content.addSubview(items.placeholder)
            }
        }
    }

    public override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
            previewItems?.close()
            previewItems = nil
        }
    }

    func toggleQuickLook() {
        if Self.visiblePanel != nil {
            closeQuickLook()
        } else {
            focusFileView()
            QLPreviewPanel.shared()?.makeKeyAndOrderFront(nil)
        }
    }

    func closeQuickLook() {
        Self.visiblePanel?.orderOut(nil)
    }

    /// The panel does not keep its items, so it must not outlive them.
    func windowWillClose() {
        guard previewItems != nil, let panel = QLPreviewPanel.shared() else { return }
        panel.orderOut(nil)
        // Unless closing it has done so.
        if previewItems != nil { endPreviewPanelControl(panel) }
    }

    /// The panel looks for its controller by itself only when another window becomes the key or main window.
    func updateQuickLook() {
        Self.visiblePanel?.updateController()
    }

    /// nil also when there is none yet. Asking for the shared one would make it.
    private static var visiblePanel: QLPreviewPanel? {
        guard QLPreviewPanel.sharedPreviewPanelExists(), let panel = QLPreviewPanel.shared(), panel.isVisible else {
            return nil
        }
        return panel
    }
}
