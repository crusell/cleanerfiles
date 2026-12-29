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

    /// An href can be a URL, an absolute path or relative to the requested folder. Some servers do not encode it, so
    /// `?` and `#`, and a `%` without two digits, are part of the name.
    func resolve(_ href: String) -> Resolution {
        guard !href.isEmpty else { return .unsafe }
        var rest = Substring(href)
        var names: [FileName] = []
        if let scheme = ["http:", "https:"].first(where: { href.lowercased().hasPrefix($0 + "//") }) {
            rest = rest.dropFirst(scheme.count)
        }
        if rest.hasPrefix("//") {
            let authority = rest.dropFirst(2).prefix { $0 != "/" }
            guard Self.host(of: authority) == host.lowercased() else { return .unsafe }
            rest = rest.dropFirst(2 + authority.count)
            if rest.isEmpty { rest = "/" }
        }
        if rest.hasPrefix("/") {
            rest = rest.dropFirst()
        } else {
            names = path.components
        }
        if rest.hasSuffix("/") { rest = rest.dropLast() }
        if !rest.isEmpty {
            names += rest.split(separator: "/", omittingEmptySubsequences: false).map {
                FileName(raw: Self.decoded($0))
            }
        }
        // Checks every name.
        guard let found = try? VFSPath(components: names) else { return .unsafe }
        if found == path { return .requested }
        guard found.parent == path, let name = names.last else { return .unsafe }
        return .member(name)
    }

    /// Without user and port, which do not matter: requests always go to the base URL.
    private static func host(of authority: Substring) -> String {
        let place = authority.split(separator: "@", omittingEmptySubsequences: false).last ?? ""
        if place.hasPrefix("["), let end = place.firstIndex(of: "]") {
            return place[place.index(after: place.startIndex)..<end].lowercased()
        }
        return place.prefix { $0 != ":" }.lowercased()
    }

    private static func decoded(_ text: Substring) -> Data {
        var result = Data()
        var rest = Array(text.utf8)[...]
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
