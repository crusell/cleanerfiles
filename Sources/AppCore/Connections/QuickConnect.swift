import Foundation
import VFS

/// What the text of the Connect to Server sheet means (ui.md section 7, protocols.md section 2.2).
public enum QuickConnect: Equatable, Sendable {
    case empty
    /// Not a URL: filters the saved connections.
    case search(String)
    /// Ad-hoc. Never has a secret.
    case connection(ConnectionSpec)
    /// A URL whose host, port, user or path cannot be used.
    case invalidURL
    /// A URL of a scheme that no connection has. smb:// too, until M3-T27.
    case unsupportedScheme

    public init(_ text: String) {
        let text = Self.withoutPassword(text).trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            self = .empty
        } else if let url = Self.url(text[...]) {
            self = Self.adHoc(scheme: url.scheme, rest: url.rest)
        } else {
            self = .search(text)
        }
    }

    /// The same text without the password of a URL.
    public static func withoutPassword(_ text: String) -> String {
        var typed: String?
        return withoutPassword(text, typedUpTo: &typed)
    }

    /// The same for text that is typed: a password goes at its first "@", and what follows that up to another "@" is more
    /// of it. `user` is the text up to the end of the user whose password has gone, nil at first.
    static func withoutPassword(_ text: String, typedUpTo user: inout String?) -> String {
        func startsWithUser(_ text: String) -> Bool {
            user.map { text.unicodeScalars.starts(with: "\($0)@".unicodeScalars) } ?? false
        }
        var result = text
        if let password = password(in: text) {
            // Another ":" after the "@" is part of the same password.
            if !startsWithUser(text) { user = String(text[..<password.lowerBound]) }
            result.unicodeScalars.removeSubrange(password)
        }
        guard let end = user?.unicodeScalars.count, startsWithUser(result) else {
            user = nil
            return result
        }
        let more = result.unicodeScalars.dropFirst(end + 1)
        if let at = more.prefix(while: { $0 != "/" }).lastIndex(of: "@") {
            result.unicodeScalars.removeSubrange(more.startIndex...at)
        }
        return result
    }

    /// With the ":" before it.
    private static func password(in text: String) -> Range<String.Index>? {
        guard let url = url(text.drop(while: \.isWhitespace)) else { return nil }
        // Scalars, not characters: a combining mark after the ":" would hide it.
        let rest = url.rest.unicodeScalars
        func slash(from start: String.Index) -> String.Index {
            rest[start...].firstIndex(of: "/") ?? rest.endIndex
        }
        var at = rest[..<slash(from: rest.startIndex)].lastIndex(of: "@")
        while true {
            let host = at.map { rest.index(after: $0) } ?? rest.startIndex
            let end = slash(from: host)
            // A password with a "/" in it: what looks like the port is no number, and an "@" comes later.
            guard rest[host..<end].first != "[", let colon = rest[host..<end].firstIndex(of: ":"),
                !isNumber(Substring(rest[rest.index(after: colon)..<end])),
                let later = rest[end...].firstIndex(of: "@")
            else { break }
            at = rest[later..<slash(from: later)].lastIndex(of: "@")
        }
        guard let at, let colon = rest[..<at].firstIndex(of: ":") else { return nil }
        return colon..<at
    }

    private static func url(_ text: Substring) -> (scheme: String, rest: Substring)? {
        guard let separator = text.range(of: "://") else { return nil }
        let scheme = text[..<separator.lowerBound]
        guard let first = scheme.first, first.isASCII, first.isLetter,
            scheme.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+-.".contains($0)) })
        else { return nil }
        return (scheme.lowercased(), text[separator.upperBound...])
    }

    private static func isNumber(_ text: Substring) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
    }

    /// `rest` is what follows "://", without a password.
    private static func adHoc(scheme: String, rest: Substring) -> QuickConnect {
        let slash = rest.unicodeScalars.firstIndex(of: "/") ?? rest.endIndex
        var authority = rest[..<slash]
        let path = rest[slash...]

        var user: String?
        if let at = authority.unicodeScalars.lastIndex(of: "@") {
            guard let decoded = String(authority[..<at]).removingPercentEncoding else { return .invalidURL }
            user = decoded.isEmpty ? nil : decoded
            authority = authority[authority.unicodeScalars.index(after: at)...]
        }

        let host: Substring
        var afterHost: Substring
        if authority.first == "[" {
            guard let end = authority.firstIndex(of: "]") else { return .invalidURL }
            host = authority[authority.index(after: authority.startIndex)..<end]
            afterHost = authority[authority.index(after: end)...]
            guard host.contains(":") else { return .invalidURL }
        } else {
            let colon = authority.firstIndex(of: ":") ?? authority.endIndex
            host = authority[..<colon]
            afterHost = authority[colon...]
        }
        var port: UInt16?
        if !afterHost.isEmpty {
            guard afterHost.removeFirst() == ":", isNumber(afterHost), let number = UInt16(afterHost) else {
                return .invalidURL
            }
            port = number
        }

        let `protocol`: ConnectionProtocol
        switch scheme {
        case "sftp": `protocol` = .sftp
        case "scp": `protocol` = .scp
        case "ftp": `protocol` = .ftp
        case "ftpes": `protocol` = .ftpsExplicit
        case "ftps": `protocol` = port == 990 ? .ftpsImplicit : .ftpsExplicit
        case "s3": `protocol` = .s3
        case "https", "http", "davs", "dav": `protocol` = .webdav
        default: return .unsupportedScheme
        }

        // S3 and WebDAV accept an empty host, because they have a URL of their own, which VFS lacks until M6-T14:
        // until then `host` is the bucket or the server, `initialPath` the prefix or the path, and plain HTTP
        // is told from HTTPS by its port.
        guard !host.isEmpty else { return .invalidURL }
        if port == nil, scheme == "http" || scheme == "dav" { port = 80 }

        var connection = ConnectionSpec(protocol: `protocol`, host: String(host))
        connection.port = port
        connection.user = user
        // An FTP address without a user means an anonymous login.
        if user == nil, var ftp = connection.options.ftp {
            ftp.anonymous = true
            connection.options = .ftp(ftp)
        }
        if !path.isEmpty, path != "/" {
            guard let decoded = String(path).removingPercentEncoding else { return .invalidURL }
            connection.initialPath = decoded
        }
        guard connection.invalidFields().isEmpty, (try? connection.initialFolder) != nil else { return .invalidURL }
        return .connection(connection)
    }
}
