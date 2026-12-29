import Foundation
import VFS

/// Tells which file an href of a multistatus means (protocols.md section 8.6).
struct HrefResolver {
    enum Resolution: Equatable {
        case requested
        case member(FileName)
        /// On another host, outside the requested folder, or a name that no path can hold.
        case unsafe
    }

    let path: VFSPath
    let host: String
    /// The path of the request URL ended in a slash. A relative href is resolved against it, otherwise against the
    /// parent.
    let endsInSlash: Bool

    /// An href can be a URL, an absolute path or relative. Some servers do not encode it, so `?` and `#`, and a `%`
    /// without two digits, are part of the name. Works on bytes, because "/" and a combining mark are one character.
    func resolve(_ href: String) -> Resolution {
        let slash = UInt8(ascii: "/")
        var rest = Array(href.utf8)[...]
        guard !rest.isEmpty else { return .unsafe }
        var names: [FileName] = []
        for scheme in ["http://", "https://"]
        where String(decoding: rest.prefix(scheme.count), as: UTF8.self).lowercased() == scheme {
            rest = rest.dropFirst(scheme.count - 2)
        }
        if rest.starts(with: [slash, slash]) {
            let authority = rest.dropFirst(2).prefix { $0 != slash }
            guard Self.host(of: String(decoding: authority, as: UTF8.self)) == host.lowercased() else { return .unsafe }
            rest = rest.dropFirst(2 + authority.count)
        } else if rest.first != slash {
            names = endsInSlash ? path.components : path.components.dropLast()
            // Only as the first name: elsewhere a server has no reason for it.
            if rest.first == UInt8(ascii: "."), rest.count == 1 || rest.dropFirst().first == slash {
                rest = rest.dropFirst()
            }
        }
        if rest.first == slash { rest = rest.dropFirst() }
        if rest.last == slash { rest = rest.dropLast() }
        if !rest.isEmpty {
            names += rest.split(separator: slash, omittingEmptySubsequences: false)
                .map { FileName(raw: Self.decoded($0)) }
        }
        // Checks every name.
        guard let found = try? VFSPath(components: names) else { return .unsafe }
        if found == path { return .requested }
        guard names.dropLast() == path.components[...], let name = names.last else { return .unsafe }
        return .member(name)
    }

    /// Without user and port, which do not matter: requests always go to the base URL.
    private static func host(of authority: String) -> String {
        let place = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        if place.hasPrefix("["), let end = place.firstIndex(of: "]") {
            return place[place.index(after: place.startIndex)..<end].lowercased()
        }
        return place.prefix { $0 != ":" }.lowercased()
    }

    private static func decoded(_ text: ArraySlice<UInt8>) -> Data {
        guard text.contains(UInt8(ascii: "%")) else { return Data(text) }
        var result = Data()
        var rest = text
        while let byte = rest.popFirst() {
            if byte == UInt8(ascii: "%"), let high = rest.first.flatMap(digit),
                let low = rest.dropFirst().first.flatMap(digit)
            {
                result.append(high << 4 | low)
                rest = rest.dropFirst(2)
            } else {
                result.append(byte)
            }
        }
        return result
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        Character(UnicodeScalar(byte)).hexDigitValue.map(UInt8.init)
    }
}
