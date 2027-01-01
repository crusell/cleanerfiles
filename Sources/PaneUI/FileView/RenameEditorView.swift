import AppKit

/// The inline rename editor that lies over the name of a row (ui.md section 2.5, design-spec.md section 8.1). Return
/// and a click elsewhere commit, Esc cancels. Whoever uses it checks the name, and either refuses it with
/// `show(problem:)` or calls `stop()` and removes the view. It goes above the rows, not into a cell, because a reason
/// lies over the rows below.
@MainActor
package final class RenameEditorView: NSView {
    package let field: NSTextField
    /// Return, or the end of editing by a click elsewhere. Never called after onCancel or stop().
    package var onCommit: ((String) -> Void)?
    /// Esc.
    package var onCancel: (() -> Void)?

    private enum State {
        case editing
        /// The name is with `onCommit`; only a refusal goes back to editing.
        case committed
        case ended
    }

    private static let gap: CGFloat = 2
    private static let inset: CGFloat = 4
    private static let symbolWidth: CGFloat = 16
    /// A reason is not squeezed into a narrow name.
    private static let reasonWidth: CGFloat = 220

    private var state = State.ended
    private var isEndingEditing = false
    private let stemLength: Int
    private let reason = NSTextField(wrappingLabelWithString: "")
    private let symbol = NSImageView(
        image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil) ?? NSImage())
    private let box = NSBox()

    package init(name: String, isFolder: Bool, font: NSFont, alignment: NSTextAlignment) {
        field = NSTextField(string: name)
        // A leading dot alone starts no extension.
        let suffix = isFolder ? "" : (name as NSString).pathExtension
        stemLength = name.utf16.count - (suffix.isEmpty ? 0 : suffix.utf16.count + 1)
        super.init(frame: .zero)

        field.font = font
        field.alignment = alignment
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.cell?.allowsUndo = true
        field.delegate = self
        let label = String(localized: "rename.field.label", defaultValue: "Name of “\(name)”", bundle: .module)
        field.setAccessibilityLabel(label)
        // Accessibility clients reach the cell of a text field, not the control.
        field.cell?.setAccessibilityLabel(label)
        addSubview(field)

        box.boxType = .custom
        box.titlePosition = .noTitle
        box.fillColor = .windowBackgroundColor
        box.borderColor = .separatorColor
        box.cornerRadius = 4
        box.contentViewMargins = .zero
        box.isHidden = true
        reason.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        reason.isSelectable = false
        symbol.contentTintColor = .systemOrange
        symbol.setAccessibilityElement(false)
        symbol.frame = NSRect(x: Self.inset, y: Self.inset, width: Self.symbolWidth, height: Self.symbolWidth)
        // The content view of a box is not flipped.
        symbol.autoresizingMask = .minYMargin
        box.contentView?.addSubview(symbol)
        box.contentView?.addSubview(reason)
        addSubview(box)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    package override var isFlipped: Bool { true }

    package override var intrinsicContentSize: NSSize {
        let height = field.intrinsicContentSize.height
        return NSSize(
            width: NSView.noIntrinsicMetric, height: box.isHidden ? height : height + Self.gap + boxSize.height)
    }

    private var boxSize: NSSize {
        let width = max(bounds.width, Self.reasonWidth)
        let textWidth = width - 3 * Self.inset - Self.symbolWidth
        let bounds = NSRect(x: 0, y: 0, width: textWidth, height: .greatestFiniteMagnitude)
        let textHeight = reason.cell?.cellSize(forBounds: bounds).height ?? 0
        return NSSize(width: width, height: max(ceil(textHeight), Self.symbolWidth) + 2 * Self.inset)
    }

    package override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    private func place() {
        let height = field.intrinsicContentSize.height
        field.frame = NSRect(x: 0, y: 0, width: bounds.width, height: height)
        guard !box.isHidden else { return }
        let size = boxSize
        let x = field.alignment == .center ? (bounds.width - size.width) / 2 : 0
        box.frame = NSRect(origin: NSPoint(x: x, y: height + Self.gap), size: size)
        let textX = 2 * Self.inset + Self.symbolWidth
        symbol.frame.origin.y = size.height - Self.inset - Self.symbolWidth
        reason.frame = NSRect(
            x: textX, y: Self.inset, width: size.width - textX - Self.inset, height: size.height - 2 * Self.inset)
    }

    /// Takes the focus and selects the name without its extension; all of it for a folder or a name without one.
    package func beginEditing() {
        state = .editing
        place()
        takeFocus()
        // Also when the field has had the focus already.
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: stemLength)
    }

    /// Shows the reason under the field, keeps the text and takes the focus back; nil removes it.
    package func show(problem: String?) {
        reason.stringValue = problem ?? ""
        box.isHidden = problem == nil
        field.cell?.setAccessibilityHelp(problem)
        fitHeight()
        guard let problem else { return }
        NSAccessibility.post(
            element: NSApplication.shared, notification: .announcementRequested,
            userInfo: [.announcement: problem, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        guard state != .ended else { return }
        state = .editing
        if isEndingEditing {
            // Whoever takes the focus has not finished yet and would take it from us again.
            Task {
                if state == .editing { takeFocus() }
            }
        } else {
            takeFocus()
        }
    }

    /// Before the view is removed: nothing is committed by that.
    package func stop() {
        state = .ended
    }

    /// The top stays where it is.
    private func fitHeight() {
        let height = intrinsicContentSize.height
        if superview?.isFlipped == false {
            setFrameOrigin(NSPoint(x: frame.minX, y: frame.maxY - height))
        }
        setFrameSize(NSSize(width: frame.width, height: height))
    }

    /// Does nothing to a field that has the focus.
    private func takeFocus() {
        guard field.currentEditor() == nil, window?.makeFirstResponder(field) == true else { return }
        field.currentEditor()?.selectedRange = NSRange(location: 0, length: stemLength)
    }

    private func commit() {
        guard state == .editing else { return }
        state = .committed
        onCommit?(field.stringValue)
    }

    /// AppKit asks the views before the menus, so that ⌘⌫ does not move a file to the Trash while its name is edited.
    package override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let editor = field.currentEditor() as? NSTextView, window?.firstResponder === editor,
            event.modifierFlags.contains(.command)
        else { return super.performKeyEquivalent(with: event) }
        switch event.specialKey {
        case .delete?, .deleteForward?, .leftArrow?, .rightArrow?, .upArrow?, .downArrow?:
            editor.interpretKeyEvents([event])
        default:
            guard event.charactersIgnoringModifiers?.lowercased() == "z" else {
                return super.performKeyEquivalent(with: event)
            }
            if event.modifierFlags.contains(.shift) { redo(nil) } else { undo(nil) }
        }
        return true
    }

    private var textUndo: UndoManager? { field.currentEditor()?.undoManager }

    /// The Edit menu asks the views from here up, and the file view behind this one has an undo of its own.
    @objc func undo(_ sender: Any?) { textUndo?.undo() }
    @objc func redo(_ sender: Any?) { textUndo?.redo() }
}

extension RenameEditorView: NSMenuItemValidation {
    package func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(undo):
            item.title = textUndo?.undoMenuItemTitle ?? item.title
            return textUndo?.canUndo == true
        case #selector(redo):
            item.title = textUndo?.redoMenuItemTitle ?? item.title
            return textUndo?.canRedo == true
        default: return true
        }
    }
}

/// A field in single-line mode turns a typed or pasted line break into a space, so that none gets into a name unseen.
extension RenameEditorView: NSTextFieldDelegate {
    package func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
            // Handled in any case: during composition the key belongs to the input method and ends nothing.
            if !textView.hasMarkedText() { commit() }
        case #selector(NSResponder.cancelOperation(_:)):
            if !textView.hasMarkedText(), state == .editing {
                state = .ended
                onCancel?()
            }
        default:
            return false
        }
        return true
    }

    package func controlTextDidEndEditing(_ notification: Notification) {
        isEndingEditing = true
        commit()
        isEndingEditing = false
    }
}
