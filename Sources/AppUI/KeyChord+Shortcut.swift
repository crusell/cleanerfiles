import AppCore
import AppKit
import SwiftUI

extension KeyboardShortcut {
    init(_ chord: KeyChord) {
        var modifiers = EventModifiers()
        if chord.modifiers.contains(.control) { modifiers.insert(.control) }
        if chord.modifiers.contains(.option) { modifiers.insert(.option) }
        if chord.modifiers.contains(.shift) { modifiers.insert(.shift) }
        if chord.modifiers.contains(.command) { modifiers.insert(.command) }
        self.init(KeyEquivalent(chord.key), modifiers: modifiers)
    }
}

extension KeyChord {
    /// As the menus write it, for example "⌃⌘P".
    var symbols: String {
        let signs: [(Modifiers, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return signs.filter { modifiers.contains($0.0) }.map(\.1).joined() + key.symbol
    }
}

extension KeyChord.Key {
    fileprivate var symbol: String {
        switch self {
        case .character(let character): character.uppercased()
        case .up: "↑"
        case .down: "↓"
        case .left: "←"
        case .right: "→"
        case .tab: "⇥"
        case .return: "↩"
        case .delete: "⌫"
        case .space: String(localized: "key.space", bundle: .module)
        case .escape: String(localized: "key.escape", bundle: .module)
        case .insert: String(localized: "key.insert", bundle: .module)
        case .function(let number): "F\(number)"
        }
    }
}

extension KeyEquivalent {
    fileprivate init(_ key: KeyChord.Key) {
        self =
            switch key {
            case .character(let character): KeyEquivalent(character)
            case .up: .upArrow
            case .down: .downArrow
            case .left: .leftArrow
            case .right: .rightArrow
            case .tab: .tab
            case .space: .space
            case .return: .return
            case .delete: .delete
            case .escape: .escape
            case .insert: Self.function(NSInsertFunctionKey)
            case .function(let number): Self.function(NSF1FunctionKey + number - 1)
            }
    }

    /// AppKit gives keys that type nothing a character of the private use area.
    private static func function(_ code: Int) -> KeyEquivalent {
        KeyEquivalent(Character(UnicodeScalar(UInt16(code))!))
    }
}
