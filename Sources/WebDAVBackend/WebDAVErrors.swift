import Foundation
import VFS

/// A status that is not a success, of a response or inside a multistatus.
struct WebDAVRefusal: Error, Equatable {
    let status: Int
    /// See `HTTPResponse.retryAfter`.
    var retryAfter: Int?
}

/// The table of protocols.md section 8.4. `target` is where a `MOVE` or `COPY` goes.
func vfsError(
    _ error: any Error, _ method: String, at path: VFSPath, target: VFSPath? = nil, profile: WebDAVProfile = .generic
) -> VFSError {
    let refusal: WebDAVRefusal
    switch error {
    case let error as VFSError: return error
    case let error as WebDAVRefusal: refusal = error
    case is CancellationError: return .cancelled
    default: return .other(domain: "webdav", code: 0, message: "The request failed")
    }
    switch refusal.status {
    case 401: return .authenticationFailed(reason: "HTTP 401")
    case 403: return .permissionDenied(path)
    case 404: return .notFound(path)
    case 405 where method == "MKCOL": return .alreadyExists(path)
    case 405, 501: return .unsupported(operation: method)
    // A parent is missing.
    case 409: return .notFound(target ?? path)
    case 412: return .alreadyExists(target ?? path)
    // 502 and 504 come from a proxy in front of the server.
    case 429, 502, 503, 504: return .serverBusy(retryAfter: refusal.retryAfter)
    // Of the user, not of the disk.
    case 507 where profile.isCloud: return .quotaExceeded
    case 507: return .insufficientSpace
    case 300..<400:
        return .other(domain: "webdav", code: refusal.status, message: "The server redirects to another address")
    default: return .other(domain: "webdav", code: refusal.status, message: "HTTP \(refusal.status)")
    }
}
