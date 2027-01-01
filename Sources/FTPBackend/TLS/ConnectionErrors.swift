import NIOCore
import NIOPosix
import NIOSSL
import VFS

#if canImport(Darwin)
    import Darwin
#elseif canImport(Glibc)
    import Glibc
#endif

// What an error of a socket or of TLS means, on the control connection and on the data connections.

extension VFSError {
    static let unverifiedCertificate = certificateRejected(reason: "the certificate could not be verified")
    static let otherCertificate = certificateRejected(reason: "the data connection has another certificate")
}

/// Why a connection to `host` could not be made.
func connectError(_ error: any Error, host: String) -> VFSError {
    guard let failure = error as? NIOConnectionError else { return sessionError(error) }
    // One of the two address lookups can fail although the host has an address.
    guard !failure.connectionErrors.isEmpty else { return .hostNotFound(host) }
    let errors = failure.connectionErrors.compactMap { $0.error as? IOError }
    if errors.contains(where: { $0.errnoCode == ECONNREFUSED }) { return .connectionRefused }
    guard let first = errors.first else { return .connectionLost }
    if first.errnoCode == ETIMEDOUT { return .timedOut }
    return .other(domain: "network", code: Int(first.errnoCode), message: first.description)
}

/// Why a connection that was made has failed.
func sessionError(_ error: any Error) -> VFSError {
    switch error {
    case let error as VFSError:
        return error
    case NIOSSLError.unableToValidateCertificate, NIOSSLError.noCertificateToValidate:
        return .unverifiedCertificate
    case NIOSSLError.handshakeFailed(.sslError(let stack)):
        if stack.contains(.eofDuringHandshake) { return .connectionLost }
        let text = stack.map(\.description).joined()
        if text.contains("CERTIFICATE_VERIFY_FAILED") { return .unverifiedCertificate }
        // Found by us or reported by the server.
        if text.contains("UNSUPPORTED_PROTOCOL") || text.contains("PROTOCOL_VERSION") {
            return .certificateRejected(reason: "TLS version")
        }
        return .other(domain: "tls", code: 0, message: "TLS handshake failed")
    case let error as NIOSSLExtraError:
        if error == .failedToValidateHostname { return .unverifiedCertificate }
        return .other(domain: "tls", code: 0, message: "TLS could not be started")
    default:
        return .connectionLost
    }
}

/// Why a data connection could not be made or has failed. Its address is known, so no host is looked up.
func dataError(_ error: any Error) -> VFSError {
    switch (error as? IOError)?.errnoCode {
    case ECONNREFUSED: .connectionRefused
    case ETIMEDOUT: .timedOut
    default: sessionError(error)
    }
}

/// Whether the server has sent a fatal TLS alert, during the handshake or after it.
func isAlertFromServer(_ error: any Error) -> Bool {
    let stack: NIOBoringSSLErrorStack
    switch error {
    case NIOSSLError.handshakeFailed(.sslError(let errors)): stack = errors
    // NIOSSL reports an alert after the handshake like this, as a TLS 1.3 server sends it.
    case BoringSSLError.sslError(let errors): stack = errors
    default: return false
    }
    // BoringSSL names the alerts that it receives so. Its other names with ALERT are its own findings.
    return stack.contains {
        $0.description.contains("SSLV3_ALERT_") || $0.description.contains("TLSV1_ALERT_")
    }
}
