import AppCore
import AppKit
import Observation

/// The two panes, side by side or stacked, or only the active one (ui.md section 2.1).
final class PaneAreaViewController: NSSplitViewController {
    static let minimumWidth: CGFloat = 280
    private static let minimumHeight: CGFloat = 160

    private let model: WindowModel
    let panes: [PaneViewController]
    /// The length that was last divided between the panes.
    private var dividedLength: CGFloat = 0
    private var isPlacing = false
    /// Whether the user drags the divider between the panes. The edge of the window and those of the views around the
    /// panes also resize them. Replaced by tests.
    lazy var isDragging: () -> Bool = { [weak self] in
        guard let self, let event = NSApplication.shared.currentEvent, event.type == .leftMouseDragged,
            event.window === view.window, !view.inLiveResize
        else { return false }
        let position = splitView.convert(event.locationInWindow, from: nil)
        return splitView.bounds.insetBy(dx: 10, dy: 10).contains(position)
    }

    init(model: WindowModel, folders: [PaneFolder], chrome: any PaneChromeProvider) {
        self.model = model
        panes = folders.map { PaneViewController(folder: $0, chrome: chrome) }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.dividerStyle = .thin
        for pane in panes {
            addSplitViewItem(NSSplitViewItem(viewController: pane))
            pane.tabStrip.onDrop = { [weak self] in self?.dropTab($0, from: $1, at: $2) }
        }
        observe()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        // AppKit would give all of a new length to one pane.
        if length != dividedLength { placeDivider() }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        // AppKit names the divider also when the app places it.
        guard notification.userInfo?["NSSplitViewDividerIndex"] != nil, isDragging(), !isPlacing, showsBoth
        else {
            return
        }
        let first = panes[0].view.frame
        model.paneSplit = (splitView.isVertical ? first.width : first.height) / length
    }

    private var activePane: PaneViewController { panes[model.activePane == .first ? 0 : 1] }

    func focusActivePane() {
        activePane.focusFileView()
    }

    func toggleQuickLook() {
        activePane.toggleQuickLook()
    }

    func goToFolder() {
        activePane.goToFolder()
    }

    func focusFilter() {
        activePane.focusFilter()
    }

    func openContextMenu() {
        activePane.openContextMenu()
    }

    func share() {
        activePane.share()
    }

    // MARK: - Tabs

    /// The end of a drag that began on a tab: over the other pane the tab moves there, and outside the window into a
    /// window of its own. Anywhere else it stays.
    private func dropTab(_ tab: TabModel, from side: PaneSide, at point: NSPoint) {
        guard let window = view.window, let index = model.pane(side).tabs.firstIndex(where: { $0 === tab }) else {
            return
        }
        let other = panes[side == .first ? 1 : 0].view
        if model.visiblePanes.contains(side.other), other.bounds.contains(other.convert(point, from: nil)) {
            model.moveTabToOtherPane(at: index, from: side)
        } else if !NSRect(origin: .zero, size: window.frame.size).contains(point) {
            model.moveTabToNewWindow(at: index, from: side)
        }
    }

    // MARK: - Following the window

    private func observe() {
        track(for: self) {
            _ = (model.visiblePanes, model.layout, model.paneSplit)
        } onChange: { controller in
            Task { [weak controller] in controller?.observe() }
        }
        arrange()
    }

    private func arrange() {
        // A pane that is hidden loses the focus.
        let hadFocus = view.window?.firstResponder is any FileContentView
        splitView.isVertical = model.layout != .stacked
        for (item, side) in zip(splitViewItems, [PaneSide.first, .second]) {
            item.minimumThickness = splitView.isVertical ? Self.minimumWidth : Self.minimumHeight
            item.isCollapsed = !model.visiblePanes.contains(side)
        }
        splitView.layoutSubtreeIfNeeded()
        placeDivider()
        if hadFocus { focusActivePane() }
    }

    private var showsBoth: Bool { !splitViewItems.contains(where: \.isCollapsed) }

    /// What the panes share.
    private var length: CGFloat {
        (splitView.isVertical ? splitView.bounds.width : splitView.bounds.height) - splitView.dividerThickness
    }

    private func placeDivider() {
        dividedLength = length
        guard showsBoth, length > 0 else { return }
        let first = panes[0].view.frame
        let position = (length * model.paneSplit).rounded()
        // The user has just dragged it there.
        guard position != (splitView.isVertical ? first.width : first.height) else { return }
        isPlacing = true
        splitView.setPosition(position, ofDividerAt: 0)
        isPlacing = false
    }
}
