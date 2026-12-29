import AppCore
import AppKit

/// One column: the table of a folder, the state of its listing where rows are missing, and the divider after it.
@MainActor
final class ColumnView: NSView {
    let folder: FolderColumn
    let list: ListViewController
    var onResize: (() -> Void)?
    /// What went wrong, below the rows if there are any. Hidden otherwise.
    let message = NSTextField(wrappingLabelWithString: "")
    let spinner = NSProgressIndicator()
    let divider = ColumnDivider()
    private var waitingForSpinner: Task<Void, Never>?

    init(_ folder: FolderColumn, list: ListViewController) {
        self.folder = folder
        self.list = list
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.font = .preferredFont(forTextStyle: .callout)
        message.isHidden = true
        message.setAccessibilityIdentifier("pane.column.state")
        for view in [list.view, message, spinner, divider] { addSubview(view) }
        divider.onDrag = { [weak self] in self?.resize(to: $0) }
        showState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    isolated deinit { waitingForSpinner?.cancel() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        divider.frame = NSRect(
            x: bounds.width - ColumnDivider.width, y: 0, width: ColumnDivider.width, height: bounds.height)
        let width = max(0, bounds.width - 24)
        let height = message.sizeThatFits(NSSize(width: width, height: .greatestFiniteMagnitude)).height
        let isBelowRows = !message.isHidden && !folder.listing.rows.order.isEmpty
        let listHeight = isBelowRows ? max(0, bounds.height - height - 16) : bounds.height
        list.view.frame = NSRect(x: 0, y: 0, width: bounds.width - 1, height: listHeight)
        message.frame = NSRect(x: 12, y: isBelowRows ? listHeight + 8 : 16, width: width, height: height)
        spinner.sizeToFit()
        spinner.setFrameOrigin(NSPoint(x: (bounds.width - spinner.frame.width) / 2, y: 16))
    }

    /// Rows that were read before an error stay.
    func showState() {
        let state = folder.listing.state
        needsLayout = true
        switch state {
        case .idle, .loading:
            message.isHidden = true
            startSpinner()
        case .partial, .loaded:
            message.isHidden = true
            stopSpinner()
        case .error, .disconnected:
            stopSpinner()
            message.isHidden = false
            let condition = PaneCondition(listing: state, fileSystem: folder.location.fileSystem)
            message.stringValue = statusText(PaneSummary(state: condition.paneState))
        }
    }

    private func startSpinner() {
        guard waitingForSpinner == nil else { return }
        waitingForSpinner = Task { [weak self] in
            try? await Task.sleep(for: PaneViewController.loadingDelay)
            if !Task.isCancelled { self?.spinner.startAnimation(nil) }
        }
    }

    private func stopSpinner() {
        waitingForSpinner?.cancel()
        waitingForSpinner = nil
        spinner.stopAnimation(nil)
    }

    private func resize(to width: CGFloat) {
        folder.width = max(ColumnDivider.narrowest, width)
        onResize?()
    }
}

/// The line between two columns, with room on it for the mouse.
@MainActor
final class ColumnDivider: NSView {
    static let width: CGFloat = 6
    static let narrowest = 100.0

    /// Gets the width that the column should have.
    var onDrag: ((CGFloat) -> Void)?
    /// From the mouse to the end of the column.
    private var offset: CGFloat = 0

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .columnResize)
    }

    override func mouseDown(with event: NSEvent) {
        offset = (superview?.bounds.width ?? 0) - position(of: event)
    }

    override func mouseDragged(with event: NSEvent) {
        onDrag?(position(of: event) + offset)
    }

    /// In the column.
    private func position(of event: NSEvent) -> CGFloat {
        superview?.convert(event.locationInWindow, from: nil).x ?? 0
    }
}
