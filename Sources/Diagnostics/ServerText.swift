/// Clean-up for text that a server supplied (security.md section 11.2).
public enum ServerText {
    /// Control and bidirectional formatting characters escaped, then cut to at most 512 UTF-8 bytes.
    public static func cleaned(_ text: String) -> String {
        Diagnostics.escaped(text, limit: 512)
    }

    /// The same in full, for a name that the user must be able to read to its end.
    public static func escaped(_ text: String) -> String {
        Diagnostics.escaped(text, limit: .max)
    }
}

/// Replaces each control, line separator and bidirectional formatting scalar by the visible text `\u{XX}`.
/// The result has at most `limit` UTF-8 bytes and never ends inside a scalar or an escape.
func escaped(_ text: String, limit: Int = .max) -> String {
    // Nearly every value is printable ASCII that fits.
    if text.utf8.count <= limit, text.utf8.allSatisfy({ (0x20...0x7E).contains($0) }) { return text }
    var result = String.UnicodeScalarView()
    var length = 0
    for scalar in text.unicodeScalars {
        switch (scalar.properties.generalCategory, scalar.value) {
        case (.control, _), (_, 0x061C), (_, 0x200E...0x200F), (_, 0x2028...0x202E), (_, 0x2066...0x2069):
            let hex = String(scalar.value, radix: 16, uppercase: true)
            let escape = "\\u{\(hex.count < 2 ? "0" : "")\(hex)}"
            length += escape.utf8.count
            guard length <= limit else { return String(result) }
            result.append(contentsOf: escape.unicodeScalars)
        default:
            length += UTF8.width(scalar)
            guard length <= limit else { return String(result) }
            result.append(scalar)
        }
    }
    return String(result)
}
