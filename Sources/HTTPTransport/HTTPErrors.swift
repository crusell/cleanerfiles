import Foundation
import VFS

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// The `URLError` row of protocols.md section 7.5.
func vfsError(_ error: any Error, host: String) -> VFSError {
    if let error = error as? VFSError { return error }
    guard let error = error as? URLError else {
        return error is CancellationError ? .cancelled : .connectionLost
    }
    #if !canImport(Darwin)
        // FoundationNetworking has no other code for a body that ends too early.
        if error.code == .unknown { return .connectionLost }
    #endif
    return switch error.code {
    case .timedOut: .timedOut
    case .networkConnectionLost, .notConnectedToInternet: .connectionLost
    case .cannotFindHost, .dnsLookupFailed: .hostNotFound(host)
    case .cannotConnectToHost: .connectionRefused
    case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid:
        .certificateRejected(reason: "the certificate could not be verified")
    case .secureConnectionFailed: .certificateRejected(reason: "the TLS connection failed")
    case .clientCertificateRejected, .clientCertificateRequired:
        .certificateRejected(reason: "the server wants a client certificate")
    case .cancelled: .cancelled
    // Its text can name the address with a secret in it.
    default: .other(domain: "http", code: error.errorCode, message: "The HTTP request failed")
    }
}
