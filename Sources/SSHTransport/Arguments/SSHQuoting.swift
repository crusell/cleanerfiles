import VFS

/// The quoting of paths. It looks at Unicode scalars, because `ssh` does not know a `Character`: a quotation mark with a
/// combining accent is one, and is not equal to a quotation mark.
enum SSHQuoting {
    /// A checked path as the value of an option, in the configuration file and after `-o` alike.
    static func optionValue(path: String) -> String {
        quoted(escaping("%", in: path, with: "%"))
    }

    /// A checked path as the argument of `Include`, which is a glob pattern.
    static func includeValue(path: String) -> String {
        quoted(escaping("\\*?[]", in: escaping("%", in: path, with: "%"), with: "\\"))
    }

    private static func quoted(_ value: String) -> String {
        if value[...].isWord(allowing: "/._+@%-") { return value }
        return "\"" + escaping("\\\"", in: value, with: "\\") + "\""
    }

    /// Puts `escape` before each of the `special` scalars.
    static func escaping(_ special: String, in value: String, with escape: Unicode.Scalar) -> String {
        var result = String.UnicodeScalarView()
        for scalar in value.unicodeScalars {
            if special.unicodeScalars.contains(scalar) { result.append(escape) }
            result.append(scalar)
        }
        return String(result)
    }
}
