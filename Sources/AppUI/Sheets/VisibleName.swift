/// How a file name or a path is shown in a sheet (security.md section 4.2): nothing in it can hide, break or reorder
/// what is around it.
enum VisibleName {
    /// Control characters and the bidirectional controls become `\u{XX}`, as do the two separators that break a line.
    static func escaped(_ name: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            if isHidden(scalar) {
                let hex = String(scalar.value, radix: 16, uppercase: true)
                result.append(contentsOf: "\\u{\(hex.count < 2 ? "0" : "")\(hex)}".unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    /// For a name inside a sentence: a right-to-left name then does not reorder the words around it.
    static func isolated(_ name: String) -> String {
        "\u{2068}\(escaped(name))\u{2069}"
    }

    private static func isHidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x2028...0x202E, 0x2066...0x2069: true
        default: scalar.properties.generalCategory == .control
        }
    }
}
