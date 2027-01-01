import ConnectionStore
import Foundation
import VFS

/// The stored certificate exceptions (security.md section 7.2): `ConnectionLibrary`, or whoever owns the one that the
/// app has open.
public protocol CertificatePinStore: Sendable {
    /// Does nothing unless the connection is saved and still has the protocol, host and port of `spec`, for which the
    /// certificate was accepted.
    func storeCertificatePin(_ sha256: Data, acceptedFor spec: ConnectionSpec) async throws
    /// Only if this pin is still the stored one.
    func deleteCertificatePin(_ sha256: Data, for id: ConnectionID) async throws
    func certificatePin(for id: ConnectionID) async -> Data?
}

extension ConnectionLibrary: CertificatePinStore {}
