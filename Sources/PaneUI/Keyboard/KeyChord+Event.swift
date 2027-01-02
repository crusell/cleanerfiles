import AppCore
import AppKit

extension KeyChord {
    @MainActor private static let specialKeys: [NSEvent.SpecialKey: Key] = [
        .upArrow: .up, .downArrow: .down, .leftArrow: .left, .rightArrow: .right,
        .tab: .tab, .backTab: .tab,  // what ⇧⇥ types
        .carriageReturn: .return, .enter: .return, .delete: .delete, .insert: .insert, .help: .insert,
    ]

    /// The chord of a key press. nil for a key that types nothing by itself, such as a dead key.
    @MainActor public init?(_ event: NSEvent) {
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
            self.init(modifiers, .character(Self.latin(event, typing: character) ?? character))
        case nil: return nil
        }
    }

    /// On a layout such as the Russian or the Greek one, a key types a Latin character with ⌘, which is what the menus
    /// compare with. nil on other layouts, and without ⌘ and ⌃.
    @MainActor private static func latin(_ event: NSEvent, typing character: Character) -> Character? {
        guard !event.modifierFlags.isDisjoint(with: [.command, .control]),
            let latin = event.characters(byApplyingModifiers: .command)?.lowercased().first, latin.isASCII,
            !character.isASCII || event.characters(byApplyingModifiers: [])?.lowercased().first != latin
        else { return nil }
        return latin
    }

    /// The chord that is recorded for a key press. Of ⇧ and a sign it has the sign without ⇧, as the menus do, and `typed`
    /// is then the sign that the two type: ⇧⌘= and ⌘+ on a US keyboard.
    @MainActor package static func recorded(_ event: NSEvent) -> (chord: KeyChord, typed: KeyChord?)? {
        guard let typed = KeyChord(event) else { return nil }
        guard typed.modifiers.contains(.shift), case .character(let sign) = typed.key,
            let plain = event.characters(byApplyingModifiers: [])?.lowercased(), plain.count == 1,
            let character = plain.first, character != sign,
            latin(event, typing: event.charactersIgnoringModifiers?.lowercased().first ?? sign) == nil
        else { return (typed, nil) }
        return (
            KeyChord(typed.modifiers, .character(character)),
            KeyChord(typed.modifiers.subtracting(.shift), .character(sign))
        )
    }
}

extension KeyBindingTable {
    /// The command of a key press, whose sign can be recorded with or without ⇧.
    @MainActor public func command(for event: NSEvent) -> Command? {
        KeyChord(event).flatMap(command) ?? KeyChord.recorded(event).flatMap { command(for: $0.chord) }
    }
}
