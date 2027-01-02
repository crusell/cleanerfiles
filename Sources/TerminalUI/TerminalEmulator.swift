import AppCore
import AppKit
import SwiftTerm
import VFS

/// The screen of a session: SwiftTerm over a pty.
@MainActor public final class TerminalEmulator: TerminalHosting {
    let terminal: EmulatorView
    private var program: PseudoTerminal?
    private(set) var size = TerminalSize(columns: 80, rows: 25)
    private let settings: SettingsModel
    private let pasteboard: NSPasteboard
    private let confirmPaste: ConfirmPaste

    private var prompts = PromptReader()
    private var line = TypedLine()
    private var isAtPrompt = false
    /// What was known of it when `onPrompt` last told of the prompt.
    private var promptTakesPaste = false
    public var onPrompt: (@MainActor (Bool) -> Void)?

    /// Asks the user about a text of more than one line, over the window, and calls back if it may be pasted.
    public typealias ConfirmPaste =
        @MainActor (_ text: String, NSWindow, _ paste: @escaping @MainActor () -> Void) -> Void

    public var view: NSView { terminal }
    public var onFocusChange: (@MainActor (Bool) -> Void)? {
        get { terminal.onFocusChange }
        set { terminal.onFocusChange = newValue }
    }

    public init(settings: SettingsModel, pasteboard: NSPasteboard, confirmPaste: @escaping ConfirmPaste) {
        self.settings = settings
        self.pasteboard = pasteboard
        self.confirmPaste = confirmPaste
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
        options.kittyClipboardPolicy = .write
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
        terminal.onPaste = { [weak self] in self?.paste() }
        terminal.onCopy = { [weak self] in self?.copyToClipboard($0) }
        terminal.onReply = { [weak self] in self?.program?.write($0) }
        followSettings()
    }

    /// SwiftTerm keeps what the delegate says about the clipboard.
    private func followSettings() {
        track(for: self) {
            _ = settings.serversWriteClipboard
        } onChange: { emulator in
            Task { [weak emulator] in emulator?.followSettings() }
        }
        terminal.refreshKittyClipboardCapabilities()
    }

    public func run(_ arguments: [[UInt8]], onEnd: @escaping @MainActor (Int32) -> Void) throws(VFSError) {
        program = try PseudoTerminal(
            arguments, size: size, onOutput: { [weak self] in self?.show($0) },
            onEnd: { [weak self] in
                self?.program = nil
                onEnd($0)
            })
    }

    public func end() { program?.hangUp() }

    public func clearScrollback() { terminal.clearScrollback() }

    public func find() {
        let item = NSMenuItem()
        item.tag = NSTextFinder.Action.showFindInterface.rawValue
        terminal.performTextFinderAction(item)
    }

    public func enter(_ line: [UInt8]) -> Bool {
        guard isAtPrompt else { return false }
        // In the C locale the line editor of bash takes a byte from 0x80 up for a key with Meta, but not in a paste.
        let isPaste = takesPaste
        guard isPaste || line.allSatisfy({ $0 < 0x80 }) else { return false }
        terminal.send(isPaste ? Array("\u{1B}[200~".utf8) + line + Array("\u{1B}[201~\r".utf8) : line + [0x0D])
        return true
    }

    /// What the program prints.
    func show(_ output: ArraySlice<UInt8>) {
        terminal.feed(byteArray: output)
        let wasRefusingPaste = isAtPrompt && !promptTakesPaste
        for mark in prompts.read(output) {
            if mark == .commandStart { line.commandStarts() }
            let wasAtPrompt = isAtPrompt
            isAtPrompt = mark == .prompt && line.isEmpty
            if isAtPrompt, !wasAtPrompt {
                promptTakesPaste = takesPaste
                onPrompt?(true)
            }
        }
        // zsh turns it on only when it has drawn the prompt. A line that it could not take before can be entered now.
        if wasRefusingPaste, isAtPrompt, !promptTakesPaste, takesPaste {
            promptTakesPaste = true
            onPrompt?(true)
        }
    }

    private var modes: TerminalInputStateSnapshot? {
        // Without any text.
        terminal.terminalContentSnapshot(region: .rows(0..<0))?.inputState
    }

    private var takesPaste: Bool { modes?.bracketedPasteMode == true }

    private func hasTyped(_ bytes: ArraySlice<UInt8>) {
        // In the alternate screen it is for `less`, `vim` and the like.
        guard modes?.isAlternateBuffer != true else { return }
        line.type(bytes)
        isAtPrompt = false
        onPrompt?(false)
    }

    // MARK: - The clipboard

    private func paste() {
        guard program != nil, let text = pasteboard.string(forType: .string), !text.isEmpty else { return }
        let paste: @MainActor () -> Void = { [weak self] in
            guard let self, program != nil else { return }
            // SwiftTerm does not send it as something typed.
            hasTyped(takesPaste ? [0] : Array(text.utf8)[...])
            terminal.pasteText(text)
        }
        // Each of the two ends a line for a shell.
        let hasNewline = text.utf8.contains { $0 == 0x0A || $0 == 0x0D }
        if hasNewline, settings.confirmsTerminalPaste {
            if let window = terminal.window { confirmPaste(text, window, paste) }
        } else {
            paste()
        }
    }

    private func copyToClipboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }
}

/// SwiftTerm's view calls these on the main actor, also when its output comes from another thread.
extension TerminalEmulator: TerminalViewDelegate {
    public func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if !data.isEmpty { hasTyped(data) }
        program?.write(data)
    }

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

    // The server never gets anything from the clipboard, and puts text there only if the user allows it (security.md
    // section 15).
    public func clipboardRead(source: TerminalView) -> Data? { nil }
    public func clipboardCopy(source: TerminalView, content: Data) { _ = writeForServer(content) }

    public func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities {
        settings.serversWriteClipboard ? .standardWrite : []
    }

    public func kittyClipboardRequestPermission(
        source: TerminalView, request: KittyClipboardPermissionRequest
    ) -> KittyClipboardPermissionResult {
        request.direction == .write && settings.serversWriteClipboard ? .allow(rememberPassword: false) : .deny
    }

    /// Only the text. SwiftTerm itself would write the other kinds too, to the general pasteboard.
    public func kittyClipboardWrite(
        source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent
    ) -> KittyClipboardWriteResult {
        let text = content.flattened.first { $0.mimeType.lowercased().hasPrefix("text/plain") }
        return text.map { writeForServer($0.data) } == true ? .success : .denied
    }

    private func writeForServer(_ data: Data) -> Bool {
        guard settings.serversWriteClipboard, !data.isEmpty, let text = String(data: data, encoding: .utf8) else {
            return false
        }
        copyToClipboard(text)
        return true
    }

    public func setTerminalTitle(source: TerminalView, title: String) {}
    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    public func scrolled(source: TerminalView, position: Double) {}
    public func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}

/// SwiftTerm 1.99.6 tells assistive apps nothing, so this does.
final class EmulatorView: TerminalView {
    var onFocusChange: (@MainActor (Bool) -> Void)?
    var onPaste: (@MainActor () -> Void)?
    var onCopy: (@MainActor (String) -> Void)?
    /// What the terminal itself answers a program, and not the user.
    var onReply: (@MainActor (ArraySlice<UInt8>) -> Void)?

    override func paste(_ sender: Any) { onPaste?() }
    override func copy(_ sender: Any) { if let text = getSelection() { onCopy?(text) } }

    override nonisolated func send(source: Terminal, data: ArraySlice<UInt8>) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { onReply?(data) }
        } else {
            DispatchQueue.main.async { [weak self] in self?.onReply?(data) }
        }
    }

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
