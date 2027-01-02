/// What the shell has of the line being typed, as far as the keys and its reports tell. It decides whether a prompt that
/// the shell draws is a new one, or the same again under a half-typed line.
struct TypedLine {
    private enum Line { case empty, typed, ended }

    /// Since the last Return.
    private var line = Line.empty
    /// Return was typed, and the shell has not said that a command runs. It can have asked for more of the command.
    private var isEntered = false
    private var reportsCommands = false

    var isEmpty: Bool { line != .typed && !isEntered }

    /// Keys, or a paste that the shell takes for keys.
    mutating func type(_ bytes: ArraySlice<UInt8>) {
        if let key = Self.controlKey(bytes) { return type(key) }
        for byte in bytes { type(byte) }
    }

    private mutating func type(_ key: UInt8) {
        switch key {
        // ^C drops the line.
        case 0x03: (line, isEntered) = (.ended, false)
        // ^D in a line lists what it could become, in zsh and tcsh.
        case 0x04 where line != .typed: line = .ended
        case 0x0A, 0x0D:
            // A shell that reports nothing but its prompts leaves only Return to go by.
            if line == .typed, reportsCommands { isEntered = true }
            line = .ended
        default: line = .typed
        }
    }

    mutating func commandStarts() {
        reportsCommands = true
        isEntered = false
    }

    /// ^C or ^D as the keyboard protocol of Kitty sends it: `ESC [ 99 ; 5 u`. The key can have a second and a third code,
    /// the last that of the same key on a US keyboard.
    private static func controlKey(_ bytes: ArraySlice<UInt8>) -> UInt8? {
        guard bytes.starts(with: [0x1B, 0x5B]), bytes.last == UInt8(ascii: "u") else { return nil }
        let fields = bytes.dropFirst(2).dropLast().split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
            .map { $0.split(separator: UInt8(ascii: ":")).map { Int(String(decoding: $0, as: UTF8.self)) } }
        // One more than the sum: Control is 4, caps lock 64 and num lock 128.
        guard fields.count >= 2, let modifiers = fields[1].first ?? nil, (modifiers - 1) & 0x3F == 4 else { return nil }
        if fields[0].contains(99) { return 0x03 }
        return fields[0].contains(100) ? 0x04 : nil
    }
}
