import AppKit

/// The search field of the toolbar and of Filter in Pane (ui.md section 3.4).
@MainActor
public final class SearchField: NSSearchField {
    /// Every change by the user, the clear button included.
    public var onText: ((String) -> Void)?
    /// Return.
    public var onSubmit: (() -> Void)?
    /// Esc.
    public var onCancel: (() -> Void)?
    /// ↓
    public var onMoveDown: (() -> Void)?

    /// What `onText` or `show` has had last.
    private var lastText = ""

    public init(placeholder: String, identifier: String) {
        super.init(frame: .zero)
        placeholderString = placeholder
        self.identifier = NSUserInterfaceItemIdentifier(identifier)
        setAccessibilityIdentifier(identifier)
        setAccessibilityLabel(placeholder)
        // Whoever searches decides how long to wait.
        sendsSearchStringImmediately = true
        sendsWholeSearchString = false
        delegate = self
        // The clear button sends the action and does not report a change of the text.
        target = self
        action = #selector(report)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Shows a text that was not typed here. Does not call `onText` and does not disturb an edit in progress with the
    /// same text.
    public func show(_ text: String) {
        lastText = text
        if stringValue != text {
            stringValue = text
        }
    }

    /// The action and the delegate both report a change, so only a new text goes on.
    @objc private func report() {
        guard stringValue != lastText else { return }
        lastText = stringValue
        onText?(stringValue)
    }
}

extension SearchField: NSSearchFieldDelegate {
    public func controlTextDidChange(_ notification: Notification) {
        report()
    }

    /// A key without a handler does what it does in any search field. During composition it belongs to the input method.
    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        let handler =
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): onSubmit
            case #selector(NSResponder.cancelOperation(_:)): onCancel
            case #selector(NSResponder.moveDown(_:)): onMoveDown
            default: (() -> Void)?.none
            }
        handler?()
        return handler != nil
    }
}
