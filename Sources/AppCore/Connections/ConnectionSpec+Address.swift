import Foundation
import VFS

extension ConnectionSpec {
    /// The URL of an item on this server, in the form that `QuickConnect` reads. It never has a password.
    /// nil for implicit FTPS on a port of its own, which would be read as explicit FTPS, and for S3 that is not Amazon's,
    /// which would be read as Amazon's, or that shows its buckets.
    func address(of path: VFSPath) -> String? {
        switch options {
        case .s3(let s3): return s3.provider == .aws ? Self.amazonAddress(of: path, user: user) : nil
        case .webdav(let webdav): return Self.address(of: path, below: webdav.url, user: user)
        case .sftp, .scp, .smb, .ftp: break
        }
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
            guard port == `protocol`.defaultPort else { return nil }
        case .smb: scheme = "smb"
        case .s3, .webdav: return nil
        }
        if `protocol` != .ftpsImplicit, port == `protocol`.defaultPort { port = nil }
        // The editor keeps the name when Anonymous is turned on.
        let isAnonymous = options.ftp?.anonymous == true
        let user = Self.prefix(isAnonymous ? nil : user)
        let host = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(user)\(host)\(port.map { ":\($0)" } ?? "")\(Self.escaped(path.components))"
    }

    /// The bucket is the first folder, and takes the place of the host.
    private static func amazonAddress(of path: VFSPath, user: String?) -> String? {
        guard let bucket = path.components.first else { return nil }
        return "s3://\(prefix(user))\(escaped(bucket.raw))\(escaped(path.components.dropFirst()))"
    }

    /// `root` is the address of the root folder as typed.
    private static func address(of path: VFSPath, below root: String, user: String?) -> String? {
        guard let scheme = root.range(of: "://") else { return nil }
        var rest = root[scheme.upperBound...]
        while rest.last == "/" { rest.removeLast() }
        return "\(root[..<scheme.upperBound])\(prefix(user))\(rest)\(escaped(path.components))"
    }

    private static func prefix(_ user: String?) -> String { user.map { escaped($0.utf8) + "@" } ?? "" }

    private static func escaped(_ folders: some Collection<FileName>) -> String {
        folders.isEmpty ? "/" : folders.map { "/" + escaped($0.raw) }.joined()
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
