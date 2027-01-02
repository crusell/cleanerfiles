import AppCore
import AppKit

/// The content of a main window: the pane area, with the bottom panel below it (ui.md section 1.3).
public final class ContentSplitViewController: NSSplitViewController {
    private let window: MainWindow
    let paneArea: PaneAreaViewController
    private let chrome: any PaneChromeProvider
    private weak var connected: NSWindow?
    /// nil until the panel is first shown.
    private var panelItem: NSSplitViewItem?
    private var isPlacing = false
    /// The height of the split view when the panel was last placed.
    private var placedInHeight: CGFloat = 0
    private var animations = 0
    /// Makes the panel give way in a window that is too low for it, so that the panes stay usable. Not required, and not
    /// as `minimumThickness` of the pane area: with that, AppKit does not come to an end laying out a low window.
    private lazy var paneFloor: NSLayoutConstraint = {
        let floor = paneArea.view.heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        // Above the holding priority of the panel.
        floor.priority = .defaultLow + 20
        return floor
    }()

    private var minimumPaneAreaHeight: CGFloat {
        // Stacked panes need that much each.
        window.model.layout == .stacked ? 2 * 160 + splitView.dividerThickness : 160
    }

    /// Replaced by tests.
    lazy var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// Whether the user drags the divider above the panel. The edge of the window and the divider between the panes also
    /// resize the views here. Replaced by tests.
    lazy var isDragging: () -> Bool = { [weak self] in
        guard let self, let event = NSApplication.shared.currentEvent, event.type == .leftMouseDragged,
            event.window === view.window, !view.inLiveResize, let panel = panelItem?.viewController.view
        else { return false }
        let position = splitView.convert(event.locationInWindow, from: nil)
        let edge = panel.convert(panel.bounds, to: splitView)
        return abs(position.y - edge.minY) <= 10
    }

    public init(window: MainWindow, chrome: any PaneChromeProvider) {
        self.window = window
        self.chrome = chrome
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
        let panes = NSSplitViewItem(viewController: paneArea)
        panes.holdingPriority = .defaultLow
        addSplitViewItem(panes)
        window.model.onCloseRequest = { [weak self] in self?.view.window?.performClose(nil) }
        window.model.onFocusFileView = { [weak self] in self?.paneArea.focusActivePane() }
        window.model.onQuickLook = { [weak self] in self?.paneArea.toggleQuickLook() }
        window.model.onGoToFolder = { [weak self] in self?.paneArea.goToFolder() }
        window.model.onFilterInPane = { [weak self] in self?.paneArea.focusFilter() }
        window.model.onOpenContextMenu = { [weak self] in self?.paneArea.openContextMenu() }
        window.model.onShare = { [weak self] in self?.paneArea.share() }
        window.onBringToFront = { [weak self] in
            guard let shown = self?.view.window else { return }
            if shown.isMiniaturized { shown.deminiaturize(nil) }
            shown.makeKeyAndOrderFront(nil)
        }
        observePanel()
    }

    public override func viewDidLayout() {
        super.viewDidLayout()
        placePanelInNewHeight()
    }

    public override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        // Not every new height of the window comes through `viewDidLayout`.
        placePanelInNewHeight()
        // AppKit names the divider also when the app places it.
        guard notification.userInfo?["NSSplitViewDividerIndex"] != nil, isDragging(), !isPlacing,
            let panel = panelItem, !panel.isCollapsed
        else { return }
        window.model.bottomPanel.height = panel.viewController.view.frame.height
    }

    public override func viewDidAppear() {
        super.viewDidAppear()
        connectWindow()
        // Not when a view already has the focus.
        if let window = view.window, window.firstResponder === window { paneArea.focusActivePane() }
    }

    // MARK: - Bottom panel

    private func observePanel() {
        track(for: self) {
            _ = (window.model.bottomPanel.tab, window.model.layout)
        } onChange: { controller in
            Task { [weak controller] in controller?.observePanel() }
        }
        paneFloor.constant = minimumPaneAreaHeight
        showPanel(window.model.bottomPanel.tab != nil)
        if animations == 0 { placePanel() }
    }

    private func showPanel(_ isShown: Bool) {
        if panelItem == nil {
            guard isShown, let content = chrome.bottomPanel(in: window) else { return }
            let item = NSSplitViewItem(viewController: BottomPanelSlot(content))
            item.minimumThickness = BottomPanelState.minimumHeight
            // The pane area takes the changes of the window height.
            item.holdingPriority = .defaultLow + 10
            item.viewController.view.frame.size.height = window.model.bottomPanel.height
            item.isCollapsed = true
            addSplitViewItem(item)
            panelItem = item
            paneFloor.isActive = true
        }
        guard let panelItem, panelItem.isCollapsed == isShown else { return }
        // A window that is not on the screen yet is simply as the model says.
        guard view.window?.isVisible == true, !reducesMotion() else {
            panelItem.isCollapsed = !isShown
            splitView.layoutSubtreeIfNeeded()
            placePanel()
            return
        }
        animations += 1
        NSAnimationContext.runAnimationGroup { _ in
            panelItem.animator().isCollapsed = !isShown
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated { self?.animationDidEnd() }
        }
    }

    private func animationDidEnd() {
        animations -= 1
        guard animations == 0, let panelItem else { return }
        // The end of an earlier animation can win over a later one.
        let isCollapsed = window.model.bottomPanel.tab == nil
        if panelItem.isCollapsed != isCollapsed { panelItem.isCollapsed = isCollapsed }
        placePanel()
    }

    /// Only for a new height: placing the panel lays out again.
    private func placePanelInNewHeight() {
        if animations == 0, splitView.bounds.height != placedInHeight { placePanel() }
    }

    /// Gives the panel the height of the model, as far as the window has room for it.
    private func placePanel() {
        guard let panelItem, !panelItem.isCollapsed, !isPlacing else { return }
        placedInHeight = splitView.bounds.height
        let height = splitView.bounds.height - splitView.dividerThickness - window.model.bottomPanel.height
        let position = max(height, minimumPaneAreaHeight)
        guard paneArea.view.frame.height != position else { return }
        isPlacing = true
        splitView.setPosition(position, ofDividerAt: 0)
        isPlacing = false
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
        center.addObserver(
            self, selector: #selector(sheetWillBegin), name: NSWindow.willBeginSheetNotification, object: shown)
        center.addObserver(
            self, selector: #selector(sheetDidEnd), name: NSWindow.didEndSheetNotification, object: shown)
        window.model.hasSheet = shown.attachedSheet != nil
        recordFrame()
        window.didOpen()
        if shown.isKeyWindow { window.didBecomeKey() }
    }

    @objc private func recordFrame() {
        // Full screen is not where the window goes back to.
        guard let connected, !connected.styleMask.contains(.fullScreen) else { return }
        window.model.frame = connected.frameDescriptor
    }

    @objc private func sheetWillBegin() { window.model.hasSheet = true }

    @objc private func sheetDidEnd() {
        // In the next turn, when the next sheet hangs on the window if one has waited.
        Task { [weak self] in
            if let self { window.model.hasSheet = connected?.attachedSheet != nil }
        }
    }

    @objc private func windowDidBecomeKey() { window.didBecomeKey() }

    @objc private func windowWillClose() {
        for pane in paneArea.panes { pane.windowWillClose() }
        window.willClose()
    }
}

/// The panel is content, so it is opaque (design-spec.md section 2.5).
private final class BottomPanelSlot: NSViewController {
    private let content: NSViewController

    init(_ content: NSViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func loadView() {
        let background = NSBox()
        background.boxType = .custom
        background.borderWidth = 0
        background.contentViewMargins = .zero
        background.fillColor = .windowBackgroundColor
        addChild(content)
        background.contentView = content.view
        view = background
    }
}
