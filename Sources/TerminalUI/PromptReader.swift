/// Finds in the output of a shell where it reports its prompts: OSC 133, as in `ESC ] 133 ; A BEL`.
struct PromptReader {
    enum Mark { case prompt, commandStart, commandEnd }

    private enum State { case text, escape, command }

    private var state = State.text
    private var command: [UInt8] = []
    /// What follows is of no interest: fish adds the whole command to its `C`.
    private static let limit = 256

    mutating func read(_ bytes: ArraySlice<UInt8>) -> [Mark] {
        var marks: [Mark] = []
        var rest = bytes
        while let byte = rest.popFirst() {
            switch (state, byte) {
            case (.text, 0x1B): state = .escape
            case (.text, _):
                guard let next = rest.firstIndex(of: 0x1B) else { return marks }
                rest = rest[next...]
            case (.escape, UInt8(ascii: "]")):
                state = .command
                command = []
            case (.escape, _): state = byte == 0x1B ? .escape : .text
            case (.command, 0x07), (.command, 0x1B):
                // ESC begins the other end, `ESC \`.
                if let mark = Self.mark(of: command) { marks.append(mark) }
                state = byte == 0x1B ? .escape : .text
            case (.command, 0x18), (.command, 0x1A): state = .text
            case (.command, _): if command.count < Self.limit { command.append(byte) }
            }
        }
        return marks
    }

    private static func mark(of command: [UInt8]) -> Mark? {
        let fields = command.split(separator: UInt8(ascii: ";"), omittingEmptySubsequences: false)
        guard fields.count > 1, fields[0].elementsEqual("133".utf8) else { return nil }
        switch fields[1] {
        case [UInt8(ascii: "A")]:
            // `k` names the kind, if it is not the first prompt of a command.
            let isFirst = fields.dropFirst(2).allSatisfy { !$0.starts(with: "k=".utf8) || $0.elementsEqual("k=i".utf8) }
            return isFirst ? .prompt : nil
        case [UInt8(ascii: "C")]: return .commandStart
        case [UInt8(ascii: "D")]: return .commandEnd
        default: return nil
        }
    }
}
