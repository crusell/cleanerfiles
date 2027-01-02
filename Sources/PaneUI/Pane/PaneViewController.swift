import AppCore
import AppKit
import EngineProtocol
import Observation
import VFS

/// One pane: tab strip, path bar, search bar, filter bar, banner, file view with the state view over it, and status bar (ui.md section 1.3).
@MainActor
public final class PaneViewController: NSViewController {
    /// A folder that is read faster than this shows no loading view (design-spec.md section 9.2).
    static let loadingDelay = Duration.milliseconds(150)

    /// What the provider has been asked for. The number of items that are being read is no part of it.
    private struct Asked: Equatable {
        let tab: ObjectIdentifier
        let location: Location
        let viewMode: ViewMode
        let state: PaneState
        /// What found nothing: the view names it.
        let search: TabSearch.Subject?
        let filter: String?
    }

    let folder: PaneFolder
    private let chrome: any PaneChromeProvider
    private let sleep: @Sendable (Duration) async throws -> Void

    let tabStrip: TabStripView
    let pathBar: PathBarViewController
    /// Always in the stack, and hidden without a filter: its field keeps the focus while the state views change.
    let filterBar = FilterBarView()
    let statusBar = StatusBarView()
    /// For every view of the pane that takes or starts a drag.
    let drops: DropController
    /// Holds the file view, and the state view over it.
    let container: NSView = ContainerView()
    private let stack: NSStackView

    /// The only one, and it serves the current tab.
    package private(set) var fileViewController: (any FileView)?
    private var shownViewMode: ViewMode?
    private(set) var stateViewController: NSViewController?
    /// Of the state view, with the top that it was shown with. nil without one.
    private var stateViewTop: (constraint: NSLayoutConstraint, shown: CGFloat)?
    private var bannerViewController: NSViewController?
    private var searchBarViewController: NSViewController?
    /// The tab that the search bar has been asked for; nil without a search.
    private var searchedTab: ObjectIdentifier?
    /// Whether the last capabilities that were known said legacy SCP, and of which file system. A navigation forgets the
    /// capabilities of the tab until the new folder answers, and the mark must not blink meanwhile.
    private var knownLimited: (fileSystem: FileSystemID, isLimited: Bool)?
    /// While the pane controls the Quick Look panel, which does not keep them.
    var previewItems: PreviewItems?
    private var asked: Asked?
    /// What the state view was made for.
    private var shown: Asked?
    private var waitingForLoadingView: Task<Void, Never>?

    /// The clock times the delay of the loading view.
    public init(folder: PaneFolder, chrome: any PaneChromeProvider, clock: some Clock<Duration> = ContinuousClock()) {
        self.folder = folder
        self.chrome = chrome
        sleep = { try await clock.sleep(for: $0) }
        drops = DropController(window: folder.window, side: folder.side)
        tabStrip = TabStripView(window: folder.window, side: folder.side)
        pathBar = PathBarViewController(window: folder.window, side: folder.side) {
            try await folder.path(typed: $0)
        }
        pathBar.commandTitle = { chrome.contextMenuTitle(for: $0, hasTrash: false) }
        stack = NSStackView(views: [tabStrip, pathBar.view, filterBar, container, statusBar])
        super.init(nibName: nil, bundle: nil)
        filterBar.isHidden = true
        tabStrip.drops = drops
        pathBar.drops = drops
        drops.onFeedback = { [statusBar] in statusBar.drop = $0 }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        waitingForLoadingView?.cancel()
    }

    /// Go to Folder…
    public func goToFolder() {
        loadViewIfNeeded()
        pathBar.beginGoToFolder()
    }

    /// Filter in Pane. The bar is laid out first, because the model has only just changed.
    func focusFilter() {
        loadViewIfNeeded()
        showBars()
        view.layoutSubtreeIfNeeded()
        view.window?.makeFirstResponder(filterBar.field)
    }

    // MARK: - View

    public override func loadView() {
        let pane = PaneView()
        pane.onMouseDown = { [weak self] in self?.activate() }
        pane.onFirstResponder = { [weak self] in self?.firstResponderChanged() }

        // The stack view takes a hidden tab strip out, so that it has no space.
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 0
        pane.addSubview(stack)
        pin(stack, to: pane)
        // Its alignment alone leaves a view as wide as what is in it. Not the tab strip, which is taken out and put back,
        // and which has no width of its own.
        for part in [pathBar.view, container, statusBar] {
            part.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        // A state view lies over the file view, and passes a right click and a drag on to this one.
        if let container = container as? ContainerView {
            container.onMenu = { [weak self] in self?.fileViewController?.emptySpaceMenu() }
            container.takeDrops(with: drops) { [weak self] in self?.backgroundTarget }
        }

        pane.setAccessibilityElement(true)
        pane.setAccessibilityRole(.group)
        switch folder.side {
        case .first:
            pane.setAccessibilityIdentifier("pane.first")
            pane.setAccessibilityLabel(String(localized: "pane.accessibility.first", bundle: .module))
        case .second:
            pane.setAccessibilityIdentifier("pane.second")
            pane.setAccessibilityLabel(String(localized: "pane.accessibility.second", bundle: .module))
        }
        view = pane
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        addChild(pathBar)
        pathBar.onEndEditing = { [weak self] in self?.focusFileView() }
        connectFilterBar()

        let center = NotificationCenter.default
        center.addObserver(
            self, selector: #selector(appActivityChanged), name: NSApplication.didBecomeActiveNotification,
            object: nil)
        center.addObserver(
            self, selector: #selector(appActivityChanged), name: NSApplication.didResignActiveNotification,
            object: nil)
        center.addObserver(
            self, selector: #selector(windowDidBecomeKey), name: NSWindow.didBecomeKeyNotification, object: nil)
        folder.isAppActive = NSApplication.shared.isActive
        observe()
        observeActivePane()
    }

    /// Returns the constraint of the top edge.
    @discardableResult
    private func pin(_ view: NSView, to other: NSView, top: CGFloat = 0) -> NSLayoutConstraint {
        view.translatesAutoresizingMaskIntoConstraints = false
        let topEdge = view.topAnchor.constraint(equalTo: other.topAnchor, constant: top)
        NSLayoutConstraint.activate([
            topEdge,
            view.leadingAnchor.constraint(equalTo: other.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: other.trailingAnchor),
            view.bottomAnchor.constraint(equalTo: other.bottomAnchor),
        ])
        return topEdge
    }

    // MARK: - Following the folder

    private func observe() {
        let (tab, location, summary, rootName, connection, isUnencrypted, isLimited, edits) = withObservationTracking {
            // What the bars show, and the view mode.
            _ = (folder.tab.filter, folder.tab.search, folder.tab.viewMode)
            let connection = folder.connection.map { _ in
                PathBarConnection(server: folder.serverName, state: folder.connectionState)
            }
            return (
                folder.tab, folder.tab.location, folder.summary, folder.volumeNames[.root], connection,
                chrome.isUnencrypted(folder.tab.location.fileSystem), folder.tab.capabilities?.limited,
                self.edits(in: folder.tab.location)
            )
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                // The folder follows a change of the window in a task of its own, which is queued by now. After it, the
                // summary is that of the tab.
                await Task.yield()
                self?.observe()
            }
        }
        // Only a local folder is on the volume of the Mac.
        pathBar.rootName = (location.fileSystem == .local ? rootName : connection?.server) ?? "/"
        pathBar.connection = connection
        pathBar.isUnencrypted = isUnencrypted
        if let isLimited { knownLimited = (location.fileSystem, isLimited) }
        pathBar.isLimited = knownLimited.map { $0.fileSystem == location.fileSystem && $0.isLimited } ?? false
        statusBar.summary = summary
        statusBar.edits = edits
        showFileView(of: tab)
        dimFileView(for: summary.state)
        showBars()
        askForChrome(summary, of: tab, at: location)
    }

    private func edits(in location: Location) -> PaneEdits {
        let sessions = folder.window.remoteEdits?.sessions(in: location) ?? []
        return PaneEdits(
            count: sessions.count, opening: sessions.first { $0.editor == nil }.map { VisibleName.isolated($0.name) })
    }

    private func showFileView(of tab: TabModel) {
        guard fileViewController?.tab !== tab || shownViewMode != tab.shownViewMode else { return }
        shownViewMode = tab.shownViewMode
        let hadFocus = isFocused(container)
        fileViewController?.endRename()
        // The old view goes with its scroll view. No scroll view gets another document view (ui.md section 1.3).
        remove(fileViewController)
        let fileView: any FileView =
            switch tab.shownViewMode {
            case .columns: ColumnViewController(tab: tab, window: folder.window)
            case .list: ListViewController(tab: tab, window: folder.window)
            case .icons: IconViewController(tab: tab, window: folder.window)
            }
        fileView.contextMenuHost = ContextMenuHost(
            activate: { [weak self] in self?.activate() },
            title: { [chrome] in chrome.contextMenuTitle(for: $0, hasTrash: $1) })
        fileView.drops = drops
        fileViewController = fileView
        addChild(fileView)
        // Under a state view, which can be there already.
        container.addSubview(fileView.view, positioned: .below, relativeTo: nil)
        pin(fileView.view, to: container)
        // Only now: while the view loads, the state view can still be that of another tab. Column view uses the callback
        // of its columns itself.
        (fileView as? FileViewController)?.onRowsChange = { [weak self] in self?.placeStateView() }
        if hadFocus { focusFileView() }
    }

    /// The last listing of a server that is away for now.
    private func dimFileView(for state: PaneState) {
        let isAway =
            switch state {
            case .reconnecting, .offline: true
            default: false
            }
        fileViewController?.view.alphaValue = isAway ? 0.5 : 1
    }

    /// The state of the connection itself, and so of no single column.
    private func isOfWholePane(_ state: PaneState) -> Bool {
        switch state {
        case .notConnected, .connecting, .disconnected: true
        case .offline: folder.isOfflineWithoutRows
        case .error: folder.connectionState?.paneState == state
        default: false
        }
    }

    private func askForChrome(_ summary: PaneSummary, of tab: TabModel, at location: Location) {
        var comparable = summary.state
        if case .loadingMore = comparable { comparable = .loadingMore(count: 0) }
        let isEmpty = comparable == .noResults
        let now = Asked(
            tab: ObjectIdentifier(tab), location: location, viewMode: tab.shownViewMode, state: comparable,
            search: isEmpty ? tab.search?.subject : nil, filter: isEmpty ? tab.filter : nil)
        guard now != asked else { return }
        let isSameFolder = asked?.tab == now.tab && asked?.location == now.location
        asked = now
        waitingForLoadingView?.cancel()
        showBanner(chrome.banner(for: summary.state, in: folder, current: bannerViewController))

        switch summary.state {
        // Each column shows its own state, and the others stay usable.
        case _ where tab.shownViewMode == .columns && !isOfWholePane(summary.state):
            shown = nil
            showStateView(nil)
        // A folder without rows would be left blank for the time of the refresh.
        case .refreshing where summary.itemCount == 0 && isSameFolder:
            break
        case .loading:
            shown = nil
            showStateView(nil)
            waitingForLoadingView = Task { [weak self, sleep] in
                try? await sleep(Self.loadingDelay)
                guard !Task.isCancelled, let self else { return }
                // The skeleton rows belong under the header of the list.
                showStateView(
                    chrome.stateView(for: .loading, in: folder),
                    below: (fileViewController?.content as? NSTableView)?.headerView?.frame.height ?? 0)
            }
        // The refresh above has ended as it began.
        case _ where now == shown:
            break
        default:
            showStateView(chrome.stateView(for: summary.state, in: folder))
            shown = now
        }
    }

    private var backgroundTarget: DropTarget? {
        folder.tab.dropFolder.map { DropTarget(folder: $0, id: "pane.background", open: nil) }
    }

    // MARK: - The search and filter bars

    private func connectFilterBar() {
        filterBar.field.onText = { [weak self] in self?.folder.tab.filter = $0 }
        filterBar.field.onCancel = { [weak self] in
            self?.folder.tab.filter = nil
            self?.focusFileView()
        }
        filterBar.field.onMoveDown = { [weak self] in self?.focusFileView() }
        filterBar.field.onSubmit = { [weak self] in self?.focusFileView() }
    }

    /// Follows the current tab. Does nothing when the bars are so already.
    private func showBars() {
        let tab = folder.tab
        showSearchBar(of: tab)
        // In This Folder the filter is the search, which has its own field.
        let isOpen = tab.hasOpenFilter
        if isOpen { filterBar.field.show(tab.filter ?? "") }
        guard filterBar.isHidden == isOpen else { return }
        let hadFocus = !isOpen && isFocused(filterBar)
        filterBar.isHidden = !isOpen
        if hadFocus { focusFileView() }
    }

    /// Asks the provider only when a search begins or ends, or the tab changes.
    private func showSearchBar(of tab: TabModel) {
        let searched = tab.search == nil ? nil : ObjectIdentifier(tab)
        guard searched != searchedTab else { return }
        searchedTab = searched
        let hadFocus = searchBarViewController.map { isFocused($0.view) } ?? false
        remove(searchBarViewController)
        searchBarViewController = searched == nil ? nil : chrome.searchBar(in: folder)
        if let searchBarViewController { insert(searchBarViewController, above: filterBar) }
        if hadFocus { focusFileView() }
    }

    private func isFocused(_ ancestor: NSView) -> Bool {
        (view.window?.firstResponder as? NSView)?.isDescendant(of: ancestor) == true
    }

    private func insert(_ bar: NSViewController, above next: NSView) {
        addChild(bar)
        stack.insertArrangedSubview(bar.view, at: stack.arrangedSubviews.firstIndex(of: next) ?? 0)
        // A long text must not widen the pane.
        bar.view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        bar.view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func showBanner(_ banner: NSViewController?) {
        guard banner !== bannerViewController else { return }
        remove(bannerViewController)
        bannerViewController = banner
        // Between the path bar, with its bars, and the file view.
        if let banner { insert(banner, above: container) }
    }

    private func showStateView(_ stateView: NSViewController?, below top: CGFloat = 0) {
        remove(stateViewController)
        stateViewController = stateView
        stateViewTop = nil
        guard let stateView else { return }
        addChild(stateView)
        container.addSubview(stateView.view)
        stateViewTop = (pin(stateView.view, to: container, top: top), top)
        placeStateView()
    }

    /// Below the parent row, which stays in view and takes clicks, also in a folder without items.
    private func placeStateView() {
        guard let (constraint, shown) = stateViewTop else { return }
        let fileView = fileViewController as? FileViewController
        let rowBottom = fileView?.parentRowBottom
        let top = rowBottom.map { max(0, $0) } ?? shown
        guard constraint.constant != top else { return }
        constraint.constant = top
        if rowBottom != nil { fileView?.revealParentRow() }
    }

    private func remove(_ child: NSViewController?) {
        child?.view.removeFromSuperview()
        child?.removeFromParent()
    }

    // MARK: - Active pane and focus

    private func activate() {
        folder.window.activePane = folder.side
    }

    private func firstResponderChanged() {
        let responder = view.window?.firstResponder
        if isFocused(container) {
            activate()
            updateQuickLook()
        }
        // Both panes see every change, and both come to the same answer.
        // A terminal is no NSText, but takes text input.
        folder.window.keyFocus =
            responder is any FileContentView
            ? .fileView : responder is NSText || responder is any NSTextInputClient ? .text : .elsewhere
    }

    /// The keyboard follows the active pane from file view to file view, and stays where it is when it is elsewhere.
    private func observeActivePane() {
        track(for: self) {
            _ = folder.window.activePane
        } onChange: { controller in
            Task { [weak controller] in
                guard let controller else { return }
                controller.observeActivePane()
                if controller.folder.window.activePane == controller.folder.side,
                    controller.view.window?.firstResponder is any FileContentView
                {
                    controller.focusFileView()
                }
            }
        }
    }

    /// ⌃↩.
    func openContextMenu() {
        _ = fileViewController?.openContextMenu()
    }

    func share() {
        fileViewController?.share()
    }

    func focusFileView() {
        view.window?.makeFirstResponder(fileViewController?.content)
    }

    // MARK: - Following the app

    @objc private func appActivityChanged(_ notification: Notification) {
        folder.isAppActive = notification.name == NSApplication.didBecomeActiveNotification
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        if let window = view.window, notification.object as? NSWindow === window {
            folder.windowBecameKey()
        }
    }
}

/// Holds the file view and the state view over it, and takes the drags that neither of them takes.
private final class ContainerView: NSView {
    var onMenu: (() -> NSMenu?)?
    private var drops: DropController?
    private var dropTarget: () -> DropTarget? = { nil }
    private let ring = DropRingView()

    func takeDrops(with drops: DropController, target: @escaping () -> DropTarget?) {
        self.drops = drops
        dropTarget = target
        registerForDraggedTypes(DropController.types)
    }

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }

    override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        let operation = drops?.update(info, over: dropTarget()) ?? []
        ring.show(!operation.isEmpty, over: bounds, of: self)
        return operation
    }

    override func draggingExited(_ info: (any NSDraggingInfo)?) {
        ring.removeFromSuperview()
        drops?.exited()
    }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool {
        ring.removeFromSuperview()
        return drops?.perform(info, on: dropTarget()) ?? false
    }

    override func draggingEnded(_ info: any NSDraggingInfo) {
        ring.removeFromSuperview()
        drops?.ended()
    }

    /// A right click that no view in it has taken. On a scroller or the preview of a file it is not one on empty space.
    override func menu(for event: NSEvent) -> NSMenu? {
        var view = superview.flatMap { hitTest($0.convert(event.locationInWindow, from: nil)) }
        while let part = view, part !== self {
            if part is NSScroller || part is PreviewColumnView { return nil }
            view = part.superview
        }
        return onMenu?()
    }
}

/// Around the whole file view while a drop would go into its folder (design-spec.md section 8.3).
final class DropRingView: NSView {
    private static let width: CGFloat = 2

    init() {
        super.init(frame: .zero)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Above all other subviews of `view`, one of which can have come since the last time.
    func show(_ isShown: Bool, over frame: NSRect, of view: NSView) {
        if !isShown {
            removeFromSuperview()
        } else if superview == nil {
            self.frame = frame
            view.addSubview(self)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setStroke()
        let path = NSBezierPath(rect: bounds.insetBy(dx: Self.width / 2, dy: Self.width / 2))
        path.lineWidth = Self.width
        path.stroke()
    }
}

/// The root view of a pane.
private final class PaneView: NSView {
    /// Called before the view that was clicked gets the event.
    var onMouseDown: (() -> Void)?
    var onFirstResponder: (() -> Void)?
    private var followingFirstResponder: NSKeyValueObservation?
    /// Sees every click. The views in the pane keep theirs to themselves, and the first responder does not change when
    /// the file view has the focus already.
    private var clickMonitor: Any?

    isolated deinit {
        stopMonitoring()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        followingFirstResponder = window?.observe(\.firstResponder) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.onFirstResponder?() }
        }
        stopMonitoring()
        guard window != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            if let self, isHit(by: event) { onMouseDown?() }
            return event
        }
    }

    private func stopMonitoring() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    /// Asks the window, because the pane can be hidden or lie under another view.
    private func isHit(by event: NSEvent) -> Bool {
        guard let window, event.window === window, let content = window.contentView else { return false }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        return content.hitTest(point)?.isDescendant(of: self) == true
    }
}
