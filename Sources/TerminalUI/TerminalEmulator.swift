import AppCore
import AppKit
import SwiftTerm
import VFS

/// The screen of a session: SwiftTerm over a pty.
@MainActor public final class TerminalEmulator: TerminalHosting {
    let terminal: EmulatorView
    private var program: PseudoTerminal?
    private(set) var size = TerminalSize(columns: 80, rows: 25)

    public var view: NSView { terminal }
    public var onFocusChange: (@MainActor (Bool) -> Void)? {
        get { terminal.onFocusChange }
        set { terminal.onFocusChange = newValue }
    }

    public init() {
        var options = TerminalOptions.default
        (options.cols, options.rows) = (size.columns, size.rows)
        options.scrollback = 10_000
        options.termName = "xterm-256color"
        // No inline images (security.md section 15): Kitty's, those of OSC 1337, and sixels, which have only the limit of
        // what is shown.
        options.kittyGraphics.storageLimitBytesPerScreen = 0
        options.inlineImages.maximumPixelDimension = 0
        options.inlineImages.maximumDisplayDimension = 0
        options.enableSixelReported = false
        options.cursorStyle = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? .steadyBlock : .blinkBlock
        terminal = EmulatorView(
            // Without a frame it has the size of the options, until the panel gives it one.
            frame: .zero,
            font: .monospacedSystemFont(ofSize: 12, weight: .regular), options: options)
        terminal.nativeForegroundColor = .labelColor
        terminal.nativeBackgroundColor = .textBackgroundColor
        // ⌥ types `|` and `@` on many keyboards.
        terminal.optionAsMetaKey = false
        terminal.optionAsMetaKeyForFunctionalKeys = true
        terminal.terminalDelegate = self
    }

    public func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) throws(VFSError) {
        program = try PseudoTerminal(
            arguments, size: size, onOutput: { [terminal] in terminal.feed(byteArray: $0) },
            onEnd: { [weak self] in
                self?.program = nil
                onEnd($0)
            })
    }

    public func end() { program?.hangUp() }

    public func clearScrollback() { terminal.clearScrollback() }
}

/// SwiftTerm's view calls these on the main actor, also when its output comes from another thread.
extension TerminalEmulator: TerminalViewDelegate {
    public func send(source: TerminalView, data: ArraySlice<UInt8>) { program?.write(data) }

    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        size = TerminalSize(columns: newCols, rows: newRows)
        program?.resize(to: size)
    }

    /// Only the web: a path in the output is one on the server, and SwiftTerm would look for it on this Mac.
    public func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        guard let scheme = URL(string: request.link)?.scheme?.lowercased(), ["http", "https"].contains(scheme) else {
            return
        }
        request.openDefault()
    }

    // The server gets nothing from the clipboard and puts nothing there (security.md section 15). SwiftTerm would use the
    // general pasteboard for the Kitty protocol if its capabilities were not empty.
    public func clipboardCopy(source: TerminalView, content: Data) {}
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }

    public func setTerminalTitle(source: TerminalView, title: String) {}
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func scrolled(source: TerminalView, position: Double) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// SwiftTerm 1.99.6 tells assistive apps nothing, so this does.
final class EmulatorView: TerminalView {
    var onFocusChange: (@MainActor (Bool) -> Void)?

    override var hasFocus: Bool {
        get { super.hasFocus }
        set {
            super.hasFocus = newValue
            onFocusChange?(newValue)
        }
    }

    private var text: String { String(decoding: getBufferAsData(), as: UTF8.self) }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }
    override func accessibilityValue() -> Any? { text }
    override func accessibilityNumberOfCharacters() -> Int { text.utf16.count }
    override func accessibilitySelectedText() -> String? { getSelection() }
    override func accessibilityString(for range: NSRange) -> String? {
        let text = text as NSString
        return text.substring(with: NSIntersectionRange(range, NSRange(location: 0, length: text.length)))
    }
}
