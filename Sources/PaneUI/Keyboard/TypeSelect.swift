import AppKit

/// The characters typed so far to find a name (ui.md section 2.5). The time is that of the key events, so that a busy
/// main thread does not tear a word apart.
struct TypeSelect {
    /// Without a key for this long, the next one begins a new text.
    private static let pause: TimeInterval = 1

    private var typed = ""
    private var last: TimeInterval = 0

    func isTyping(at time: TimeInterval) -> Bool {
        !typed.isEmpty && time - last < Self.pause
    }

    /// Adds the text of a key press and returns all of it. nil for a key that types no text.
    mutating func add(_ event: NSEvent) -> String? {
        guard event.modifierFlags.isDisjoint(with: [.command, .control]), let text = event.characters, !text.isEmpty,
            // AppKit gives arrow and function keys characters from here.
            text.unicodeScalars.allSatisfy({
                $0.properties.generalCategory != .control && !(0xF700...0xF8FF ~= $0.value)
            })
        else { return nil }
        typed = isTyping(at: event.timestamp) ? typed + text : text
        last = event.timestamp
        return typed
    }
}
