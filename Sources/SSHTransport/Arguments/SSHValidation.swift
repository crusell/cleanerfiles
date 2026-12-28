import VFS

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Checks and quoting for everything that reaches `ssh` from a connection. Each check looks at Unicode scalars,
/// because `ssh` does not know a `Character`: "\r\n" is one, and so is a quotation mark with a combining accent, which
/// is not equal to a quotation mark.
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

    static func isHost(_ value: String) -> Bool {
        isWord(value, ofLettersDigitsAnd: "._-") || isIPv6(value)
    }

    private static func isIPv6(_ value: String) -> Bool {
        // The allow-list keeps out a zone, and a NUL that would hide the rest from inet_pton.
        var address = in6_addr()
        return consists(value, ofLettersDigitsAnd: ":.") && inet_pton(AF_INET6, value, &address) == 1
    }

    static func isPort(_ value: Int) -> Bool {
        (1...65535).contains(value)
    }

    static func isUser(_ value: String) -> Bool {
        !value.isEmpty && !looksLikeOption(value) && value.unicodeScalars.last != "\\"
            && !value.unicodeScalars.contains { scalar in
                isControl(scalar) || scalar.properties.isWhitespace
                    || "%'\"`$;&<>|(){}=".unicodeScalars.contains(scalar)
            }
    }

    /// `[user@]host[:port]`, one hop. The user is an allow-list because `ssh` puts it into a shell command.
    static func isJumpHost(_ value: String) -> Bool {
        // To ssh, `-J none` means no jump host at all.
        guard value.lowercased() != "none" else { return false }
        var address = value[...]
        if let at = value.lastIndex(of: "@") {
            guard isWord(String(value[..<at]), ofLettersDigitsAnd: "._+@-") else { return false }
            address = value[value.index(after: at)...]
        }
        let host: Substring
        let rest: Substring
        if address.hasPrefix("[") {
            guard let end = address.firstIndex(of: "]") else { return false }
            host = address[address.index(after: address.startIndex)..<end]
            rest = address[address.index(after: end)...]
            guard isIPv6(String(host)) else { return false }
        } else {
            let end = address.firstIndex(of: ":") ?? address.endIndex
            host = address[..<end]
            rest = address[end...]
            guard isWord(String(host), ofLettersDigitsAnd: "._-") else { return false }
        }
        if rest.isEmpty { return true }
        let port = rest.dropFirst()
        guard rest.hasPrefix(":"), port.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
            let number = Int(port)
        else {
            return false
        }
        return isPort(number)
    }

    /// Absolute, on one line, and without `${`, which `ssh` replaces with an environment variable.
    static func isFilePath(_ value: String) -> Bool {
        let scalars = value.unicodeScalars
        return scalars.first == "/" && !scalars.contains(where: isControl)
            && !zip(scalars, scalars.dropFirst()).contains { $0 == "$" && $1 == "{" }
    }

    private static func isControl(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.generalCategory == .control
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
