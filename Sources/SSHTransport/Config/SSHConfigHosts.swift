import Foundation

#if canImport(Darwin)
    import Darwin
#else
    import Glibc
#endif

/// Alias discovery for the connection editor (docs/protocols.md section 3.4).
public enum SSHConfigHosts {
    /// Host aliases of <homeDirectory>/.ssh/config and the files it includes. Blocks on file reads, so do not call
    /// it on an actor.
    public static func aliases(homeDirectory: String) -> [String] {
        var discovery = Discovery(homeDirectory: homeDirectory)
        discovery.scan(homeDirectory + "/.ssh/config", depth: 0)
        return discovery.aliases
    }
}

private struct Discovery {
    /// The limit OpenSSH uses for nested `Include`.
    static let maximumDepth = 16

    struct FileID: Hashable {
        let device: UInt64
        let inode: UInt64
    }

    let homeDirectory: String
    var aliases: [String] = []
    /// The smallest depth at which each file was read. Reading again only from a smaller depth ends include loops.
    var readAt: [FileID: Int] = [:]

    mutating func scan(_ path: String, depth: Int) {
        guard depth <= Self.maximumDepth, let contents = contents(of: path, depth: depth) else { return }
        // A `Match` block ends at the next `Host` line of the same file.
        var inMatch = false
        for line in contents.split(separator: UInt8(ascii: "\n")) {
            // Decoding line by line replaces bytes that are not UTF-8 and keeps the rest.
            guard let (keyword, arguments) = Self.parse(String(decoding: line, as: UTF8.self)) else { continue }
            switch keyword {
            case "host":
                inMatch = false
                // Scalars, because a wildcard followed by a combining mark is another character.
                for pattern in arguments
                where !pattern.isEmpty && !pattern.unicodeScalars.contains(where: "*?!".unicodeScalars.contains) {
                    if !aliases.contains(pattern) { aliases.append(pattern) }
                }
            case "match":
                inMatch = true
            case "include" where !inMatch:
                for argument in arguments {
                    for file in matches(argument) {
                        scan(file, depth: depth + 1)
                    }
                }
            default:
                break
            }
        }
    }

    /// The bytes of a regular file that has not yet been read from this depth or a smaller one.
    private mutating func contents(of path: String, depth: Int) -> Data? {
        // O_NONBLOCK: opening a FIFO must not wait for a writer.
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let id = FileID(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(info.st_ino))
        if let earlier = readAt[id], earlier <= depth { return nil }
        readAt[id] = depth
        return try? handle.readToEnd()
    }

    /// The paths that an `Include` argument names, in the sorted order of glob(3).
    private func matches(_ argument: String) -> [String] {
        // Escaped, so that glob(3) does not read the directory's name as a pattern.
        let home = SSHQuoting.escaping("\\*?[", in: homeDirectory, with: "\\")
        let pattern: String
        if argument.hasPrefix("~/") {
            pattern = home + argument.dropFirst()
        } else if argument.hasPrefix("/") {
            pattern = argument
        } else {
            pattern = home + "/.ssh/" + argument
        }
        var found = glob_t()
        defer { globfree(&found) }
        guard glob(pattern, 0, nil, &found) == 0 else { return [] }
        return (0..<Int(found.gl_pathc)).compactMap { index in
            found.gl_pathv[index].map { String(cString: $0) }
        }
    }

    /// Splits a line into its lower-cased keyword and its arguments. Nil for a blank line, a comment or an
    /// unbalanced quote.
    private static func parse(_ line: String) -> (keyword: String, arguments: [String])? {
        // Scalars, because "\r\n" and a quote followed by a combining mark are single characters.
        func isSpace(_ scalar: Unicode.Scalar) -> Bool { scalar == " " || scalar == "\t" || scalar == "\r" }
        var rest = line.unicodeScalars.drop(while: isSpace)
        let keyword = rest.prefix { !isSpace($0) && $0 != "=" }
        guard let first = keyword.first, first != "#" else { return nil }
        rest = rest[keyword.endIndex...].drop(while: isSpace)
        if rest.first == "=" { rest = rest.dropFirst() }

        var arguments: [String] = []
        var current: String.UnicodeScalarView?
        var quote: Unicode.Scalar?
        while let scalar = rest.popFirst() {
            if scalar == "\\", let next = rest.first,
                next == "\"" || next == "'" || next == "\\" || (quote == nil && next == " ")
            {
                current = current ?? .init()
                current?.append(rest.removeFirst())
            } else if scalar == quote {
                quote = nil
            } else if quote == nil && (scalar == "\"" || scalar == "'") {
                quote = scalar
                current = current ?? .init()
            } else if quote == nil && isSpace(scalar) {
                if let current { arguments.append(String(current)) }
                current = nil
            } else if quote == nil && current == nil && scalar == "#" {
                break
            } else {
                current = current ?? .init()
                current?.append(scalar)
            }
        }
        guard quote == nil else { return nil }
        if let current { arguments.append(String(current)) }
        return (String(keyword).lowercased(), arguments)
    }
}
