import Foundation
import VFS

/// Text for a command that is not fixed. It can only get into a `ShellScript` quoted.
struct ShellOperand {
    let bytes: [UInt8]
    /// What an error shows.
    let name: String

    private init(bytes: [UInt8], name: String) {
        self.bytes = bytes
        self.name = name
    }

    /// Always absolute, so it never begins with a dash. With `asFolder` it ends with a slash, so that `ls` follows a
    /// link.
    init(_ path: VFSPath, asFolder: Bool = false) throws {
        for name in path.components { try Self.check(name.raw, name: name.display) }
        var bytes = path.components.flatMap { [UInt8(ascii: "/")] + $0.raw }
        if asFolder || bytes.isEmpty { bytes.append(UInt8(ascii: "/")) }
        self.init(bytes: bytes, name: path.components.last?.display ?? "/")
    }

    init(linkTarget target: String) throws {
        guard !target.isEmpty else { throw VFSError.nameInvalid(target) }
        try Self.check(target.utf8, name: target)
        self.init(bytes: Array(target.utf8), name: target)
    }

    /// A number or a constant.
    init(own text: String) {
        self.init(bytes: Array(text.utf8), name: text)
    }

    /// The bytes 0x80 to 0x9F are not refused: they are no control characters to a shell, and most letters outside
    /// ASCII have them in UTF-8.
    private static func check(_ bytes: some Sequence<UInt8>, name: String) throws {
        if bytes.contains(where: { $0 < 0x20 || $0 == 0x7F }) { throw VFSError.nameInvalid(name) }
    }
}

/// What the `sh` on the server reads: a literal in which only operands and other scripts can be interpolated. An
/// operand is quoted on its way in, and the literal parts are `StaticString`, so a path that is not quoted does not
/// compile.
struct ShellScript: ExpressibleByStringInterpolation {
    let bytes: [UInt8]
    /// The longest operand, to blame if the command gets too long.
    fileprivate let longest: (length: Int, name: String)
    var longestName: String { longest.name }

    init(stringLiteral text: StaticString) {
        var interpolation = StringInterpolation(literalCapacity: 0, interpolationCount: 0)
        interpolation.appendLiteral(text)
        self.init(stringInterpolation: interpolation)
    }

    init(stringInterpolation: StringInterpolation) {
        bytes = stringInterpolation.bytes
        longest = stringInterpolation.longest
    }

    struct StringInterpolation: StringInterpolationProtocol {
        fileprivate var bytes: [UInt8] = []
        fileprivate var longest = (length: 0, name: "")

        init(literalCapacity: Int, interpolationCount: Int) {}

        mutating func appendLiteral(_ text: StaticString) {
            text.withUTF8Buffer { bytes.append(contentsOf: $0) }
        }

        mutating func appendInterpolation(_ operand: ShellOperand) {
            bytes.append(contentsOf: innerQuoted(operand.bytes))
            if operand.bytes.count > longest.length { longest = (operand.bytes.count, operand.name) }
        }

        /// For options and guards.
        mutating func appendInterpolation(_ script: ShellScript) {
            bytes.append(contentsOf: script.bytes)
            if script.longest.length > longest.length { longest = script.longest }
        }
    }
}

/// For `sh`: between single quotes only `'` is special.
private func innerQuoted(_ bytes: [UInt8]) -> [UInt8] {
    quoted(bytes) { $0 == UInt8(ascii: "'") }
}

/// For the login shell of the user, which can be fish, where `\` is special between single quotes, or tcsh, where `!`
/// is. With the inner rule here, a hostile name ran a command under fish (spike S12).
func outerQuoted(_ bytes: [UInt8]) -> [UInt8] {
    quoted(bytes) { $0 == UInt8(ascii: "'") || $0 == UInt8(ascii: #"\"#) || $0 == UInt8(ascii: "!") }
}

/// Puts single quotes around `bytes`, and each special byte outside them with a backslash.
private func quoted(_ bytes: [UInt8], isSpecial: (UInt8) -> Bool) -> [UInt8] {
    let quote = UInt8(ascii: "'")
    return [quote] + bytes.flatMap { isSpecial($0) ? [quote, UInt8(ascii: #"\"#), $0, quote] : [$0] } + [quote]
}
