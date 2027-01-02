/// A key with its modifiers. As text, for example `ctrl+cmd+p`, it is stored in the user's settings (ui.md section 3.3).
public struct KeyChord: Hashable, Sendable {
    public struct Modifiers: OptionSet, Hashable, Sendable {
        public let rawValue: Int

        public init(rawValue: Int) {
            self.rawValue = rawValue
        }

        public static let control = Modifiers(rawValue: 1)
        public static let option = Modifiers(rawValue: 2)
        public static let shift = Modifiers(rawValue: 4)
        public static let command = Modifiers(rawValue: 8)
    }

    public enum Key: Hashable, Sendable, ExpressibleByExtendedGraphemeClusterLiteral {
        /// In lower case. Which keys type it depends on the keyboard layout.
        case character(Character)
        case up, down, left, right, tab, space, `return`, delete, escape, insert
        case function(Int)

        public init(extendedGraphemeClusterLiteral character: Character) {
            self = .character(character)
        }
    }

    public var modifiers: Modifiers
    public var key: Key

    public init(_ modifiers: Modifiers, _ key: Key) {
        self.modifiers = modifiers
        self.key = key
    }

    /// macOS uses these itself, so the user cannot record them (ui.md section 3.3).
    public var isReservedBySystem: Bool { Self.reserved.contains(self) }

    private static let reserved: Set<KeyChord> = [
        KeyChord(.control, .up), KeyChord(.control, .down), KeyChord(.control, .space),
        KeyChord([.control, .command], "d"), KeyChord([.option, .command], "m"),
        KeyChord(.control, .function(6)), KeyChord([.control, .shift], .function(6)),
        KeyChord(.command, .tab), KeyChord(.command, .space),
        KeyChord(.command, "q"), KeyChord(.command, "h"),
        // Items that macOS puts into the menus: Show Toolbar, Enter Full Screen, Emoji & Symbols, Close All and Paste and
        // Match Style.
        KeyChord([.option, .command], "t"), KeyChord([.control, .command], "f"),
        KeyChord([.control, .command], .space), KeyChord([.option, .command], "w"),
        KeyChord([.option, .shift, .command], "v"),
        // The menu Help, on a US and a Swedish layout.
        KeyChord([.shift, .command], "/"), KeyChord([.shift, .command], "+"),
    ]
}

extension KeyChord: LosslessStringConvertible {
    private static let modifierNames: [(name: String, modifier: Modifiers)] = [
        ("ctrl", .control), ("opt", .option), ("shift", .shift), ("cmd", .command),
    ]
    private static let keyNames: [(name: String, key: Key)] = [
        ("up", .up), ("down", .down), ("left", .left), ("right", .right), ("tab", .tab), ("space", .space),
        ("return", .return), ("delete", .delete), ("escape", .escape), ("insert", .insert),
        ("plus", .character("+")),  // + separates
    ]

    /// Modifiers in any order, then the key. nil for anything else.
    public init?(_ description: String) {
        var parts = description.lowercased().split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.popLast(), let key = Self.key(last) else { return nil }
        var modifiers = Modifiers()
        for part in parts {
            guard let modifier = Self.modifierNames.first(where: { $0.name == part })?.modifier,
                modifiers.insert(modifier).inserted
            else { return nil }
        }
        self.init(modifiers, key)
    }

    private static func key(_ text: String) -> Key? {
        if let named = keyNames.first(where: { $0.name == text }) { return named.key }
        if text.count == 1, let character = text.first {
            let isPrintable = character.isLetter || character.isNumber || character.isPunctuation || character.isSymbol
            return isPrintable ? .character(character) : nil
        }
        // F35 is the last that AppKit knows.
        guard text.hasPrefix("f"), let number = Int(text.dropFirst()), (1...35).contains(number) else { return nil }
        return .function(number)
    }

    public var description: String {
        let modifiers = Self.modifierNames.filter { self.modifiers.contains($0.modifier) }.map(\.name)
        return (modifiers + [keyName]).joined(separator: "+")
    }

    private var keyName: String {
        if let named = Self.keyNames.first(where: { $0.key == key }) { return named.name }
        switch key {
        case .character(let character): return String(character)
        case .function(let number): return "f\(number)"
        default: preconditionFailure("Every other key has a name")
        }
    }
}
