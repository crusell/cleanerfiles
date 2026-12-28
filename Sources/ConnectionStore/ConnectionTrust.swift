import Foundation
import VFS

/// One entry of trust.json: what the user accepted for a connection on this Mac. It is never exported, synced or
/// duplicated.
struct ConnectionTrust: Codable, Equatable, Sendable {
    var connectionID: ConnectionID
    /// SHA-256 of the pinned leaf certificate in DER form.
    var certificateSHA256: Data?
    var acknowledgedUnencrypted = false
}
