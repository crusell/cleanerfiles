import AppCore
import AppKit
import Observation
import VFS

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

    private struct Crumbs: Equatable {
        let titles: [String]
        let isActive: Bool
    }

    private let model: WindowModel
    private let side: PaneSide
    private var pane: PaneModel { model.pane(side) }
    private let resolve: @MainActor (String) async throws -> VFSPath

    /// The title of the first crumb.
    var rootName = "/" {
        didSet { showCrumbs() }
    }
    /// Shows the indicator at the trailing edge, and the path and the field end before it.
    var isUnencrypted = false {
        didSet { showIndicator() }
    }
    /// The field has closed while it had the focus.
    var onEndEditing: (() -> Void)?

    let pathControl = PathControl()
    let field = NSTextField()
    let indicator = UnencryptedIndicatorView()
    private var endsAtBar: [NSLayoutConstraint] = []
    private var endsAtIndicator: [NSLayoutConstraint] = []
    /// Replaced by tests.
    var beep: () -> Void = { NSSound.beep() }
    var increasesContrast: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast }
    /// The call of `resolve` that the open field waits for.
    private(set) var resolving: Task<Void, Never>?
    private var edit: Edit?
    private var shown: Crumbs?

    var showsActiveRule: Bool { model.activePane == side && increasesContrast() }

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

        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = self
        field.isHidden = true
        field.setAccessibilityLabel(String(localized: "pane.path.goToFolder", bundle: .module))
        field.setAccessibilityIdentifier("pane.path.field")

        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.heightAnchor.constraint(equalToConstant: 30).isActive = true
        indicator.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(indicator)
        NSLayoutConstraint.activate([
            indicator.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            indicator.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        for control in [pathControl, field] {
            control.translatesAutoresizingMaskIntoConstraints = false
            // A long path must not widen the pane.
            control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            bar.addSubview(control)
            NSLayoutConstraint.activate([
                control.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
                control.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            ])
            endsAtBar.append(control.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8))
            endsAtIndicator.append(control.trailingAnchor.constraint(equalTo: indicator.leadingAnchor, constant: -8))
        }
        view = bar
        showIndicator()
    }

    private func showIndicator() {
        guard isViewLoaded else { return }
        indicator.isHidden = !isUnencrypted
        NSLayoutConstraint.deactivate(isUnencrypted ? endsAtBar : endsAtIndicator)
        NSLayoutConstraint.activate(isUnencrypted ? endsAtIndicator : endsAtBar)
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
    }

    // MARK: - Following the model

    private func observe() {
        withObservationTracking {
            _ = pane.currentTab.location
            _ = pane.currentTab.visit
            _ = model.activePane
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
            isActive: model.activePane == side)
        // Items that have not changed are left in place: a click may be tracking one.
        guard crumbs != shown else { return }
        shown = crumbs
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
        let components = tab.location.path.components
        guard let clicked = pathControl.clickedPathItem,
            let index = pathControl.pathItems.firstIndex(where: { $0 === clicked }), index < components.count,
            let path = try? VFSPath(components: Array(components.prefix(index)))
        else { return }
        tab.navigate(to: Location(fileSystem: tab.location.fileSystem, path: path))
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

/// With the accent rule of Increase Contrast along its top edge.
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

/// Tells of a click before it tracks it, also of one beside the crumbs.
final class PathControl: NSPathControl {
    var onMouseDown: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        onMouseDown?()
        super.mouseDown(with: event)
    }
}
