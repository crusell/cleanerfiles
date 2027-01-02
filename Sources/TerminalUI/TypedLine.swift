/// What the shell has of the line being typed, as far as the keys and its reports tell. It decides whether a prompt that
/// the shell draws is a new one, or the same again under a half-typed line.
struct TypedLine {
    private enum Line { case empty, typed, ended }

    /// Since the last Return.
    private var line = Line.empty
    /// Return was typed in a line, and the shell has not said that a command runs. It can have asked for more of it.
    private var isEntered = false
    private var isRunning = false
    private var reportsCommands = false

    /// Keys as they are sent.
    mutating func type(_ keys: ArraySlice<UInt8>) {
        if let key = Self.key(keys) { return type(key) }
        for byte in keys { type(byte) }
    }

    /// A paste that the shell takes for keys. SwiftTerm leaves no control character in it but the ends of lines.
    mutating func paste(_ text: String) {
        for byte in text.utf8 { type(byte == 0x0A || byte == 0x0D ? byte : 0) }
    }

    private mutating func type(_ key: UInt8) {
        switch key {
        // ^C drops the line.
        case 0x03: (line, isEntered) = (.ended, false)
        // ^D in a line lists what it could become, in zsh and tcsh.
        case 0x04 where line != .typed: line = .ended
        case 0x0A, 0x0D:
            if isRunning {
                // For the program.
            } else if line == .typed {
                isEntered = true
            } else if isEntered {
                // The line before ran nothing that the shell reports: a comment, or it was empty after all.
                (isEntered, reportsCommands) = (false, false)
            }
            line = .ended
        default: line = .typed
        }
    }

    /// Returns whether the shell shows an empty prompt.
    mutating func read(_ mark: PromptReader.Mark) -> Bool {
        switch mark {
        case .commandStart:
            // Without a Return that we know, some other key entered the line.
            if !isEntered { line = .empty }
            (isEntered, isRunning, reportsCommands) = (false, true, true)
            return false
        case .commandEnd:
            isRunning = false
            return false
        case .prompt:
            isRunning = false
            // A shell that reports nothing but its prompts leaves only Return to go by.
            if !reportsCommands { isEntered = false }
            return line != .typed && !isEntered
        }
    }

    /// A key that ends a line, in the other ways in which it can be sent: `ESC [ 99 ; 5 u` is ^C in the keyboard protocol
    /// of Kitty, and `ESC O M` is Enter on the keypad. The key can have a second and a third code, the last that of the
    /// same key on a US keyboard.
    private static func key(_ bytes: ArraySlice<UInt8>) -> UInt8? {
        if bytes.elementsEqual([0x1B, 0x4F, 0x4D]) { return 0x0D }
        guard bytes.starts(with: [0x1B, 0x5B]), bytes.last == UInt8(ascii: "u") else { return nil }
        let fields = bytes.dropFirst(2).dropLast().split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            .map { $0.split(separator: UInt8(ascii: ":")).map { Int(String(decoding: $0, as: UTF8.self)) } }
        guard let codes = fields.first else { return nil }
        // One more than the sum: Control is 4, caps lock 64 and num lock 128.
        let modifiers = fields.count > 1 ? (fields[1].first ?? nil) ?? 1 : 1
        switch (modifiers - 1) & 0x3F {
        case 0 where codes.contains(13) || codes.contains(57414): return 0x0D
        case 4 where codes.contains(99): return 0x03
        case 4 where codes.contains(100): return 0x04
        default: return nil
        }
    }
}
