import AppCore
import AppKit

/// The content of a main window: the pane area, with room for the bottom panel below it (ui.md section 1.3).
public final class ContentSplitViewController: NSSplitViewController {
    private let window: MainWindow
    let paneArea: PaneAreaViewController
    private weak var connected: NSWindow?

    public init(window: MainWindow, chrome: any PaneChromeProvider) {
        self.window = window
        paneArea = PaneAreaViewController(
            model: window.model, folders: [window.folders.first, window.folders.second], chrome: chrome)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// The width that the visible panes need, with the divider between them.
    public static func minimumWidth(for layout: PaneLayout) -> CGFloat {
        let pane = PaneAreaViewController.minimumWidth
        return layout == .sideBySide ? 2 * pane + 1 : pane
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = false
        splitView.dividerStyle = .thin
        addSplitViewItem(NSSplitViewItem(viewController: paneArea))
        window.model.onCloseRequest = { [weak self] in self?.view.window?.performClose(nil) }
        window.model.onFocusFileView = { [weak self] in self?.paneArea.focusActivePane() }
        window.model.onQuickLook = { [weak self] in self?.paneArea.toggleQuickLook() }
        window.model.onGoToFolder = { [weak self] in self?.paneArea.goToFolder() }
        window.model.onFilterInPane = { [weak self] in self?.paneArea.focusFilter() }
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        connectWindow()
        // Not when a view already has the focus.
        if let window = view.window, window.firstResponder === window { paneArea.focusActivePane() }
    }

    // MARK: - Restoration

    /// Puts the window where it was, and tells the model of its place and its end.
    private func connectWindow() {
        guard let shown = view.window, shown !== connected else { return }
        connected = shown
        if let frame = window.model.frame { shown.setFrame(from: frame) }
        let center = NotificationCenter.default
        for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
            center.addObserver(self, selector: #selector(recordFrame), name: name, object: shown)
        }
        center.addObserver(
            self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: shown)
        center.addObserver(
            self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: shown)
        recordFrame()
        window.didOpen()
        if shown.isKeyWindow { window.didBecomeKey() }
    }

    @objc private func recordFrame() {
        // Full screen is not where the window goes back to.
        guard let connected, !connected.styleMask.contains(.fullScreen) else { return }
        window.model.frame = connected.frameDescriptor
    }

    @objc private func windowDidBecomeKey() { window.didBecomeKey() }

    @objc private func windowWillClose() {
        for pane in paneArea.panes { pane.windowWillClose() }
        window.willClose()
    }
}
