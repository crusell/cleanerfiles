import Foundation
import VFS

/// The fingerprint of a host key as ssh prints it with `FingerprintHash=sha256` (security.md section 6.1).
enum HostKeyFingerprint {
    /// `SHA256:` and the unpadded base64 of the digest of `key`, the decoded key of a known-hosts line.
    static func of(_ key: Data) -> String {
        "SHA256:" + Digest.of(key, .sha256).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}
