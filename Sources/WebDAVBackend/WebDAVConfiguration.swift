import Foundation
import VFS

/// What the options of protocols.md section 8.7 come down to.
struct WebDAVConfiguration: Sendable {
    enum Authentication: Sendable { case automatic, basic, digest }

    /// Of the folder that is the root.
    var url: URL
    var user: String
    var authentication = Authentication.automatic
    /// Without one the server is looked at.
    var profile: WebDAVProfile?
}

/// The addresses of the files below the root.
struct WebDAVAddress: Sendable, Equatable {
    /// Without brackets around an IPv6 address.
    let host: String
    /// Scheme, host and port.
    private var origin: String
    private var base: VFSPath

    init(_ url: URL) throws {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
            let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
            let host = url.host(), let encodedHost = parts.encodedHost?.lowercased(), !encodedHost.isEmpty,
            parts.query == nil, parts.fragment == nil, parts.user == nil,
            let names = try? parts.percentEncodedPath.split(separator: "/").map(Self.name),
            let base = try? VFSPath(components: names)
        else { throw VFSError.unsupported(operation: "this WebDAV address") }
        self.host = host
        self.base = base
        // As in the `Host` header: some servers compare the `Destination` with it.
        let port = parts.port == (scheme == "http" ? 80 : 443) ? nil : parts.port
        origin = "\(scheme)://\(encodedHost)" + (port.map { ":\($0)" } ?? "")
    }

    /// The path that a server sees, decoded.
    func full(_ path: VFSPath) throws -> VFSPath { try VFSPath(components: base.components + path.components) }

    /// The address of another folder of the same server.
    func moved(to base: VFSPath) -> WebDAVAddress {
        var address = self
        address.base = base
        return address
    }

    /// This one, and as a server behind a proxy may know it: without a host, and without TLS.
    var formsOfDestination: [WebDAVAddress] {
        var pathOnly = self
        pathOnly.origin = ""
        guard origin.hasPrefix("https:") else { return [self, pathOnly] }
        var plain = self
        plain.origin = "http" + origin.dropFirst(5)
        return [self, pathOnly, plain]
    }

    /// Some servers want the slash after a folder.
    func text(_ path: VFSPath, isFolder: Bool) -> String {
        let names = (base.components + path.components).map { "/" + Self.encoded($0.raw) }.joined()
        return origin + names + (isFolder || names.isEmpty ? "/" : "")
    }

    private static func name(_ encoded: Substring) throws -> FileName {
        guard let raw = String(encoded).removingPercentEncoding else { throw VFSError.nameInvalid(String(encoded)) }
        return FileName(raw: Data(raw.utf8))
    }

    private static func encoded(_ raw: Data) -> String {
        let digits = Array("0123456789ABCDEF".utf8)
        var result: [UInt8] = []
        for byte in raw {
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_"),
                UInt8(ascii: "~"):
                result.append(byte)
            default: result += [UInt8(ascii: "%"), digits[Int(byte >> 4)], digits[Int(byte & 15)]]
            }
        }
        return String(decoding: result, as: UTF8.self)
    }
}
