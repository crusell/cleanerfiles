import Foundation
import Synchronization
import VFS

/// One `CertificateTrust` for each host and port that an S3 or WebDAV connection meets (security.md section 7.2). S3
/// sends requests to `<bucket>.<host>` with virtual-hosted addressing, and to another regional endpoint after a region
/// correction, so each certificate is checked for the host that its request goes to. The stored pin holds for the
/// endpoint's own host and port only, and a certificate accepted for one host counts for no other.
final class ServerTrusts: Sendable {
    private struct Place: Hashable {
        let host: String
        let port: UInt16
    }

    private let connection: ConnectionID
    private let endpoint: Place
    private let pin: Data?
    private let evaluate: CertificateTrust.Evaluate
    private let trusts = Mutex<[Place: CertificateTrust]>([:])

    init(
        connection: ConnectionID, endpoint: (host: String, port: UInt16), pin: Data?,
        evaluate: @escaping CertificateTrust.Evaluate
    ) {
        self.connection = connection
        self.endpoint = Place(host: Self.normal(endpoint.host), port: endpoint.port)
        self.pin = pin
        self.evaluate = evaluate
    }

    /// Kept for the life of the link, over its reconnections.
    func trust(host: String, port: Int) -> CertificateTrust {
        let place = Place(host: Self.normal(host), port: UInt16(clamping: port))
        return trusts.withLock { trusts in
            if let trust = trusts[place] { return trust }
            let trust = CertificateTrust(
                connection: connection, host: place.host, port: place.port, pin: place == endpoint ? pin : nil,
                evaluate: evaluate)
            trusts[place] = trust
            return trust
        }
    }

    /// Host names in lower case, without the dot of a fully qualified name.
    private static func normal(_ host: String) -> String {
        (host.hasSuffix(".") ? String(host.dropLast()) : host).lowercased()
    }
}
