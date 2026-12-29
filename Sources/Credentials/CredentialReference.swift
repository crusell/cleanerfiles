import Foundation

/// The raw values equal those of `ConnectionProtocol` in `VFS`, which this module may not import. SMB is missing: macOS
/// keeps its passwords.
public enum CredentialProtocol: String, CaseIterable, Sendable {
    case sftp, scp, ftp, ftpsExplicit, ftpsImplicit, s3, webdav
}

/// The kinds of item (security.md section 5.2). The raw value is `kSecAttrService`.
package enum CredentialService: String, Sendable {
    case password = "org.crusell.cleanerfiles.password"
    case s3Secret = "org.crusell.cleanerfiles.s3-secret"
    case keyPassphrase = "org.crusell.cleanerfiles.key-passphrase"
}

/// Which secret, and the endpoint it is bound to.
public struct CredentialReference: Hashable, Sendable {
    package let service: CredentialService
    package let account: String
    /// The text of security.md section 5.3 as UTF-8. Not a `String`, whose equality ignores differences between
    /// canonically equivalent texts.
    package let binding: Data
    package let itemDescription: String

    /// For S3, `host` is the endpoint host and `user` the access key ID. Nil when `host` contains `|`.
    ///
    /// The user is then the only field that can contain `|`, and it is the last one, so no two endpoints have the same
    /// binding. A missing port or user is an empty field, not a default: for SSH, `~/.ssh/config` decides then.
    public static func connection(
        _ id: UUID, protocol: CredentialProtocol, host: String, port: UInt16?, user: String?
    ) -> CredentialReference? {
        guard !host.contains("|") else { return nil }
        let itemDescription =
            switch `protocol` {
            case .sftp, .scp: "SFTP password"
            case .ftp, .ftpsExplicit, .ftpsImplicit: "FTP password"
            case .webdav: "WebDAV password"
            case .s3: "S3 secret access key"
            }
        let portText = port.map { String($0) } ?? ""
        return CredentialReference(
            service: `protocol` == .s3 ? .s3Secret : .password,
            account: id.uuidString,
            binding: Data("v1|\(`protocol`.rawValue)|\(host.lowercased())|\(portText)|\(user ?? "")".utf8),
            itemDescription: itemDescription)
    }

    /// `path` is the path of the key file.
    public static func keyPassphrase(path: String) -> CredentialReference {
        keyPassphrase(path: path, home: NSHomeDirectory())
    }

    package static func keyPassphrase(path: String, home: String) -> CredentialReference {
        // Two spellings of one path are the same key.
        let path =
            path.hasPrefix("/") ? URL(filePath: path, directoryHint: .notDirectory).standardizedFileURL.path : path
        let prefix = home.hasSuffix("/") ? home : home + "/"
        let account = path.hasPrefix(prefix) ? "~/" + path.dropFirst(prefix.count) : path
        return CredentialReference(
            service: .keyPassphrase, account: account, binding: Data("v1|key|\(account)".utf8),
            itemDescription: "SSH key passphrase")
    }
}
