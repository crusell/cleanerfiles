import AppCore
import AppKit
import EngineProtocol
import Observation
import VFS

/// The connection of a folder on a server, as the path bar shows it.
struct PathBarConnection: Equatable {
    /// nil for a connection that is not known.
    let server: String?
    /// nil without a session.
    let state: ConnectionState?
}

/// The breadcrumb of the current folder, and in its place the text field of Go to Folder (design-spec.md section 2.3).
@MainActor
final class PathBarViewController: NSViewController {
    /// One opening of the field. A result of `resolve` counts only for the one that asked for it.
    private final class Edit {
        let tab: TabModel
        let visit: Int
        let text: String

        @MainActor init(_ tab: TabModel) {
            self.tab = tab
            visit = tab.visit
            text = tab.location.path.typed
        }
    }

    /// For spring-loading.
    private struct CrumbID: Hashable {
        let folder: Location
    }

    private struct Crumbs: Equatable {
        let titles: [String]
        let isActive: Bool
        let hasRule: Bool
    }

    private let model: WindowModel
    private let side: PaneSide
    private var pane: PaneModel { model.pane(side) }
    private let resolve: @MainActor (String) async throws -> VFSPath

    /// The title of the first crumb.
    var rootName = "/" {
        didSet { showCrumbs() }
    }
    /// Shows the indicator before the badge, and the path and the field end before it.
    var isUnencrypted = false {
        didSet { if isUnencrypted != oldValue { layOutEnd() } }
    }
    /// The same for legacy SCP, from the capabilities of the tab.
    var isLimited = false {
        didSet { if isLimited != oldValue { layOutEnd() } }
    }
    /// The field has closed while it had the focus.
    var onEndEditing: (() -> Void)?
    /// Set by the pane.
    var drops: DropController?

    let pathControl = PathControl()
    let field = NSTextField()
    let badge = ConnectionBadgeButton()
    /// nil for a folder on the Mac, which has no badge.
    var connection: PathBarConnection? {
        didSet { showBadge() }
    }
    /// The titles of the commands in the menu of the badge.
    var commandTitle: (String) -> String = { $0 }
    /// Replaced by tests.
    var popUp: (NSMenu, NSView) -> Void = { menu, button in
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: button.bounds.maxY + 4), in: button)
    }
    var differentiatesWithoutColour: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldDifferentiateWithoutColor
    }
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    let indicator = PathIndicatorView(.unencrypted)
    let limitedIndicator = PathIndicatorView(.limited)
    /// Both indicators; a hidden one takes no room.
    private lazy var indicators = NSStackView(views: [limitedIndicator, indicator])
    /// Where the path and the field end: before the indicators, the badge or the end of the bar.
    private var ends: [NSLayoutConstraint] = []
    /// Replaced by tests.
    var beep: () -> Void = { NSSound.beep() }
    var increasesContrast: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    /// The call of `resolve` that the open field waits for.
    private(set) var resolving: Task<Void, Never>?
    private var edit: Edit?
    private var shown: Crumbs?
    private let dropHighlight = DropHighlightView()

    /// As it was when the bar was last told to draw.
    var drewActiveRule: Bool { shown?.hasRule ?? false }

    var showsActiveRule: Bool {
        model.activePane == side && (model.settings.emphasisesActivePane || increasesContrast())
    }

    init(window: WindowModel, side: PaneSide, resolve: @escaping @MainActor (String) async throws -> VFSPath) {
        model = window
        self.side = side
        self.resolve = resolve
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    deinit {
        resolving?.cancel()
    }

    // MARK: - View

    override func loadView() {
        let bar = PathBarView()
        bar.showsRule = { [weak self] in self?.showsActiveRule ?? false }

        pathControl.pathStyle = .standard
        pathControl.font = .systemFont(ofSize: 12)
        pathControl.target = self
        pathControl.action = #selector(clickedCrumb)
        pathControl.onMouseDown = { [weak self] in self?.activate() }
        // A crumb is not a file to drag.
        pathControl.setDraggingSourceOperationMask([], forLocal: true)
        pathControl.setDraggingSourceOperationMask([], forLocal: false)
        pathControl.setAccessibilityLabel(String(localized: "pane.path.label", bundle: .module))
        pathControl.setAccessibilityIdentifier("pane.path")
        pathControl.registerForDraggedTypes(DropController.types)
        pathControl.onDragUpdate = { [weak self] in self?.dragUpdated($0) ?? [] }
        pathControl.onDragExit = { [weak self] in self?.dragExited() }
        pathControl.onDrop = { [weak self] in self?.drop($0) ?? false }
        pathControl.onDragEnd = { [weak self] in self?.dragEnded() }

        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.isHidden = true
        field.setAccessibilityLabel(String(localized: "pane.path.goToFolder", bundle: .module))
        field.setAccessibilityIdentifier("pane.path.field")

        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 30).isActive = true
        indicators.spacing = 8
        indicators.setHuggingPriority(.required, for: .horizontal)
        indicators.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(indicators)
        indicators.centerYAnchor.constraint(equalTo: bar.centerYAnchor).isActive = true
        for control in [pathControl, field] {
            control.translatesAutoresizingMaskIntoConstraints = false
            // A long path must not widen the pane.
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            bar.addSubview(control)
            NSLayoutConstraint.activate([
                control.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
                control.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            ])
        }

        badge.target = self
        badge.action = #selector(showConnectionMenu)
        badge.isHidden = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        // The crumbs give way first, and then the badge, before the pane is widened.
        badge.setContentCompressionResistancePriority(.defaultLow + 10, for: .horizontal)
        bar.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            badge.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        view = bar
        showBadge()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(displayOptionsDidChange),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        observe()
    }

    @objc private func displayOptionsDidChange() {
        view.needsDisplay = true
        showBadge()
    }

    // MARK: - The connection

    private func showBadge() {
        guard isViewLoaded else { return }
        if let connection {
            let shown = ConnectionBadge(
                connection.state, differentiatesWithoutColour: differentiatesWithoutColour(),
                reducesMotion: reducesMotion())
            badge.show(shown, server: connection.server)
        }
        // The field takes the place of the whole bar.
        badge.isHidden = connection == nil || edit != nil
        layOutEnd()
    }

    private func layOutEnd() {
        guard isViewLoaded else { return }
        indicator.isHidden = !isUnencrypted
        limitedIndicator.isHidden = !isLimited
        let showsIndicator = isUnencrypted || isLimited
        // Not arranged in a stack itself, so it would keep its spacing when empty.
        indicators.isHidden = !showsIndicator
        let barOrBadge = badge.isHidden ? view.trailingAnchor : badge.leadingAnchor
        let end = showsIndicator ? indicators.leadingAnchor : barOrBadge
        NSLayoutConstraint.deactivate(ends)
        ends = [
            indicators.trailingAnchor.constraint(equalTo: barOrBadge, constant: -8),
            pathControl.trailingAnchor.constraint(equalTo: end, constant: -8),
            field.trailingAnchor.constraint(equalTo: end, constant: -8),
        ]
        NSLayoutConstraint.activate(ends)
    }

    /// The commands act on the active pane, so this one becomes it first.
    @objc private func showConnectionMenu() {
        activate()
        let menu = NSMenu()
        menu.autoenablesItems = false
        for command in [Command.disconnect, .reconnect, .openTerminalHere, .copyURL] {
            let item = NSMenuItem(
                title: commandTitle(command.id), action: #selector(performConnectionItem), keyEquivalent: "")
            item.target = self
            item.representedObject = command
            item.isEnabled = model.state(of: command).isEnabled
            menu.addItem(item)
        }
        popUp(menu, badge)
    }

    @objc private func performConnectionItem(_ item: NSMenuItem) {
        guard let command = item.representedObject as? Command else { return }
        activate()
        model.perform(command)
    }

    // MARK: - Following the model

    private func observe() {
        withObservationTracking {
            _ = pane.currentTab.location
            _ = pane.currentTab.visit
            _ = (model.activePane, model.settings.emphasisesActivePane)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observe() }
        }
        if let edit, !isCurrent(edit) {
            let hadFocus = field.currentEditor() != nil
            closeField()
            if hadFocus { onEndEditing?() }
        }
        showCrumbs()
    }

    private func showCrumbs() {
        guard isViewLoaded else { return }
        let crumbs = Crumbs(
            titles: [rootName] + pane.currentTab.location.path.components.map(\.display),
            isActive: model.activePane == side, hasRule: showsActiveRule)
        // Items that have not changed are left in place: a click may be tracking one.
        guard crumbs != shown else { return }
        shown = crumbs
        // It belongs to an old item. The next update of the drag puts it on the new one.
        dropHighlight.removeFromSuperview()
        pathControl.pathItems = crumbs.titles.enumerated().map { index, title in
            let item = NSPathControlItem()
            if index == crumbs.titles.count - 1 {
                item.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 12, weight: crumbs.isActive ? .semibold : .regular),
                        .foregroundColor: crumbs.isActive ? NSColor.labelColor : .secondaryLabelColor,
                    ])
            } else {
                item.title = title
            }
            return item
        }
        view.needsDisplay = true
    }

    // MARK: - Crumbs

    /// Before anything navigates, and at once, so that no crumb is replaced while a click tracks it.
    private func activate() {
        model.activePane = side
        showCrumbs()
    }

    @objc private func clickedCrumb() {
        let tab = pane.currentTab
        // The last crumb is the current folder.
        guard let clicked = pathControl.clickedPathItem,
            let index = pathControl.pathItems.firstIndex(where: { $0 === clicked }),
            index < tab.location.path.components.count, let folder = folder(ofCrumb: index)
        else { return }
        tab.navigate(to: folder)
    }

    /// The crumbs are the root and then one for each component of the path.
    private func folder(ofCrumb index: Int) -> Location? {
        let location = pane.currentTab.location
        guard index <= location.path.components.count,
            let path = try? VFSPath(components: Array(location.path.components.prefix(index)))
        else { return nil }
        return Location(fileSystem: location.fileSystem, path: path)
    }

    // MARK: - Drops

    /// The crumb under the drag, by its place. None while the field of Go to Folder is open.
    private func crumb(under info: any NSDraggingInfo) -> (target: DropTarget, frame: NSRect)? {
        // The location can have changed before the crumbs have followed.
        showCrumbs()
        let point = pathControl.convert(info.draggingLocation, from: nil)
        guard !pathControl.isHidden, let cell = pathControl.cell as? NSPathCell,
            let component = cell.pathComponentCell(at: point, withFrame: pathControl.bounds, in: pathControl),
            let index = cell.pathComponentCells.firstIndex(where: { $0 === component }),
            let folder = folder(ofCrumb: index)
        else { return nil }
        let target = DropTarget(folder: folder, id: CrumbID(folder: folder)) {
            [model, weak tab = pane.currentTab] in
            if let tab { model.springLoading.navigate(tab, to: folder) }
        }
        return (target, cell.rect(of: component, withFrame: pathControl.bounds, in: pathControl))
    }

    private func dragUpdated(_ info: any NSDraggingInfo) -> NSDragOperation {
        let crumb = crumb(under: info)
        let operation = drops?.update(info, over: crumb?.target) ?? []
        if let crumb, !operation.isEmpty {
            dropHighlight.frame = crumb.frame
            dropHighlight.needsDisplay = true
            pathControl.addSubview(dropHighlight)
        } else {
            dropHighlight.removeFromSuperview()
        }
        return operation
    }

    private func dragExited() {
        dropHighlight.removeFromSuperview()
        drops?.exited()
    }

    private func drop(_ info: any NSDraggingInfo) -> Bool {
        let target = crumb(under: info)?.target
        dropHighlight.removeFromSuperview()
        return drops?.perform(info, on: target) ?? false
    }

    private func dragEnded() {
        dropHighlight.removeFromSuperview()
        drops?.ended()
    }

    // MARK: - Go to Folder

    func beginGoToFolder() {
        loadViewIfNeeded()
        activate()
        if edit == nil {
            let new = Edit(pane.currentTab)
            edit = new
            field.stringValue = new.text
            field.isHidden = false
            pathControl.isHidden = true
            showBadge()
        }
        field.selectText(nil)
    }

    private func isCurrent(_ edit: Edit) -> Bool {
        pane.currentTab === edit.tab && edit.tab.visit == edit.visit
    }

    private func submit() {
        guard let edit, resolving == nil else { return }
        let text = field.stringValue
        // The text of a name that is not UTF-8 would lead elsewhere.
        guard text != edit.text else { return endEditing() }
        resolving = Task { [weak self, resolve] in
            let path = try? await resolve(text)
            self?.resolved(path, for: edit)
        }
    }

    /// `path` is nil when `resolve` has thrown.
    private func resolved(_ path: VFSPath?, for asked: Edit) {
        guard edit === asked, isCurrent(asked) else { return }
        resolving = nil
        guard let path else { return beep() }
        closeField()
        asked.tab.navigate(to: Location(fileSystem: asked.tab.location.fileSystem, path: path))
        onEndEditing?()
    }

    private func endEditing() {
        closeField()
        onEndEditing?()
    }

    private func closeField() {
        edit = nil
        resolving?.cancel()
        resolving = nil
        field.abortEditing()
        field.isHidden = true
        pathControl.isHidden = false
        showBadge()
    }
}

extension PathBarViewController: NSTextFieldDelegate {
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline): submit()
        case #selector(NSResponder.cancelOperation): endEditing()
        // There is no completion of paths.
        case #selector(NSStandardKeyBindingResponding.complete): break
        default: return false
        }
        return true
    }
}

/// With the accent rule along its top edge.
private final class PathBarView: OpaqueBarView {
    var showsRule: () -> Bool = { false }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if showsRule() {
            NSColor.controlAccentColor.setFill()
            NSRect(x: 0, y: bounds.maxY - 2, width: bounds.width, height: 2).fill()
        }
    }
}

/// Tells of a click before it tracks it, also of one beside the crumbs. Drags are for its owner: what `NSPathControl` does
/// with them, which is to take the dropped file as its path, never runs.
final class PathControl: NSPathControl {
    var onMouseDown: (() -> Void)?
    var onDragUpdate: ((any NSDraggingInfo) -> NSDragOperation)?
    var onDragExit: (() -> Void)?
    var onDrop: ((any NSDraggingInfo) -> Bool)?
    var onDragEnd: (() -> Void)?

    override func draggingEntered(_ info: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(info) }

    override func draggingUpdated(_ info: any NSDraggingInfo) -> NSDragOperation { onDragUpdate?(info) ?? [] }

    override func draggingExited(_ info: (any NSDraggingInfo)?) { onDragExit?() }

    override func prepareForDragOperation(_ info: any NSDraggingInfo) -> Bool { true }

    override func performDragOperation(_ info: any NSDraggingInfo) -> Bool { onDrop?(info) ?? false }

    override func concludeDragOperation(_ info: (any NSDraggingInfo)?) {}

    override func draggingEnded(_ info: any NSDraggingInfo) { onDragEnd?() }

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
}
