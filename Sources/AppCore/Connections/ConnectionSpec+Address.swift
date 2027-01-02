import Foundation
import VFS

extension ConnectionSpec {
    /// The URL of an item on this server, in the form that `QuickConnect` reads. It never has a password.
    func address(of path: VFSPath) -> String {
        var port = port
        let scheme: String
        switch `protocol` {
        case .sftp: scheme = "sftp"
        case .scp: scheme = "scp"
        case .ftp: scheme = "ftp"
        case .ftpsExplicit: scheme = "ftpes"
        case .ftpsImplicit:
            scheme = "ftps"
            // Only the port tells it from the explicit kind.
            port = port ?? `protocol`.defaultPort
        case .s3: scheme = "s3"
        case .webdav:
            scheme = port == 80 ? "http" : "https"
            if port == 80 { port = nil }
        case .smb: scheme = "smb"
        }
        if `protocol` != .ftpsImplicit, port == `protocol`.defaultPort { port = nil }
        let user = user.map { Self.escaped($0.utf8) + "@" } ?? ""
        let host = host.contains(":") ? "[\(host)]" : host
        let folders = path.components.map { "/" + Self.escaped($0.raw) }.joined()
        return "\(scheme)://\(user)\(host)\(port.map { ":\($0)" } ?? "")\(folders.isEmpty ? "/" : folders)"
    }

    /// The bytes as they are, also those that are no UTF-8.
    private static func escaped(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { byte in
            let character = Character(UnicodeScalar(byte))
            let isPlain = character.isASCII && (character.isLetter || character.isNumber || "-._~".contains(character))
            return isPlain ? String(character) : String(format: "%%%02X", byte)
        }.joined()
    }
}
