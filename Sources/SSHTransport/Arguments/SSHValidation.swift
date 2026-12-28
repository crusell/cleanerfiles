/// The quoting of paths, and the checks for what is not a field of `ConnectionSpec`: `ConnectionSpec.validate()` has
/// the others. Everything here looks at Unicode scalars, because `ssh` does not know a `Character`: "\r\n" is one, and
/// so is a quotation mark with a combining accent, which is not equal to a quotation mark.
enum SSHValidation {
    /// `ssh` would take such a value for an option.
    static func looksLikeOption(_ value: String) -> Bool {
        value.unicodeScalars.first == "-"
    }

    static func consists(_ value: String, ofLettersDigitsAnd others: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9": true
            default: others.unicodeScalars.contains(scalar)
            }
        }
    }

    /// A name made of an allow-list that cannot be taken for an option.
    static func isWord(_ value: String, ofLettersDigitsAnd others: String) -> Bool {
        !value.isEmpty && !looksLikeOption(value) && consists(value, ofLettersDigitsAnd: others)
    }

    /// A checked path as the value of an option, in the configuration file and after `-o` alike.
    static func optionValue(path: String) -> String {
        quoted(escaping("%", in: path, with: "%"))
    }

    /// A checked path as the argument of `Include`, which is a glob pattern.
    static func includeValue(path: String) -> String {
        quoted(escaping("\\*?[]", in: escaping("%", in: path, with: "%"), with: "\\"))
    }

    private static func quoted(_ value: String) -> String {
        if consists(value, ofLettersDigitsAnd: "/._+@%-") { return value }
        return "\"" + escaping("\\\"", in: value, with: "\\") + "\""
    }

    /// Puts `escape` before each of the `special` scalars.
    private static func escaping(_ special: String, in value: String, with escape: Unicode.Scalar) -> String {
        var result = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if special.unicodeScalars.contains(scalar) { result.append(escape) }
            result.append(scalar)
        }
        return String(result)
    }
}
