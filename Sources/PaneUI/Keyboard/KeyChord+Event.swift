import AppCore
import AppKit

extension KeyChord {
    @MainActor private static let specialKeys: [NSEvent.SpecialKey: Key] = [
        .upArrow: .up, .downArrow: .down, .leftArrow: .left, .rightArrow: .right,
        .tab: .tab, .backTab: .tab,  // what ⇧⇥ types
        .carriageReturn: .return, .enter: .return, .delete: .delete, .insert: .insert, .help: .insert,
    ]

    /// The chord of a key press. nil for a key that types nothing by itself, such as a dead key.
    @MainActor init?(_ event: NSEvent) {
        let flags = event.modifierFlags
        var modifiers = Modifiers()
        if flags.contains(.control) { modifiers.insert(.control) }
        if flags.contains(.option) { modifiers.insert(.option) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.command) { modifiers.insert(.command) }

        if let special = event.specialKey {
            let first = NSEvent.SpecialKey.f1.rawValue
            if let key = Self.specialKeys[special] {
                self.init(modifiers, key)
            } else if (first...NSEvent.SpecialKey.f35.rawValue).contains(special.rawValue) {
                self.init(modifiers, .function(special.rawValue - first + 1))
            } else {
                return nil
            }
            return
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case " ": self.init(modifiers, .space)
        case "\u{1B}": self.init(modifiers, .escape)
        case let text?:
            guard text.count == 1, let character = text.first else { return nil }
            self.init(modifiers, .character(character))
        case nil: return nil
        }
    }

    /// The chord that is recorded for a key press. Of ⇧ and a sign it has the sign without ⇧, as the menus do, and `typed`
    /// is then the sign that the two type: ⇧⌘= and ⌘+ on a US keyboard.
    @MainActor package static func recorded(_ event: NSEvent) -> (chord: KeyChord, typed: KeyChord?)? {
        guard let typed = KeyChord(event) else { return nil }
        guard typed.modifiers.contains(.shift), case .character(let sign) = typed.key,
            let plain = event.characters(byApplyingModifiers: [])?.lowercased(), plain.count == 1,
            let character = plain.first, character != sign
        else { return (typed, nil) }
        return (
            KeyChord(typed.modifiers, .character(character)),
            KeyChord(typed.modifiers.subtracting(.shift), .character(sign))
        )
    }
}
