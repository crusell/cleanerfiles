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
