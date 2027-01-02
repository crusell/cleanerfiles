import AppKit

/// The question before a text of more than one line goes to a terminal, where each line can run as a command.
@MainActor enum PastePrompt {
    static func makeAlert(for text: String) -> NSAlert {
        let alert = NSAlert()
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        alert.messageText = String(localized: "terminal.paste.title \(lines)", bundle: .module)
        alert.informativeText = String(localized: "terminal.paste.text", bundle: .module)
        alert.addButton(withTitle: String(localized: "terminal.paste.confirm", bundle: .module))
        alert.addButton(withTitle: String(localized: "terminal.paste.cancel", bundle: .module))
        return alert
    }

    static func ask(_ text: String, in window: NSWindow, paste: @escaping @MainActor () -> Void) {
        makeAlert(for: text).beginSheetModal(for: window) { if $0 == .alertFirstButtonReturn { paste() } }
    }
}
